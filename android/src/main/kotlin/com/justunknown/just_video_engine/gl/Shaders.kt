package com.justunknown.just_video_engine.gl

/**
 * GLSL for the layer compositor (OpenGL ES 2.0 / GLSL ES 1.00).
 *
 * One fragment shader, compiled in variants:
 * - external: samples an OES texture (our own video decoders);
 * - `FULL`: the grading stages (keys, tone, wheels, HSL, curves, LUT,
 *   sharpen, vignette, grain), skipped entirely for plain layers;
 * - `BLEND`: non-normal blend modes, reading a copy of what is beneath.
 *
 * Colour order: sample → sharpen → to working space → key → exposure →
 * affine adjustments → levels / highlights / shadows → vibrance → wheels →
 * HSL → curves → LUT → vignette → grain → blend → from working space.
 *
 * Textures are premultiplied; grading happens on straight colour and the
 * output is premultiplied again. In HDR mode ([uHdrWhite] > 0) the working
 * space is the HLG signal with graphics white at 0.75, so grading behaves
 * the same as in SDR.
 *
 * These formulas are the reference for every engine backend.
 */
internal object Shaders {
    const val VERTEX = """
attribute vec4 aFramePosition;
uniform mat4 uTransform;
uniform mat4 uTexTransform;
varying vec2 vTexCoord;
varying vec2 vQuad;
void main() {
  gl_Position = uTransform * aFramePosition;
  vec2 uv = (aFramePosition.xy + 1.0) * 0.5;
  vQuad = uv;
  vTexCoord = (uTexTransform * vec4(uv, 0.0, 1.0)).xy;
}
"""

    const val BLUR_FRAGMENT = """
precision mediump float;
uniform sampler2D uTex;
uniform vec2 uDirection;
uniform float uSigma;
varying vec2 vTexCoord;
void main() {
  vec4 sum = vec4(0.0);
  float total = 0.0;
  for (int i = -24; i <= 24; i++) {
    float x = float(i) * max(1.0, uSigma / 8.0);
    float w = exp(-0.5 * x * x / (uSigma * uSigma));
    sum += texture2D(uTex, vTexCoord + uDirection * x) * w;
    total += w;
  }
  gl_FragColor = sum / total;
}
"""

    /** Fragment source for a variant. */
    fun fragment(external: Boolean, full: Boolean, blend: Boolean): String = buildString {
        if (external) append("#extension GL_OES_EGL_image_external : require\n")
        if (full) append("#define FULL 1\n")
        if (blend) append("#define BLEND 1\n")
        // The sampler type is spliced in rather than chosen with #ifdef: some GL
        // layers (the emulator's among them) scan the raw source for the
        // external sampler keyword and would then treat a 2D sampler as external.
        append(FRAGMENT_BODY.replace("SAMPLER_TYPE", if (external) "samplerExternal" + "OES" else "sampler2D"))
    }

    private const val FRAGMENT_BODY = """
#ifdef GL_FRAGMENT_PRECISION_HIGH
precision highp float;
#else
precision mediump float;
#endif

uniform SAMPLER_TYPE uTex;
varying vec2 vTexCoord;
varying vec2 vQuad;

uniform mat4 uColorMatrix;
uniform vec4 uColorOffset;
uniform float uAlpha;

// HDR: 0 for SDR, else the linear value of graphics white (0.265 HLG, 0.0203 PQ).
uniform float uHdrWhite;
// What the texture holds: 0 = output-space media (SDR as-is / HDR linear),
// 1 = sRGB graphic, 2 = HLG signal, 3 = PQ signal (our own HDR decoders).
uniform float uSourceSpace;

// Mask: A = (shape, invert, feather px, roundness), B = (centre px, half size px).
uniform vec4 uMaskA;
uniform vec4 uMaskB;
uniform vec2 uMaskRot;
uniform vec2 uQuadSize;

#ifdef FULL
uniform vec4 uKey;        // rgb, type (0 none, 1 chroma, 2 luma)
uniform vec4 uKeyParams;  // chroma: similarity, smoothness, spill; luma: threshold, smoothness, -, invert
uniform vec4 uTone;       // exposure multiplier, black point, white point, vibrance
uniform vec2 uHiSh;       // highlights, shadows (-1..1)
uniform float uWheelsOn;
uniform vec3 uLift;
uniform vec3 uGammaInv;
uniform vec3 uGain;
uniform float uHslOn;
uniform vec4 uHslH0;
uniform vec4 uHslH1;
uniform vec4 uHslS0;
uniform vec4 uHslS1;
uniform vec4 uHslL0;
uniform vec4 uHslL1;
uniform float uCurvesOn;
uniform sampler2D uCurves;
uniform float uLutMix;
uniform sampler2D uLut;
uniform vec4 uLutInfo;    // size, tiles per row, atlas width, atlas height
uniform float uSharpen;
uniform vec2 uTexelX;
uniform vec2 uTexelY;
uniform vec4 uVignette;   // amount, size, feather
uniform vec4 uGrain;      // amount, size px, seed
uniform float uMatteOn;
uniform sampler2D uMatte;
uniform vec4 uMatteRect;  // visible part of the source: left, top, width, height (0..1)
uniform vec4 uMatteParams;// threshold, softness, invert
#endif

#ifdef BLEND
uniform sampler2D uBackdrop;
uniform vec2 uOutputSize;
uniform float uBlendMode;
#endif

float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }

vec3 unpremul(vec4 c) { return c.a > 0.0 ? c.rgb / c.a : vec3(0.0); }

// ---------------------------------------------------------------- HDR ----

float hlgOetf(float e) {
  e = max(e, 0.0);
  return e <= 1.0 / 12.0 ? sqrt(3.0 * e) : 0.17883277 * log(12.0 * e - 0.28466892) + 0.55991073;
}
vec3 hlgOetf3(vec3 e) { return vec3(hlgOetf(e.r), hlgOetf(e.g), hlgOetf(e.b)); }

float hlgInv(float s) {
  s = max(s, 0.0);
  return s <= 0.5 ? s * s / 3.0 : (exp((s - 0.55991073) / 0.17883277) + 0.28466892) / 12.0;
}
vec3 hlgInv3(vec3 s) { return vec3(hlgInv(s.r), hlgInv(s.g), hlgInv(s.b)); }

// PQ signal to linear, 1.0 = 10000 nits.
vec3 pqToLinear(vec3 e) {
  vec3 p = pow(max(e, 0.0), vec3(1.0 / 78.84375));
  return pow(max(p - 0.8359375, 0.0) / (18.8515625 - 18.6875 * p), vec3(1.0 / 0.1593017578125));
}

const float HLG_WHITE = 0.2650;  // scene-linear HLG value of 75% signal

vec3 bt709to2020(vec3 c) {
  return mat3(0.6274, 0.0691, 0.0164, 0.3293, 0.9195, 0.0880, 0.0433, 0.0114, 0.8956) * c;
}
vec3 bt2020to709(vec3 c) {
  return mat3(1.6605, -0.1246, -0.0182, -0.5876, 1.1329, -0.1006, -0.0728, -0.0083, 1.1187) * c;
}

// Relative-white-normalised HDR linear → SDR display (soft highlight roll-off).
vec3 hdrToSdr(vec3 x) {
  x = max(bt2020to709(x), 0.0);
  vec3 k = 0.8 + 0.2 * (1.0 - exp(-(x - 0.8) / 0.2));
  x = mix(x, k, step(0.8, x));
  return pow(clamp(x, 0.0, 1.0), vec3(1.0 / 2.2));
}

vec3 toWorking(vec3 c) {
  if (uHdrWhite <= 0.0) {
    // SDR: only our own HDR decoders need converting.
    if (uSourceSpace > 2.5) return hdrToSdr(pqToLinear(c) * (10000.0 / 203.0));
    if (uSourceSpace > 1.5) return hdrToSdr(hlgInv3(c) / HLG_WHITE);
    return c;
  }
  if (uSourceSpace > 2.5) return hlgOetf3(pqToLinear(c) * (10000.0 / 203.0) * HLG_WHITE);
  if (uSourceSpace > 1.5) return c;
  if (uSourceSpace > 0.5) return hlgOetf3(bt709to2020(pow(max(c, 0.0), vec3(2.2))) * HLG_WHITE);
  return hlgOetf3(c * (HLG_WHITE / uHdrWhite));
}

// The output buffer (blend backdrop, adjustment input) into working space.
vec3 outputToWorking(vec3 c) {
  return uHdrWhite <= 0.0 ? c : hlgOetf3(c * (HLG_WHITE / uHdrWhite));
}

vec3 fromWorking(vec3 c) {
  if (uHdrWhite <= 0.0) return c;
  return hlgInv3(c) * (uHdrWhite / HLG_WHITE);
}

// --------------------------------------------------------------- mask ----

float dot2(vec2 v) { return dot(v, v); }

float sdHeart(vec2 p) {
  p.x = abs(p.x);
  if (p.y + p.x > 1.0) return sqrt(dot2(p - vec2(0.25, 0.75))) - sqrt(2.0) / 4.0;
  return sqrt(min(dot2(p - vec2(0.0, 1.0)), dot2(p - 0.5 * max(p.x + p.y, 0.0)))) * sign(p.x - p.y);
}

float sdStar5(vec2 p, float r, float rf) {
  vec2 k1 = vec2(0.809016994375, -0.587785252292);
  vec2 k2 = vec2(-k1.x, k1.y);
  p.x = abs(p.x);
  p -= 2.0 * max(dot(k1, p), 0.0) * k1;
  p -= 2.0 * max(dot(k2, p), 0.0) * k2;
  p.x = abs(p.x);
  p.y -= r;
  vec2 ba = rf * vec2(-k1.y, k1.x) - vec2(0.0, 1.0);
  float h = clamp(dot(p, ba) / dot(ba, ba), 0.0, r);
  return length(p - ba * h) * sign(p.y * ba.x - p.x * ba.y);
}

float maskAlpha() {
  float shape = uMaskA.x;
  if (shape < 0.5) return 1.0;
  // Pixel offset from the mask centre in the layer's frame (y down), unrotated.
  vec2 p = vec2(vQuad.x - 0.5, 0.5 - vQuad.y) * uQuadSize - uMaskB.xy;
  p = vec2(uMaskRot.x * p.x + uMaskRot.y * p.y, -uMaskRot.y * p.x + uMaskRot.x * p.y);
  vec2 h = max(uMaskB.zw, vec2(1.0));
  float d;
  if (shape < 1.5) {
    d = p.y;                                   // linear: keep the side above the line
  } else if (shape < 2.5) {
    d = abs(p.y) - h.y;                        // mirror: a band
  } else if (shape < 3.5) {
    d = (length(p / h) - 1.0) * min(h.x, h.y); // ellipse (approximate distance)
  } else if (shape < 4.5) {
    float r = clamp(uMaskA.w, 0.0, 1.0) * min(h.x, h.y);
    vec2 q = abs(p) - h + r;
    d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
  } else if (shape < 5.5) {
    vec2 q = vec2(p.x / h.x * 0.62, -p.y / h.y * 0.58 + 0.45);
    d = sdHeart(q) * min(h.x, h.y) / 0.6;
  } else {
    d = sdStar5(vec2(p.x / h.x, -p.y / h.y), 1.0, 0.45) * min(h.x, h.y);
  }
  float f = max(uMaskA.z, 0.75);
  float m = 1.0 - smoothstep(-0.5 * f, 0.5 * f, d);
  return uMaskA.y > 0.5 ? 1.0 - m : m;
}

#ifdef FULL
// -------------------------------------------------------------- grade ----

vec2 cbcr(vec3 c) {
  return vec2(-0.1146 * c.r - 0.3854 * c.g + 0.5 * c.b, 0.5 * c.r - 0.4542 * c.g - 0.0458 * c.b);
}

vec3 rgb2hsl(vec3 c) {
  float mx = max(max(c.r, c.g), c.b);
  float mn = min(min(c.r, c.g), c.b);
  float l = (mx + mn) * 0.5;
  float d = mx - mn;
  if (d < 1e-5) return vec3(0.0, 0.0, l);
  float s = l > 0.5 ? d / (2.0 - mx - mn) : d / (mx + mn);
  float h;
  if (mx == c.r) h = (c.g - c.b) / d + (c.g < c.b ? 6.0 : 0.0);
  else if (mx == c.g) h = (c.b - c.r) / d + 2.0;
  else h = (c.r - c.g) / d + 4.0;
  return vec3(h * 60.0, s, l);
}

float hue2rgb(float p, float q, float t) {
  t = fract(t);
  if (t < 1.0 / 6.0) return p + (q - p) * 6.0 * t;
  if (t < 0.5) return q;
  if (t < 2.0 / 3.0) return p + (q - p) * (2.0 / 3.0 - t) * 6.0;
  return p;
}

vec3 hsl2rgb(vec3 hsl) {
  if (hsl.y <= 0.0) return vec3(hsl.z);
  float q = hsl.z < 0.5 ? hsl.z * (1.0 + hsl.y) : hsl.z + hsl.y - hsl.z * hsl.y;
  float p = 2.0 * hsl.z - q;
  float h = hsl.x / 360.0;
  return vec3(hue2rgb(p, q, h + 1.0 / 3.0), hue2rgb(p, q, h), hue2rgb(p, q, h - 1.0 / 3.0));
}

// Tent weights of the 8 hue bands; neighbouring tents sum to 1.
void hueWeights(float h, out vec4 w0, out vec4 w1) {
  vec4 c0 = vec4(0.0, 30.0, 60.0, 120.0);
  vec4 c1 = vec4(180.0, 225.0, 270.0, 315.0);
  vec4 left0 = vec4(45.0, 30.0, 30.0, 60.0);
  vec4 left1 = vec4(60.0, 45.0, 45.0, 45.0);
  vec4 right0 = vec4(30.0, 30.0, 60.0, 60.0);
  vec4 right1 = vec4(45.0, 45.0, 45.0, 45.0);
  vec4 d0 = mod(h - c0 + 180.0, 360.0) - 180.0;
  vec4 d1 = mod(h - c1 + 180.0, 360.0) - 180.0;
  w0 = clamp(1.0 - abs(d0) / mix(right0, left0, step(d0, vec4(0.0))), 0.0, 1.0);
  w1 = clamp(1.0 - abs(d1) / mix(right1, left1, step(d1, vec4(0.0))), 0.0, 1.0);
}

vec3 lutLookup(vec3 c) {
  float n = uLutInfo.x;
  float tiles = uLutInfo.y;
  vec2 atlas = uLutInfo.zw;
  vec3 x = clamp(c, 0.0, 1.0) * (n - 1.0);
  float b0 = floor(x.b);
  float b1 = min(b0 + 1.0, n - 1.0);
  vec2 rg = x.rg + 0.5;
  vec2 t0 = vec2(mod(b0, tiles), floor(b0 / tiles)) * n;
  vec2 t1 = vec2(mod(b1, tiles), floor(b1 / tiles)) * n;
  vec3 c0 = texture2D(uLut, (t0 + rg) / atlas).rgb;
  vec3 c1 = texture2D(uLut, (t1 + rg) / atlas).rgb;
  return mix(c0, c1, x.b - b0);
}

vec2 curveAt(float x) { return vec2(clamp(x, 0.0, 1.0) * (255.0 / 256.0) + 0.5 / 256.0, 0.5); }

float rnd(vec2 p) { return fract(sin(dot(p, vec2(12.9898, 78.233))) * 43758.5453); }
#endif

#ifdef BLEND
// -------------------------------------------------------------- blend ----

float blum(vec3 c) { return dot(c, vec3(0.3, 0.59, 0.11)); }
float bsat(vec3 c) { return max(max(c.r, c.g), c.b) - min(min(c.r, c.g), c.b); }
vec3 clipColor(vec3 c) {
  float l = blum(c);
  float n = min(min(c.r, c.g), c.b);
  float x = max(max(c.r, c.g), c.b);
  if (n < 0.0) c = l + (c - l) * l / max(l - n, 1e-5);
  if (x > 1.0) c = l + (c - l) * (1.0 - l) / max(x - l, 1e-5);
  return c;
}
vec3 setLum(vec3 c, float l) { return clipColor(c + (l - blum(c))); }
vec3 setSat(vec3 c, float s) {
  float mn = min(min(c.r, c.g), c.b);
  float mx = max(max(c.r, c.g), c.b);
  return mx > mn ? (c - mn) * s / (mx - mn) : vec3(0.0);
}
vec3 softLight(vec3 b, vec3 s) {
  vec3 d = mix(((16.0 * b - 12.0) * b + 4.0) * b, sqrt(b), step(0.25, b));
  return mix(b - (1.0 - 2.0 * s) * b * (1.0 - b), b + (2.0 * s - 1.0) * (d - b), step(0.5, s));
}
vec3 hardLight(vec3 b, vec3 s) {
  vec3 s2 = 2.0 * s - 1.0;
  return mix(b * 2.0 * s, b + s2 - b * s2, step(0.5, s));
}

vec3 blendColor(vec3 b, vec3 s, float mode) {
  if (mode < 1.5) return b * s;                                   // multiply
  if (mode < 2.5) return b + s - b * s;                           // screen
  if (mode < 3.5) return hardLight(s, b);                         // overlay
  if (mode < 4.5) return softLight(b, s);
  if (mode < 5.5) return hardLight(b, s);
  if (mode < 6.5) return min(b, s);                               // darken
  if (mode < 7.5) return max(b, s);                               // lighten
  if (mode < 8.5) return mix(min(vec3(1.0), b / max(1.0 - s, 1e-5)), vec3(1.0), step(0.99999, s)) * step(1e-5, b);  // colour dodge
  if (mode < 9.5) return mix(1.0 - min(vec3(1.0), (1.0 - b) / max(s, 1e-5)), vec3(1.0), step(0.99999, b));       // colour burn
  if (mode < 10.5) return max(b + s - 1.0, 0.0);                  // linear burn
  if (mode < 11.5) return min(b + s, 1.0);                        // add
  if (mode < 12.5) return max(b - s, 0.0);                        // subtract
  if (mode < 13.5) return abs(b - s);                             // difference
  if (mode < 14.5) return b + s - 2.0 * b * s;                    // exclusion
  if (mode < 15.5) return min(b / max(s, 1e-5), 1.0);             // divide
  if (mode < 16.5) return setLum(setSat(s, bsat(b)), blum(b));    // hue
  if (mode < 17.5) return setLum(setSat(b, bsat(s)), blum(b));    // saturation
  if (mode < 18.5) return setLum(s, blum(b));                     // colour
  return setLum(b, blum(s));                                      // luminosity
}
#endif

void main() {
  vec4 src = texture2D(uTex, vTexCoord);
  float a = src.a;
  vec3 c = unpremul(src);

#ifdef FULL
  if (uSharpen > 0.0) {
    vec3 n = unpremul(texture2D(uTex, vTexCoord + uTexelX)) + unpremul(texture2D(uTex, vTexCoord - uTexelX))
        + unpremul(texture2D(uTex, vTexCoord + uTexelY)) + unpremul(texture2D(uTex, vTexCoord - uTexelY));
    c = max(c + (c - n * 0.25) * uSharpen, 0.0);
  }
#endif

  c = toWorking(c);

#ifdef FULL
  if (uKey.w > 1.5) {
    float y = luma(c);
    float t = uKeyParams.x;
    float s = max(uKeyParams.y, 0.001);
    a *= uKeyParams.w > 0.5 ? 1.0 - smoothstep(1.0 - t - s, 1.0 - t, y) : smoothstep(t, t + s, y);
  } else if (uKey.w > 0.5) {
    float base = distance(cbcr(c), cbcr(uKey.rgb)) - uKeyParams.x * 0.4;
    a *= pow(clamp(base / max(uKeyParams.y * 0.4, 0.001), 0.0, 1.0), 1.5);
    float spill = pow(clamp(base / max(uKeyParams.z * 0.4, 0.001), 0.0, 1.0), 1.5);
    c = mix(vec3(luma(c)), c, spill);
  }
  if (uMatteOn > 0.5) {
    // Subject matte (rows top first) over the clip's visible source area.
    vec2 muv = vec2(uMatteRect.x + vQuad.x * uMatteRect.z, uMatteRect.y + (1.0 - vQuad.y) * uMatteRect.w);
    float m = smoothstep(uMatteParams.x - uMatteParams.y, uMatteParams.x + uMatteParams.y, texture2D(uMatte, muv).r);
    a *= uMatteParams.z > 0.5 ? 1.0 - m : m;
  }
  if (uTone.x != 1.0) c = pow(pow(max(c, 0.0), vec3(2.2)) * uTone.x, vec3(1.0 / 2.2));
#endif

  c = (uColorMatrix * vec4(c, 1.0)).rgb + uColorOffset.rgb;

#ifdef FULL
  c = (c - uTone.y) / max(uTone.z - uTone.y, 0.01);
  if (uHiSh.x != 0.0 || uHiSh.y != 0.0) {
    float y = clamp(luma(c), 0.0, 1.0);
    c += uHiSh.x * 0.25 * smoothstep(0.45, 1.0, y) + uHiSh.y * 0.25 * (1.0 - smoothstep(0.0, 0.55, y));
  }
  if (uTone.w != 0.0) {
    float sat = max(max(c.r, c.g), c.b) - min(min(c.r, c.g), c.b);
    c = mix(vec3(luma(c)), c, 1.0 + uTone.w * (1.0 - clamp(sat, 0.0, 1.0)));
  }
  c = clamp(c, 0.0, 1.0);
  if (uWheelsOn > 0.5) {
    c = pow(clamp(uGain * (c + uLift * (1.0 - c)), 0.0, 1.0), uGammaInv);
  }
  if (uHslOn > 0.5) {
    vec3 hsl = rgb2hsl(c);
    vec4 w0;
    vec4 w1;
    hueWeights(hsl.x, w0, w1);
    float k = smoothstep(0.0, 0.12, hsl.y);
    hsl.x = mod(hsl.x + (dot(w0, uHslH0) + dot(w1, uHslH1)) * k + 360.0, 360.0);
    hsl.y = clamp(hsl.y * (1.0 + (dot(w0, uHslS0) + dot(w1, uHslS1)) * k), 0.0, 1.0);
    hsl.z = clamp(hsl.z + (dot(w0, uHslL0) + dot(w1, uHslL1)) * 0.2 * k, 0.0, 1.0);
    c = hsl2rgb(hsl);
  }
  if (uCurvesOn > 0.5) {
    c = vec3(texture2D(uCurves, curveAt(c.r)).r, texture2D(uCurves, curveAt(c.g)).g, texture2D(uCurves, curveAt(c.b)).b);
  }
  if (uLutMix > 0.0) {
    c = mix(c, lutLookup(c), uLutMix);
  }
  if (uVignette.x != 0.0) {
    float r = length(vQuad * 2.0 - 1.0) * 0.7071;
    float inner = mix(0.15, 0.95, uVignette.y);
    float v = smoothstep(inner, inner + mix(0.05, 0.9, uVignette.z), r);
    c = uVignette.x > 0.0 ? c * (1.0 - uVignette.x * v) : mix(c, vec3(1.0), -uVignette.x * v);
  }
  if (uGrain.x > 0.0) {
    float n = rnd(floor(gl_FragCoord.xy / uGrain.y) + uGrain.z) - 0.5;
    c += n * uGrain.x * 0.3 * (1.0 - abs(luma(c) - 0.5) * 1.2);
  }
#endif

  c = clamp(c, 0.0, uHdrWhite > 0.0 ? 1.2 : 1.0);
  a *= uAlpha * maskAlpha();

#ifdef BLEND
  vec3 b = outputToWorking(texture2D(uBackdrop, gl_FragCoord.xy / uOutputSize).rgb);
  c = clamp(blendColor(b, c, uBlendMode), 0.0, 1.2);
#endif

  c = fromWorking(c);
  gl_FragColor = vec4(c * a, a);
}
"""
}
