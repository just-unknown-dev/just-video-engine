package com.justunknown.just_video_engine.analysis

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sqrt

/**
 * Finds hard cuts: a frame whose luma histogram and coarse layout differ from
 * the previous frame much more than recent frames differed from each other.
 */
internal class SceneDetector(sensitivity: Double) {
    private val s = sensitivity.coerceIn(0.0, 1.0)
    private val absolute = 0.55 - 0.35 * s
    private val relative = 4.0 - 2.2 * s
    private val minSceneUs = 500_000L

    private var previous: DoubleArray? = null
    private val recent = ArrayDeque<Double>()
    private var lastCutUs = Long.MIN_VALUE / 2
    val cuts = mutableListOf<Long>()

    fun add(frame: SampledFrame) {
        val signature = signature(frame)
        val prev = previous
        previous = signature
        if (prev == null) return
        var hist = 0.0
        for (i in 0 until HIST) hist += abs(signature[i] - prev[i])
        var grid = 0.0
        for (i in HIST until signature.size) grid += abs(signature[i] - prev[i])
        val d = hist / 2 + grid / (signature.size - HIST)
        val mean = if (recent.isEmpty()) 0.0 else recent.average()
        if (d > absolute && d > mean * relative && frame.timeUs - lastCutUs >= minSceneUs) {
            cuts += frame.timeUs
            lastCutUs = frame.timeUs
            recent.clear()
        } else {
            recent.addLast(d)
            if (recent.size > 12) recent.removeFirst()
        }
    }

    /** 32-bin normalised luma histogram + 4×4 grid of mean luma (0..1). */
    private fun signature(f: SampledFrame): DoubleArray {
        val out = DoubleArray(HIST + 16)
        val gridSum = DoubleArray(16)
        val gridCount = IntArray(16)
        for (y in 0 until f.height) {
            val gy = min(3, y * 4 / f.height)
            for (x in 0 until f.width) {
                val l = f.lumaAt(x, y)
                out[l * HIST / 256] += 1.0
                val g = gy * 4 + min(3, x * 4 / f.width)
                gridSum[g] += l.toDouble()
                gridCount[g]++
            }
        }
        val total = (f.width * f.height).toDouble()
        for (i in 0 until HIST) out[i] /= total
        for (i in 0 until 16) out[HIST + i] = gridSum[i] / max(1, gridCount[i]) / 255.0
        return out
    }

    companion object {
        private const val HIST = 32
    }
}

/**
 * Follows a rectangle through frames by normalised cross-correlation of a
 * luma template in a search window around its last position. The template
 * adapts slowly while matches are confident, so gradual changes are followed.
 */
internal class RegionTracker(first: SampledFrame, x: Double, y: Double, w: Double, h: Double) {
    private val tw: Int
    private val th: Int
    private var template: FloatArray
    private var cx: Double
    private var cy: Double

    init {
        tw = (w * first.width).roundToInt().coerceIn(6, max(6, first.width / 2))
        th = (h * first.height).roundToInt().coerceIn(6, max(6, first.height / 2))
        cx = x * first.width
        cy = y * first.height
        template = patch(first, (cx - tw / 2.0).roundToInt(), (cy - th / 2.0).roundToInt())
    }

    /** Centre (0..1) and match confidence (0..1) in [frame]. */
    fun track(frame: SampledFrame): Triple<Double, Double, Double> {
        val rx = max(tw, 12)
        val ry = max(th, 12)
        val x0 = (cx - tw / 2.0).roundToInt()
        val y0 = (cy - th / 2.0).roundToInt()
        var best = -2.0
        var bx = x0
        var by = y0
        // Coarse pass every 2 px, then refine around the best.
        for (pass in 0..1) {
            val stepPx = if (pass == 0) 2 else 1
            val cxs = if (pass == 0) x0 else bx
            val cys = if (pass == 0) y0 else by
            val r = if (pass == 0) rx else 2
            val rY = if (pass == 0) ry else 2
            var py = cys - rY
            while (py <= cys + rY) {
                var px = cxs - r
                while (px <= cxs + r) {
                    if (px >= 0 && py >= 0 && px + tw <= frame.width && py + th <= frame.height) {
                        val score = ncc(frame, px, py)
                        if (score > best) {
                            best = score
                            bx = px
                            by = py
                        }
                    }
                    px += stepPx
                }
                py += stepPx
            }
        }
        if (best > 0.5) {
            cx = bx + tw / 2.0
            cy = by + th / 2.0
            if (best > 0.75) {
                val fresh = patch(frame, bx, by)
                for (i in template.indices) template[i] = template[i] * 0.9f + fresh[i] * 0.1f
            }
        }
        return Triple(cx / frame.width, cy / frame.height, best.coerceIn(0.0, 1.0))
    }

    private fun patch(f: SampledFrame, px: Int, py: Int): FloatArray {
        val out = FloatArray(tw * th)
        for (y in 0 until th) for (x in 0 until tw) {
            out[y * tw + x] = f.lumaAt((px + x).coerceIn(0, f.width - 1), (py + y).coerceIn(0, f.height - 1)).toFloat()
        }
        return out
    }

    private fun ncc(f: SampledFrame, px: Int, py: Int): Double {
        var sumA = 0.0
        var sumB = 0.0
        var sumAA = 0.0
        var sumBB = 0.0
        var sumAB = 0.0
        val n = tw * th
        for (y in 0 until th) {
            val row = (py + y) * f.width + px
            for (x in 0 until tw) {
                val a = template[y * tw + x].toDouble()
                val b = (f.luma[row + x].toInt() and 0xFF).toDouble()
                sumA += a
                sumB += b
                sumAA += a * a
                sumBB += b * b
                sumAB += a * b
            }
        }
        val cov = sumAB - sumA * sumB / n
        val va = sumAA - sumA * sumA / n
        val vb = sumBB - sumB * sumB / n
        if (va <= 1e-6 || vb <= 1e-6) return 0.0
        return cov / sqrt(va * vb)
    }
}
