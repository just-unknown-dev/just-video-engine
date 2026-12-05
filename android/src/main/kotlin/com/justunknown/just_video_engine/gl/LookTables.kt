package com.justunknown.just_video_engine.gl

import android.content.Context
import android.net.Uri
import android.opengl.GLES20
import android.util.Log
import io.flutter.FlutterInjector
import java.io.InputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sqrt

/**
 * GPU tables for grading: 3D LUTs (as 2D atlases of blue slices) and the
 * per-channel curves texture. Must be used on the GL thread.
 */
internal class LookTables(private val context: Context) {

    class Lut(val texId: Int, val size: Int, val tilesPerRow: Int, val atlasWidth: Int, val atlasHeight: Int)

    private val luts = HashMap<String, Lut?>()
    private var curvesTex = 0
    private val uploadedCurves = FloatArray(Grade.CURVE_PARAMS) { -1f }
    private val curveBytes = ByteBuffer.allocateDirect(256 * 4).order(ByteOrder.nativeOrder())

    /** The LUT for [resource] (loaded once), or null if it cannot be read. */
    fun lut(resource: String): Lut? {
        if (luts.containsKey(resource)) return luts[resource]
        val lut = runCatching { open(resource).use { load(parseCube(it)) } }
            .onFailure { Log.w(TAG, "Cannot load LUT $resource", it) }
            .getOrNull()
        luts[resource] = lut
        return lut
    }

    private fun open(resource: String): InputStream {
        if (resource.startsWith("asset:")) {
            val key = FlutterInjector.instance().flutterLoader().getLookupKeyForAsset(resource.removePrefix("asset:"))
            return context.assets.open(key)
        }
        return context.contentResolver.openInputStream(Uri.parse(resource)) ?: error("No stream for $resource")
    }

    private class Cube(val size: Int, val data: FloatArray)

    /** Parses an Adobe/Resolve `.cube` 3D LUT (red varies fastest). */
    private fun parseCube(input: InputStream): Cube {
        var size = 0
        val min = floatArrayOf(0f, 0f, 0f)
        val max = floatArrayOf(1f, 1f, 1f)
        var data: FloatArray? = null
        var count = 0
        input.bufferedReader().useLines { lines ->
            for (raw in lines) {
                val line = raw.trim()
                if (line.isEmpty() || line.startsWith("#")) continue
                val first = line[0]
                if (first.isLetter()) {
                    val parts = line.split(Regex("\\s+"))
                    when (parts[0].uppercase()) {
                        "LUT_3D_SIZE" -> {
                            size = parts[1].toInt()
                            require(size in 2..128) { "Unsupported LUT size $size" }
                            data = FloatArray(size * size * size * 3)
                        }
                        "LUT_1D_SIZE" -> error("1D LUTs are not supported")
                        "DOMAIN_MIN" -> for (i in 0 until 3) min[i] = parts[i + 1].toFloat()
                        "DOMAIN_MAX" -> for (i in 0 until 3) max[i] = parts[i + 1].toFloat()
                    }
                    continue
                }
                val d = data ?: error("Data before LUT_3D_SIZE")
                val parts = line.split(Regex("\\s+"))
                if (parts.size < 3 || count >= d.size) continue
                for (i in 0 until 3) {
                    // Outputs are normalised by the input domain too, which is the
                    // convention every common tool follows for [0,1] domains.
                    d[count + i] = (parts[i].toFloat() - min[i]) / (max[i] - min[i])
                }
                count += 3
            }
        }
        val d = data ?: error("Missing LUT_3D_SIZE")
        require(count == d.size) { "LUT has ${count / 3} entries, expected ${d.size / 3}" }
        return Cube(size, d)
    }

    private fun load(cube: Cube): Lut {
        val n = cube.size
        val tiles = ceil(sqrt(n.toDouble())).toInt()
        val rows = ceil(n.toDouble() / tiles).toInt()
        val w = tiles * n
        val h = rows * n
        val pixels = ByteBuffer.allocateDirect(w * h * 4).order(ByteOrder.nativeOrder())
        for (b in 0 until n) {
            val tx = (b % tiles) * n
            val ty = (b / tiles) * n
            for (g in 0 until n) {
                for (r in 0 until n) {
                    val src = ((b * n + g) * n + r) * 3
                    val dst = ((ty + g) * w + tx + r) * 4
                    for (i in 0 until 3) pixels.put(dst + i, (cube.data[src + i].coerceIn(0f, 1f) * 255f).roundToInt().toByte())
                    pixels.put(dst + 3, 0xFF.toByte())
                }
            }
        }
        pixels.position(0)
        val tex = createTexture()
        GLES20.glTexImage2D(GLES20.GL_TEXTURE_2D, 0, GLES20.GL_RGBA, w, h, 0, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, pixels)
        return Lut(tex, n, tiles, w, h)
    }

    /** The curves texture for [values] (4 channels × 5 points), re-uploaded when they change. */
    fun curves(values: FloatArray): Int {
        if (curvesTex == 0) {
            curvesTex = createTexture()
            GLES20.glTexImage2D(GLES20.GL_TEXTURE_2D, 0, GLES20.GL_RGBA, 256, 1, 0, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, null)
        }
        var changed = false
        for (i in values.indices) if (abs(values[i] - uploadedCurves[i]) > 1e-5f) changed = true
        if (!changed) return curvesTex
        System.arraycopy(values, 0, uploadedCurves, 0, values.size)

        val master = MonotoneCurve(values, 0)
        val channels = Array(3) { MonotoneCurve(values, (it + 1) * 5) }
        for (x in 0 until 256) {
            val m = master.at(x / 255f)
            for (c in 0 until 3) curveBytes.put(x * 4 + c, (channels[c].at(m) * 255f).roundToInt().coerceIn(0, 255).toByte())
            curveBytes.put(x * 4 + 3, 0xFF.toByte())
        }
        curveBytes.position(0)
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0 + SCRATCH_UNIT)
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, curvesTex)
        GLES20.glTexSubImage2D(GLES20.GL_TEXTURE_2D, 0, 0, 0, 256, 1, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, curveBytes)
        return curvesTex
    }

    fun release() {
        val ids = luts.values.filterNotNull().map { it.texId } + listOf(curvesTex).filter { it != 0 }
        if (ids.isNotEmpty()) GLES20.glDeleteTextures(ids.size, ids.toIntArray(), 0)
        luts.clear()
        curvesTex = 0
    }

    /** Creates and binds a texture on [SCRATCH_UNIT], leaving drawing units alone. */
    private fun createTexture(): Int {
        val ids = IntArray(1)
        GLES20.glGenTextures(1, ids, 0)
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0 + SCRATCH_UNIT)
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, ids[0])
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
        return ids[0]
    }

    companion object {
        private const val TAG = "JveLookTables"

        /** Texture unit used only for uploads. */
        const val SCRATCH_UNIT = 7
    }
}

/**
 * Fritsch–Carlson monotone cubic through 5 evenly spaced points
 * (x = 0, ¼, ½, ¾, 1) starting at [values]`[offset]`. Shared definition of
 * `color.curves` for every engine.
 */
internal class MonotoneCurve(values: FloatArray, offset: Int) {
    private val y = FloatArray(5) { values[offset + it] }
    private val m = FloatArray(5)

    init {
        val h = 0.25f
        val d = FloatArray(4) { (y[it + 1] - y[it]) / h }
        m[0] = d[0]
        m[4] = d[3]
        for (i in 1 until 4) m[i] = if (d[i - 1] * d[i] <= 0f) 0f else (d[i - 1] + d[i]) / 2f
        for (i in 0 until 4) {
            if (d[i] == 0f) {
                m[i] = 0f
                m[i + 1] = 0f
                continue
            }
            val a = m[i] / d[i]
            val b = m[i + 1] / d[i]
            val s = a * a + b * b
            if (s > 9f) {
                val t = 3f / sqrt(s)
                m[i] = t * a * d[i]
                m[i + 1] = t * b * d[i]
            }
        }
    }

    fun at(x: Float): Float {
        val cx = x.coerceIn(0f, 1f)
        val i = min(3, (cx / 0.25f).toInt())
        val h = 0.25f
        val t = (cx - i * h) / h
        val t2 = t * t
        val t3 = t2 * t
        val v = (2 * t3 - 3 * t2 + 1) * y[i] + (t3 - 2 * t2 + t) * h * m[i] + (-2 * t3 + 3 * t2) * y[i + 1] + (t3 - t2) * h * m[i + 1]
        return v.coerceIn(0f, 1f)
    }
}
