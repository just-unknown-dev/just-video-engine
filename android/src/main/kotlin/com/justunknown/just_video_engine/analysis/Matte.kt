package com.justunknown.just_video_engine.analysis

import java.io.Closeable
import java.io.DataOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.util.zip.Deflater
import java.util.zip.Inflater

/**
 * A matte file: per-frame 8-bit masks (subject confidence) keyed by source
 * time, each deflated, with an index at the end for random access.
 *
 * Layout: "JVMT" · version · frames (pts, width, height, length, bytes)… ·
 * index (pts, offset)… · count · index offset · "TMVJ".
 */
internal class MatteWriter(file: File) : Closeable {
    private val out = DataOutputStream(FileOutputStream(file).buffered())
    private var position = 0L
    private val index = mutableListOf<Pair<Long, Long>>()
    private val deflater = Deflater(Deflater.BEST_SPEED)
    private var scratch = ByteArray(0)

    init {
        out.writeBytes("JVMT")
        out.writeInt(1)
        position = 8
    }

    fun add(timeUs: Long, width: Int, height: Int, mask: ByteArray) {
        deflater.reset()
        deflater.setInput(mask)
        deflater.finish()
        if (scratch.size < mask.size + 64) scratch = ByteArray(mask.size + 64)
        val length = deflater.deflate(scratch)
        check(deflater.finished()) { "Mask did not compress" }
        index += timeUs to position
        out.writeLong(timeUs)
        out.writeInt(width)
        out.writeInt(height)
        out.writeInt(length)
        out.write(scratch, 0, length)
        position += 20 + length
    }

    override fun close() {
        val indexOffset = position
        for ((t, o) in index) {
            out.writeLong(t)
            out.writeLong(o)
        }
        out.writeInt(index.size)
        out.writeLong(indexOffset)
        out.writeBytes("TMVJ")
        out.close()
        deflater.end()
    }
}

/** Random access to a matte file's frames. */
internal class MatteReader(file: File) : Closeable {
    private val raf = RandomAccessFile(file, "r")
    private val times: LongArray
    private val offsets: LongArray
    private val inflater = Inflater()

    init {
        val length = raf.length()
        raf.seek(length - 16)
        val count = raf.readInt()
        val indexOffset = raf.readLong()
        val magic = ByteArray(4).also { raf.readFully(it) }
        require(String(magic) == "TMVJ") { "Not a matte file" }
        times = LongArray(count)
        offsets = LongArray(count)
        raf.seek(indexOffset)
        for (i in 0 until count) {
            times[i] = raf.readLong()
            offsets[i] = raf.readLong()
        }
    }

    val frameCount get() = times.size

    /** Index of the last frame at or before [timeUs] (the first one before that). */
    fun frameAt(timeUs: Long): Int {
        if (times.isEmpty()) return -1
        var lo = 0
        var hi = times.size - 1
        if (timeUs <= times[0]) return 0
        while (lo < hi) {
            val mid = (lo + hi + 1) ushr 1
            if (times[mid] <= timeUs) lo = mid else hi = mid - 1
        }
        return lo
    }

    class Frame(val width: Int, val height: Int, val mask: ByteArray)

    fun read(i: Int): Frame {
        raf.seek(offsets[i])
        raf.readLong()
        val width = raf.readInt()
        val height = raf.readInt()
        val length = raf.readInt()
        val packed = ByteArray(length).also { raf.readFully(it) }
        val mask = ByteArray(width * height)
        inflater.reset()
        inflater.setInput(packed)
        inflater.inflate(mask)
        return Frame(width, height, mask)
    }

    override fun close() {
        raf.close()
        inflater.end()
    }
}
