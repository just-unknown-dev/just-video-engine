package com.justunknown.just_video_engine.gl

import com.justunknown.just_video_engine.PlanEffect
import kotlin.math.max
import kotlin.math.pow

/**
 * Every colour effect of a layer at one moment, as shader inputs.
 *
 * The affine adjustments fold into [color]; the rest are the `FULL` shader
 * stages, and [full] says whether any of them is active.
 */
internal class Grade {
    val color = ColorTransform()
    var full = false
        private set

    // Keys: rgb + type (0 none, 1 chroma, 2 luma); params per Shaders.
    val key = FloatArray(4)
    val keyParams = FloatArray(4)

    var sharpen = 0f
        private set

    /** Exposure multiplier, black point, white point, vibrance. */
    val tone = FloatArray(4)
    var highlights = 0f
        private set
    var shadows = 0f
        private set

    var wheelsOn = false
        private set
    val lift = FloatArray(3)
    val gammaInv = FloatArray(3)
    val gain = FloatArray(3)

    var hslOn = false
        private set

    /** Per band (8): hue shift in degrees, saturation and luminance (-1..1). */
    val hslH = FloatArray(8)
    val hslS = FloatArray(8)
    val hslL = FloatArray(8)

    /** The 20 curve outputs (4 channels × 5 points), or null when flat. */
    var curves: FloatArray? = null
        private set
    private val curveValues = FloatArray(CURVE_PARAMS)

    var lutResource: String? = null
        private set
    var lutMix = 0f
        private set

    /** Amount (-1..1), size (0..1), feather (0..1). */
    val vignette = FloatArray(3)

    /** Amount (0..1), size in output pixels. */
    val grain = FloatArray(2)

    /** Subject matte file (background removal) and threshold, softness, invert. */
    var matteResource: String? = null
        private set
    val matte = FloatArray(3)

    val blurSigma get() = color.blurSigma

    private fun reset() {
        full = false
        key.fill(0f)
        keyParams.fill(0f)
        sharpen = 0f
        tone[0] = 1f
        tone[1] = 0f
        tone[2] = 1f
        tone[3] = 0f
        highlights = 0f
        shadows = 0f
        wheelsOn = false
        lift.fill(0f)
        gammaInv.fill(1f)
        gain.fill(1f)
        hslOn = false
        hslH.fill(0f)
        hslS.fill(0f)
        hslL.fill(0f)
        curves = null
        lutResource = null
        lutMix = 0f
        vignette.fill(0f)
        grain[0] = 0f
        grain[1] = 1f
        matteResource = null
        matte.fill(0f)
    }

    /** Evaluates [effects] at clip-local time [localUs]; [outputScale] = output height / 1080. */
    fun build(effects: List<PlanEffect>, localUs: Long, outputScale: Float = 1f): Grade {
        reset()
        color.build(effects, localUs)
        for (e in effects) {
            fun p(key: String, default: Double = 0.0) = e.params[key]?.at(localUs) ?: default
            when (e.type) {
                "adjust.exposure" -> tone[0] = 2.0.pow(p("stops").coerceIn(-3.0, 3.0)).toFloat()
                "adjust.whites" -> tone[2] = (1 - p("amount") / 100 * 0.15).toFloat()
                "adjust.blacks" -> tone[1] = (-p("amount") / 100 * 0.12).toFloat()
                "adjust.highlights" -> highlights = (p("amount") / 100).toFloat()
                "adjust.shadows" -> shadows = (p("amount") / 100).toFloat()
                "adjust.vibrance" -> tone[3] = (p("amount") / 100).toFloat()
                "detail.sharpen" -> sharpen = (p("amount") / 100 * 1.5).toFloat()
                "detail.vignette" -> {
                    vignette[0] = (p("amount", 50.0) / 100).toFloat()
                    vignette[1] = (p("size", 50.0) / 100).toFloat()
                    vignette[2] = (p("feather", 60.0) / 100).toFloat()
                }
                "detail.grain" -> {
                    grain[0] = (p("amount", 35.0) / 100).toFloat()
                    grain[1] = max(1.0, p("size", 1.5) * outputScale).toFloat()
                }
                "color.wheels" -> buildWheels(::p)
                "color.hsl" -> {
                    for (i in 0 until 8) {
                        val band = HSL_BANDS[i]
                        hslH[i] = (p("${band}H") / 100 * 30).toFloat()
                        hslS[i] = (p("${band}S") / 100).toFloat()
                        hslL[i] = (p("${band}L") / 100).toFloat()
                    }
                    hslOn = hslH.any { it != 0f } || hslS.any { it != 0f } || hslL.any { it != 0f }
                }
                "color.curves" -> {
                    var flat = true
                    for (c in 0 until 4) {
                        for (i in 0 until 5) {
                            val v = p("${CURVE_CHANNELS[c]}$i", i / 4.0).toFloat()
                            curveValues[c * 5 + i] = v
                            if (kotlin.math.abs(v - i / 4f) > 1e-4f) flat = false
                        }
                    }
                    curves = if (flat) null else curveValues
                }
                "color.lut" -> {
                    lutResource = e.resource
                    lutMix = if (e.resource == null) 0f else p("intensity", 1.0).toFloat().coerceIn(0f, 1f)
                }
                "key.chroma" -> {
                    key[0] = p("r", 0.0).toFloat()
                    key[1] = p("g", 0.85).toFloat()
                    key[2] = p("b", 0.25).toFloat()
                    key[3] = 1f
                    keyParams[0] = p("similarity", 0.3).toFloat()
                    keyParams[1] = p("smoothness", 0.1).toFloat()
                    keyParams[2] = p("spill", 0.5).toFloat()
                }
                "key.matte" -> {
                    matteResource = e.resource
                    matte[0] = p("threshold", 0.5).toFloat()
                    matte[1] = p("softness", 0.15).toFloat().coerceAtLeast(0.001f)
                    matte[2] = p("invert").toFloat()
                }
                "key.luma" -> {
                    key[3] = 2f
                    keyParams[0] = p("threshold", 0.2).toFloat()
                    keyParams[1] = p("smoothness", 0.1).toFloat()
                    keyParams[3] = p("invert").toFloat()
                }
            }
        }
        full = key[3] != 0f || sharpen > 0f || tone[0] != 1f || tone[1] != 0f || tone[2] != 1f || tone[3] != 0f ||
            highlights != 0f || shadows != 0f || wheelsOn || hslOn || curves != null || lutMix > 0f ||
            vignette[0] != 0f || grain[0] > 0f || matteResource != null
        return this
    }

    /** Lift adds at the blacks, gain multiplies, gamma bends the mids (per channel). */
    private fun buildWheels(p: (String, Double) -> Double) {
        fun tint(x: Double, y: Double, out: FloatArray, scale: Double) {
            // (x, y) as Cb/Cr → an RGB offset with no luma (BT.709).
            val cb = x * scale
            val cr = y * scale
            out[0] = (1.5748 * cr).toFloat()
            out[1] = (-0.1873 * cb - 0.4681 * cr).toFloat()
            out[2] = (1.8556 * cb).toFloat()
        }
        val t = FloatArray(3)
        tint(p("liftX", 0.0), p("liftY", 0.0), t, 0.12)
        val liftL = p("liftL", 0.0) * 0.15
        for (i in 0 until 3) lift[i] = (t[i] + liftL).toFloat()
        tint(p("gainX", 0.0), p("gainY", 0.0), t, 0.25)
        val gainL = p("gainL", 0.0) * 0.5
        for (i in 0 until 3) gain[i] = (1 + t[i] + gainL).toFloat().coerceAtLeast(0f)
        tint(p("gammaX", 0.0), p("gammaY", 0.0), t, 0.25)
        val gammaL = p("gammaL", 0.0) * 0.5
        for (i in 0 until 3) {
            val g = (1 + t[i] + gammaL).coerceIn(0.2, 5.0)
            gammaInv[i] = (1 / g).toFloat()
        }
        wheelsOn = lift.any { it != 0f } || gain.any { it != 1f } || gammaInv.any { it != 1f }
    }

    companion object {
        val HSL_BANDS = arrayOf("red", "orange", "yellow", "green", "aqua", "blue", "purple", "magenta")
        val CURVE_CHANNELS = arrayOf("master", "red", "green", "blue")
        const val CURVE_PARAMS = 20
    }
}
