package com.justunknown.just_video_engine.gl

import com.justunknown.just_video_engine.PlanEffect
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * Colour effects folded into one affine transform `rgb' = M · rgb + o`,
 * evaluated per frame so effect parameters can be keyframed and updated live.
 *
 * These definitions are the reference for every engine backend.
 */
internal class ColorTransform {
    /** Column-major 4×4 for GLSL (`mat4`); rgb in the upper-left 3×3. */
    val matrix = FloatArray(16)
    val offset = FloatArray(4)

    /** Gaussian blur sigma in source pixels at 1080p (0 = none). */
    var blurSigma = 0f

    private val m = DoubleArray(9)
    private val o = DoubleArray(3)

    fun reset() {
        for (i in 0 until 9) m[i] = if (i % 4 == 0) 1.0 else 0.0
        o.fill(0.0)
        blurSigma = 0f
    }

    /** No colour change (and the GL arrays updated to match). */
    fun identity(): ColorTransform {
        reset()
        writeArrays()
        return this
    }

    /** Applies [effects] at clip-local time [localUs]. */
    fun build(effects: List<PlanEffect>, localUs: Long): ColorTransform {
        reset()
        for (e in effects) {
            fun p(key: String, default: Double = 0.0) = e.params[key]?.at(localUs) ?: default
            when (e.type) {
                "adjust.brightness" -> addOffset(p("amount") * 0.4)
                "adjust.contrast" -> {
                    val c = p("amount").coerceIn(-1.0, 1.0)
                    val f = if (c >= 0) 1 / max(0.1, 1 - c * 0.9) else 1 + c
                    scaleAround(f, 0.5)
                }
                "adjust.saturation" -> saturate(1 + p("amount") / 100)
                "adjust.hue" -> hueRotate(p("degrees"))
                "adjust.lightness" -> {
                    val k = (p("amount") / 100).coerceIn(-1.0, 1.0)
                    if (k >= 0) {
                        scaleAround(1 - k, 1.0)
                    } else {
                        scaleAround(1 + k, 0.0)
                    }
                }
                "adjust.temperature" -> {
                    val t = p("amount").coerceIn(-1.0, 1.0)
                    multiply(doubleArrayOf(1 + 0.2 * t, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1 - 0.2 * t), DoubleArray(3))
                }
                "adjust.tint" -> {
                    val t = p("amount").coerceIn(-1.0, 1.0)
                    multiply(doubleArrayOf(1 + 0.1 * t, 0.0, 0.0, 0.0, 1 - 0.2 * t, 0.0, 0.0, 0.0, 1 + 0.1 * t), DoubleArray(3))
                }
                "adjust.fade" -> {
                    // Lifted blacks, softer whites: a film fade.
                    val f = (p("amount") / 100).coerceIn(0.0, 1.0)
                    multiply(
                        doubleArrayOf(1 - 0.25 * f, 0.0, 0.0, 0.0, 1 - 0.25 * f, 0.0, 0.0, 0.0, 1 - 0.25 * f),
                        doubleArrayOf(0.15 * f, 0.15 * f, 0.15 * f),
                    )
                }
                "filter.mono" -> saturate(0.0)
                "filter.sepia" -> multiply(
                    doubleArrayOf(0.393, 0.769, 0.189, 0.349, 0.686, 0.168, 0.272, 0.534, 0.131),
                    DoubleArray(3),
                )
                "filter.invert" -> multiply(
                    doubleArrayOf(-1.0, 0.0, 0.0, 0.0, -1.0, 0.0, 0.0, 0.0, -1.0),
                    doubleArrayOf(1.0, 1.0, 1.0),
                )
                "blur.gaussian" -> blurSigma = max(blurSigma, p("sigma", 8.0).toFloat())
            }
        }
        writeArrays()
        return this
    }

    /** Row-major m → column-major GL matrix. */
    private fun writeArrays() {
        matrix.fill(0f)
        for (r in 0 until 3) for (c in 0 until 3) matrix[c * 4 + r] = m[r * 3 + c].toFloat()
        matrix[15] = 1f
        for (i in 0 until 3) offset[i] = o[i].toFloat()
        offset[3] = 0f
    }

    val isIdentity: Boolean
        get() {
            for (i in 0 until 9) if (m[i] != if (i % 4 == 0) 1.0 else 0.0) return false
            return o.all { it == 0.0 }
        }

    private fun addOffset(v: Double) {
        for (i in 0 until 3) o[i] += v
    }

    /** rgb' = (rgb - pivot) * f + pivot. */
    private fun scaleAround(f: Double, pivot: Double) {
        multiply(doubleArrayOf(f, 0.0, 0.0, 0.0, f, 0.0, 0.0, 0.0, f), doubleArrayOf(pivot * (1 - f), pivot * (1 - f), pivot * (1 - f)))
    }

    private fun saturate(s: Double) {
        val lr = 0.2126
        val lg = 0.7152
        val lb = 0.0722
        multiply(
            doubleArrayOf(
                lr * (1 - s) + s, lg * (1 - s), lb * (1 - s),
                lr * (1 - s), lg * (1 - s) + s, lb * (1 - s),
                lr * (1 - s), lg * (1 - s), lb * (1 - s) + s,
            ),
            DoubleArray(3),
        )
    }

    /** Rotation around the grey axis. */
    private fun hueRotate(degrees: Double) {
        val a = Math.toRadians(degrees)
        val c = cos(a)
        val s = sin(a)
        val k = 1.0 / 3
        val sq = sqrt(k)
        multiply(
            doubleArrayOf(
                c + (1 - c) * k, k * (1 - c) - sq * s, k * (1 - c) + sq * s,
                k * (1 - c) + sq * s, c + k * (1 - c), k * (1 - c) - sq * s,
                k * (1 - c) - sq * s, k * (1 - c) + sq * s, c + k * (1 - c),
            ),
            DoubleArray(3),
        )
    }

    /** Applies `x' = a·x + b` after the current transform. */
    private fun multiply(a: DoubleArray, b: DoubleArray) {
        val nm = DoubleArray(9)
        val no = DoubleArray(3)
        for (r in 0 until 3) {
            for (c in 0 until 3) {
                var sum = 0.0
                for (k in 0 until 3) sum += a[r * 3 + k] * m[k * 3 + c]
                nm[r * 3 + c] = sum
            }
            var off = b[r]
            for (k in 0 until 3) off += a[r * 3 + k] * o[k]
            no[r] = off
        }
        System.arraycopy(nm, 0, m, 0, 9)
        System.arraycopy(no, 0, o, 0, 3)
    }
}
