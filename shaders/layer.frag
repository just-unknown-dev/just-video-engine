#version 460 core

// One layer of the Flutter compositor (desktop and web engines): placement,
// crop, colour grade, keys, mask and blend mode. A port of the Android
// compositor's shader (android/.../gl/Shaders.kt), which is the reference for
// every formula here; keep the two in step.
//
// Drawn over the layer's bounding box in output pixels with an identity
// transform, so FlutterFragCoord() is the output pixel on every renderer. The
// layer's placement is inverted per fragment instead of transforming the
// geometry.

#include <flutter/runtime_effect.glsl>

precision highp float;

// Placement (output pixels; rotation clockwise as cos, sin; flip as ±1).
uniform vec2 uOutput;
uniform vec2 uCenter;
uniform vec2 uHalf;
uniform vec2 uRot;
uniform vec2 uFlip;

// Quad uv (0..1, y down) → texture uv: tex = mat2(uTexA) * uv + uTexB.
uniform vec4 uTexA;
uniform vec2 uTexB;

// Affine colour adjustments: rows of a 3×4 matrix (offset in w).
uniform vec4 uCm0;
uniform vec4 uCm1;
uniform vec4 uCm2;
uniform float uAlpha;
// 0 = SDR as-is, 2 = HLG signal, 3 = PQ signal.
uniform float uSourceSpace;

// Mask: A = (shape, invert, feather px, roundness), B = (centre px, half size px).
uniform vec4 uMaskA;
uniform vec4 uMaskB;
uniform vec2 uMaskRot;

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
uniform float uLutMix;
uniform vec4 uLutInfo;    // size, tiles per row, atlas width, atlas height
uniform float uSharpen;
uniform vec2 uTexelX;
uniform vec2 uTexelY;
uniform vec4 uVignette;   // amount, size, feather
uniform vec4 uGrain;      // amount, size px, seed
uniform float uMatteOn;
uniform vec4 uMatteRect;  // visible part of the source: left, top, width, height (0..1)
uniform vec4 uMatteParams;// threshold, softness, invert
uniform float uBlendMode; // 0 normal, else LayerBlend index

uniform sampler2D uTex;
uniform sampler2D uCurves;
uniform sampler2D uLut;
uniform sampler2D uMatte;
uniform sampler2D uBackdrop;

out vec4 fragColor;

float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }

vec3 unpremul(vec4 c) { return c.a > 0.0 ? c.rgb / c.a : vec3(0.0); }

// ---------------------------------------------------------------- HDR ----

float hlgInv(float s) {
  s = max(s, 0.0);
  return s <= 0.5 ? s * s / 3.0 : (exp((s - 0.55991073) / 0.17883277) + 0.28466892) / 12.0;
}

vec3 pqToLinear(vec3 e) {
  vec3 p = pow(max(e, 0.0), vec3(1.0 / 78.84375));
  return pow(max(p - 0.8359375, 0.0) / (18.8515625 - 18.6875 * p), vec3(1.0 / 0.1593017578125));
}

vec3 bt2020to709(vec3 c) {
  return mat3(1.6605, -0.1246, -0.0182, -0.5876, 1.1329, -0.1006, -0.0728, -0.0083, 1.1187) * c;
}

vec3 hdrToSdr(vec3 x) {
  x = max(bt2020to709(x), 0.0);
  vec3 k = 0.8 + 0.2 * (1.0 - exp(-(x - 0.8) / 0.2));
  x = mix(x, k, step(0.8, x));
  return pow(clamp(x, 0.0, 1.0), vec3(1.0 / 2.2));
}

vec3 toWorking(vec3 c) {
  if (uSourceSpace > 2.5) return hdrToSdr(pqToLinear(c) * (10000.0 / 203.0));
  if (uSourceSpace > 1.5) return hdrToSdr(vec3(hlgInv(c.r), hlgInv(c.g), hlgInv(c.b)) / 0.2650);
  return c;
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

// [q] is the offset from the quad centre in pixels (y down).
float maskAlpha(vec2 q) {
  float shape = uMaskA.x;
  if (shape < 0.5) return 1.0;
  vec2 p = q - uMaskB.xy;
  p = vec2(uMaskRot.x * p.x + uMaskRot.y * p.y, -uMaskRot.y * p.x + uMaskRot.x * p.y);
  vec2 h = max(uMaskB.zw, vec2(1.0));
  float d;
  if (shape < 1.5) {
    d = p.y;
  } else if (shape < 2.5) {
    d = abs(p.y) - h.y;
  } else if (shape < 3.5) {
    d = (length(p / h) - 1.0) * min(h.x, h.y);
  } else if (shape < 4.5) {
    float r = clamp(uMaskA.w, 0.0, 1.0) * min(h.x, h.y);
    vec2 e = abs(p) - h + r;
    d = length(max(e, 0.0)) + min(max(e.x, e.y), 0.0) - r;
  } else if (shape < 5.5) {
    vec2 hq = vec2(p.x / h.x * 0.62, -p.y / h.y * 0.58 + 0.45);
    d = sdHeart(hq) * min(h.x, h.y) / 0.6;
  } else {
    d = sdStar5(vec2(p.x / h.x, -p.y / h.y), 1.0, 0.45) * min(h.x, h.y);
  }
  float f = max(uMaskA.z, 0.75);
  float m = 1.0 - smoothstep(-0.5 * f, 0.5 * f, d);
  return uMaskA.y > 0.5 ? 1.0 - m : m;
}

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
  if (mx == c.r) {
    h = (c.g - c.b) / d + (c.g < c.b ? 6.0 : 0.0);
  } else if (mx == c.g) {
    h = (c.b - c.r) / d + 2.0;
  } else {
    h = (c.r - c.g) / d + 4.0;
  }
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

// Tent weights of the 8 hue bands (red, orange, yellow, green | aqua, blue,
// purple, magenta); neighbouring tents sum to 1.
vec4 hueWeights(float h, vec4 c, vec4 left, vec4 right) {
  vec4 d = mod(h - c + 180.0, 360.0) - 180.0;
  return clamp(1.0 - abs(d) / mix(right, left, step(d, vec4(0.0))), 0.0, 1.0);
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
  vec3 c0 = texture(uLut, (t0 + rg) / atlas).rgb;
  vec3 c1 = texture(uLut, (t1 + rg) / atlas).rgb;
  return mix(c0, c1, x.b - b0);
}

vec2 curveAt(float x) { return vec2(clamp(x, 0.0, 1.0) * (255.0 / 256.0) + 0.5 / 256.0, 0.5); }

float rnd(vec2 p) { return fract(sin(dot(p, vec2(12.9898, 78.233))) * 43758.5453); }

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
  if (mode < 1.5) return b * s;
  if (mode < 2.5) return b + s - b * s;
  if (mode < 3.5) return hardLight(s, b);
  if (mode < 4.5) return softLight(b, s);
  if (mode < 5.5) return hardLight(b, s);
  if (mode < 6.5) return min(b, s);
  if (mode < 7.5) return max(b, s);
  if (mode < 8.5) return mix(min(vec3(1.0), b / max(1.0 - s, 1e-5)), vec3(1.0), step(0.99999, s)) * step(1e-5, b);
  if (mode < 9.5) return mix(1.0 - min(vec3(1.0), (1.0 - b) / max(s, 1e-5)), vec3(1.0), step(0.99999, b));
  if (mode < 10.5) return max(b + s - 1.0, 0.0);
  if (mode < 11.5) return min(b + s, 1.0);
  if (mode < 12.5) return max(b - s, 0.0);
  if (mode < 13.5) return abs(b - s);
  if (mode < 14.5) return b + s - 2.0 * b * s;
  if (mode < 15.5) return min(b / max(s, 1e-5), 1.0);
  if (mode < 16.5) return setLum(setSat(s, bsat(b)), blum(b));
  if (mode < 17.5) return setLum(setSat(b, bsat(s)), blum(b));
  if (mode < 18.5) return setLum(s, blum(b));
  return setLum(b, blum(s));
}

// The layer's colour, premultiplied, at output pixel [frag]. [q] is the offset
// from the layer's centre in its own frame and [coverage] the share of the
// pixel inside the quad.
vec4 layerColor(vec2 frag, vec2 q, float coverage) {
  q *= uFlip;
  vec2 uv = clamp(q / (2.0 * uHalf) + 0.5, 0.0, 1.0);
  vec2 tuv = mat2(uTexA.xy, uTexA.zw) * uv + uTexB;

  vec4 src = texture(uTex, tuv);
  float a = src.a;
  vec3 c = unpremul(src);

  if (uSharpen > 0.0) {
    vec3 n = unpremul(texture(uTex, tuv + uTexelX)) + unpremul(texture(uTex, tuv - uTexelX))
        + unpremul(texture(uTex, tuv + uTexelY)) + unpremul(texture(uTex, tuv - uTexelY));
    c = max(c + (c - n * 0.25) * uSharpen, 0.0);
  }

  c = toWorking(c);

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
    vec2 muv = vec2(uMatteRect.x + uv.x * uMatteRect.z, uMatteRect.y + uv.y * uMatteRect.w);
    float m = smoothstep(uMatteParams.x - uMatteParams.y, uMatteParams.x + uMatteParams.y, texture(uMatte, muv).r);
    a *= uMatteParams.z > 0.5 ? 1.0 - m : m;
  }
  if (uTone.x != 1.0) c = pow(pow(max(c, 0.0), vec3(2.2)) * uTone.x, vec3(1.0 / 2.2));

  c = vec3(dot(uCm0.xyz, c) + uCm0.w, dot(uCm1.xyz, c) + uCm1.w, dot(uCm2.xyz, c) + uCm2.w);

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
    vec4 w0 = hueWeights(hsl.x, vec4(0.0, 30.0, 60.0, 120.0), vec4(45.0, 30.0, 30.0, 60.0), vec4(30.0, 30.0, 60.0, 60.0));
    vec4 w1 = hueWeights(hsl.x, vec4(180.0, 225.0, 270.0, 315.0), vec4(60.0, 45.0, 45.0, 45.0), vec4(45.0, 45.0, 45.0, 45.0));
    float k = smoothstep(0.0, 0.12, hsl.y);
    hsl.x = mod(hsl.x + (dot(w0, uHslH0) + dot(w1, uHslH1)) * k + 360.0, 360.0);
    hsl.y = clamp(hsl.y * (1.0 + (dot(w0, uHslS0) + dot(w1, uHslS1)) * k), 0.0, 1.0);
    hsl.z = clamp(hsl.z + (dot(w0, uHslL0) + dot(w1, uHslL1)) * 0.2 * k, 0.0, 1.0);
    c = hsl2rgb(hsl);
  }
  if (uCurvesOn > 0.5) {
    c = vec3(texture(uCurves, curveAt(c.r)).r, texture(uCurves, curveAt(c.g)).g, texture(uCurves, curveAt(c.b)).b);
  }
  if (uLutMix > 0.0) {
    c = mix(c, lutLookup(c), uLutMix);
  }
  if (uVignette.x != 0.0) {
    float r = length(uv * 2.0 - 1.0) * 0.7071;
    float inner = mix(0.15, 0.95, uVignette.y);
    float v = smoothstep(inner, inner + mix(0.05, 0.9, uVignette.z), r);
    c = uVignette.x > 0.0 ? c * (1.0 - uVignette.x * v) : mix(c, vec3(1.0), -uVignette.x * v);
  }
  if (uGrain.x > 0.0) {
    float n = rnd(floor(frag / uGrain.y) + uGrain.z) - 0.5;
    c += n * uGrain.x * 0.3 * (1.0 - abs(luma(c) - 0.5) * 1.2);
  }

  c = clamp(c, 0.0, 1.0);
  a *= clamp(uAlpha, 0.0, 1.0) * maskAlpha(q * vec2(1.0, 1.0)) * coverage;

  if (uBlendMode > 0.5) {
    vec3 b = unpremul(texture(uBackdrop, frag / uOutput));
    c = clamp(blendColor(b, c, uBlendMode), 0.0, 1.0);
  }

  return vec4(c * a, a);
}

void main() {
  vec2 frag = FlutterFragCoord().xy;

  // Into the layer's own frame: offset from its centre, rotation undone.
  vec2 d = frag - uCenter;
  vec2 q = vec2(uRot.x * d.x + uRot.y * d.y, -uRot.y * d.x + uRot.x * d.y);
  // Anti-aliased edges: coverage of the quad within half a pixel.
  vec2 edge = clamp(uHalf - abs(q) + 0.5, 0.0, 1.0);
  float coverage = edge.x * edge.y;
  // No early exit from main(): one beside texture sampling can break the
  // shader's compilation on Windows (https://github.com/flutter/flutter/issues/190809).
  if (coverage > 0.0) {
    fragColor = layerColor(frag, q, coverage);
  } else {
    fragColor = vec4(0.0);
  }
}
