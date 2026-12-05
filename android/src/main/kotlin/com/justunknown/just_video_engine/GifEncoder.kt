package com.justunknown.just_video_engine

import java.io.BufferedOutputStream
import java.io.Closeable
import java.io.File
import java.io.FileOutputStream
import kotlin.math.max

/**
 * Writes a looping animated GIF: one global 256-colour palette, frames mapped
 * to it with light ordered dithering, LZW-compressed.
 */
internal class GifEncoder(file: File, private val width: Int, private val height: Int, palette: IntArray, delayMs: Int) : Closeable {
    private val out = BufferedOutputStream(FileOutputStream(file), 1 shl 16)
    private val colors = IntArray(256) { if (it < palette.size) palette[it] and 0xFFFFFF else 0 }
    private val delayCs = max(2, (delayMs + 5) / 10)

    /** RGB555 → palette index, filled lazily. */
    private val lookup = IntArray(1 shl 15) { -1 }
    private val indices = ByteArray(width * height)

    init {
        out.write("GIF89a".toByteArray())
        short(width)
        short(height)
        out.write(0xF7) // global table, 8-bit colour resolution, 256 entries
        out.write(0)
        out.write(0)
        for (c in colors) {
            out.write(c shr 16 and 0xFF)
            out.write(c shr 8 and 0xFF)
            out.write(c and 0xFF)
        }
        // Loop forever.
        out.write(byteArrayOf(0x21, 0xFF.toByte(), 0x0B))
        out.write("NETSCAPE2.0".toByteArray())
        out.write(byteArrayOf(0x03, 0x01, 0x00, 0x00, 0x00))
    }

    fun addFrame(argb: IntArray) {
        require(argb.size >= width * height)
        for (y in 0 until height) {
            for (x in 0 until width) {
                val p = argb[y * width + x]
                val d = BAYER[(y and 3) * 4 + (x and 3)] - 8 // -8..7
                val r = ((p shr 16 and 0xFF) + d).coerceIn(0, 255)
                val g = ((p shr 8 and 0xFF) + d).coerceIn(0, 255)
                val b = ((p and 0xFF) + d).coerceIn(0, 255)
                indices[y * width + x] = indexOf(r, g, b).toByte()
            }
        }
        // Graphic control: no disposal needed (frames are full), delay.
        out.write(byteArrayOf(0x21, 0xF9.toByte(), 0x04, 0x04))
        short(delayCs)
        out.write(0)
        out.write(0)
        // Image descriptor: full frame, global palette.
        out.write(0x2C)
        short(0)
        short(0)
        short(width)
        short(height)
        out.write(0)
        Lzw(out).encode(indices)
    }

    private fun indexOf(r: Int, g: Int, b: Int): Int {
        val key = (r shr 3 shl 10) or (g shr 3 shl 5) or (b shr 3)
        val cached = lookup[key]
        if (cached >= 0) return cached
        val cr = (r shr 3 shl 3) + 4
        val cg = (g shr 3 shl 3) + 4
        val cb = (b shr 3 shl 3) + 4
        var best = 0
        var bestD = Int.MAX_VALUE
        for (i in 0 until 256) {
            val c = colors[i]
            val dr = (c shr 16 and 0xFF) - cr
            val dg = (c shr 8 and 0xFF) - cg
            val db = (c and 0xFF) - cb
            val dist = 3 * dr * dr + 4 * dg * dg + 2 * db * db
            if (dist < bestD) {
                bestD = dist
                best = i
            }
        }
        lookup[key] = best
        return best
    }

    private fun short(v: Int) {
        out.write(v and 0xFF)
        out.write(v shr 8 and 0xFF)
    }

    override fun close() {
        out.write(0x3B)
        out.close()
    }

    /** GIF-flavoured LZW with 8-bit pixels, written as ≤255-byte sub-blocks. */
    private class Lzw(private val out: BufferedOutputStream) {
        private val block = ByteArray(255)
        private var blockSize = 0
        private var bitBuffer = 0
        private var bitCount = 0

        fun encode(pixels: ByteArray) {
            val minCodeSize = 8
            out.write(minCodeSize)
            val clear = 1 shl minCodeSize
            val end = clear + 1
            // Open-addressed table: (prefix << 8 | byte) → code.
            val keys = IntArray(TABLE) { -1 }
            val values = IntArray(TABLE)
            var next = end + 1
            var codeSize = minCodeSize + 1
            write(clear, codeSize)
            var prefix = pixels[0].toInt() and 0xFF
            for (i in 1 until pixels.size) {
                val k = pixels[i].toInt() and 0xFF
                val key = (prefix shl 8) or k
                var slot = (key * 0x9E3779B1.toInt() ushr 18) and (TABLE - 1)
                var found = -1
                while (keys[slot] != -1) {
                    if (keys[slot] == key) {
                        found = values[slot]
                        break
                    }
                    slot = (slot + 1) and (TABLE - 1)
                }
                if (found >= 0) {
                    prefix = found
                    continue
                }
                write(prefix, codeSize)
                if (next < 4096) {
                    keys[slot] = key
                    values[slot] = next
                    if (next == 1 shl codeSize && codeSize < 12) codeSize++
                    next++
                } else {
                    write(clear, codeSize)
                    keys.fill(-1)
                    next = end + 1
                    codeSize = minCodeSize + 1
                }
                prefix = k
            }
            write(prefix, codeSize)
            write(end, codeSize)
            if (bitCount > 0) byte(bitBuffer and 0xFF)
            flushBlock()
            out.write(0)
        }

        private fun write(code: Int, size: Int) {
            bitBuffer = bitBuffer or (code shl bitCount)
            bitCount += size
            while (bitCount >= 8) {
                byte(bitBuffer and 0xFF)
                bitBuffer = bitBuffer ushr 8
                bitCount -= 8
            }
        }

        private fun byte(b: Int) {
            block[blockSize++] = b.toByte()
            if (blockSize == 255) flushBlock()
        }

        private fun flushBlock() {
            if (blockSize == 0) return
            out.write(blockSize)
            out.write(block, 0, blockSize)
            blockSize = 0
        }

        companion object {
            private const val TABLE = 1 shl 14
        }
    }

    companion object {
        private val BAYER = intArrayOf(0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5)

        /** Median-cut palette of up to [count] colours from sample pixels. */
        fun palette(samples: IntArray, count: Int = 256): IntArray {
            if (samples.isEmpty()) return IntArray(count)
            class Box(val pixels: IntArray) {
                var channel = 0
                var range = 0

                init {
                    var rMin = 255
                    var rMax = 0
                    var gMin = 255
                    var gMax = 0
                    var bMin = 255
                    var bMax = 0
                    for (p in pixels) {
                        val r = p shr 16 and 0xFF
                        val g = p shr 8 and 0xFF
                        val b = p and 0xFF
                        if (r < rMin) rMin = r
                        if (r > rMax) rMax = r
                        if (g < gMin) gMin = g
                        if (g > gMax) gMax = g
                        if (b < bMin) bMin = b
                        if (b > bMax) bMax = b
                    }
                    val rr = rMax - rMin
                    val gr = gMax - gMin
                    val br = bMax - bMin
                    range = maxOf(rr, gr, br)
                    channel = when (range) {
                        gr -> 1
                        rr -> 0
                        else -> 2
                    }
                }

                fun average(): Int {
                    var r = 0L
                    var g = 0L
                    var b = 0L
                    for (p in pixels) {
                        r += p shr 16 and 0xFF
                        g += p shr 8 and 0xFF
                        b += p and 0xFF
                    }
                    val n = max(1, pixels.size)
                    return ((r / n).toInt() shl 16) or ((g / n).toInt() shl 8) or (b / n).toInt()
                }
            }

            val boxes = mutableListOf(Box(samples))
            while (boxes.size < count) {
                val box = boxes.filter { it.pixels.size > 1 && it.range > 0 }.maxByOrNull { it.range * it.pixels.size } ?: break
                val shift = when (box.channel) {
                    0 -> 16
                    1 -> 8
                    else -> 0
                }
                val sorted = box.pixels.sortedBy { it shr shift and 0xFF }.toIntArray()
                val mid = sorted.size / 2
                boxes.remove(box)
                boxes += Box(sorted.copyOfRange(0, mid))
                boxes += Box(sorted.copyOfRange(mid, sorted.size))
            }
            return IntArray(count) { if (it < boxes.size) boxes[it].average() else 0 }
        }
    }
}
