package com.justunknown.just_video_engine.analysis

import android.content.Context
import android.graphics.Bitmap
import android.media.Image
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.net.Uri
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * A small decoded frame in display orientation: 8-bit luma, and (when asked
 * for) packed ARGB.
 */
internal class SampledFrame(
    val timeUs: Long,
    val width: Int,
    val height: Int,
    val luma: ByteArray,
    val argb: IntArray?,
) {
    fun lumaAt(x: Int, y: Int): Int = luma[y * width + x].toInt() and 0xFF

    fun toBitmap(): Bitmap = Bitmap.createBitmap(argb ?: error("Frame has no colour"), width, height, Bitmap.Config.ARGB_8888)
}

/**
 * Decodes a video sequentially (much faster than seeking per frame) and hands
 * out downscaled frames at roughly [fps] between [startUs] and [endUs]
 * (source time).
 */
internal object FrameReader {
    fun read(
        context: Context,
        uri: String,
        startUs: Long,
        endUs: Long,
        fps: Double,
        maxSide: Int,
        withColor: Boolean,
        job: AnalysisJob?,
        onFrame: (SampledFrame) -> Unit,
    ) {
        val extractor = MediaExtractor()
        extractor.setDataSource(context, Uri.parse(uri), null)
        val track = (0 until extractor.trackCount).firstOrNull {
            extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("video/") == true
        } ?: run {
            extractor.release()
            error("No video track")
        }
        extractor.selectTrack(track)
        val format = extractor.getTrackFormat(track)
        val rotation = if (format.containsKey(MediaFormat.KEY_ROTATION)) format.getInteger(MediaFormat.KEY_ROTATION) else 0
        format.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
        val codec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
        try {
            codec.configure(format, null, null, 0)
            codec.start()
            extractor.seekTo(startUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
            val step = (1_000_000.0 / fps.coerceIn(0.1, 120.0)).toLong()
            var next = startUs
            val span = max(1L, endUs - startUs).toDouble()
            val info = MediaCodec.BufferInfo()
            var inputDone = false
            var idle = 0
            while (idle < 400) {
                job?.checkCancelled()
                if (!inputDone) {
                    val inIndex = codec.dequeueInputBuffer(5_000)
                    if (inIndex >= 0) {
                        val size = extractor.readSampleData(codec.getInputBuffer(inIndex)!!, 0)
                        if (size < 0 || extractor.sampleTime > endUs + 500_000) {
                            codec.queueInputBuffer(inIndex, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            codec.queueInputBuffer(inIndex, 0, size, extractor.sampleTime, 0)
                            extractor.advance()
                        }
                    }
                }
                val outIndex = codec.dequeueOutputBuffer(info, 5_000)
                if (outIndex < 0) {
                    if (outIndex == MediaCodec.INFO_TRY_AGAIN_LATER) idle++
                    continue
                }
                idle = 0
                val pts = info.presentationTimeUs
                val eos = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
                if (!eos && pts >= next && pts <= endUs) {
                    codec.getOutputImage(outIndex)?.use { image ->
                        onFrame(convert(image, pts, rotation, maxSide, withColor))
                    }
                    while (next <= pts) next += step
                    job?.progress((pts - startUs) / span)
                }
                codec.releaseOutputBuffer(outIndex, false)
                if (eos || pts > endUs) break
            }
        } finally {
            runCatching { codec.stop() }
            runCatching { codec.release() }
            extractor.release()
        }
    }

    /** YUV 4:2:0 image → downscaled frame in display orientation (nearest sampling). */
    private fun convert(image: Image, timeUs: Long, rotation: Int, maxSide: Int, withColor: Boolean): SampledFrame {
        val cw = image.width
        val ch = image.height
        val rotated = rotation % 180 != 0
        val dw = if (rotated) ch else cw
        val dh = if (rotated) cw else ch
        val scale = min(1.0, maxSide.toDouble() / max(dw, dh))
        val ow = max(2, (dw * scale).roundToInt())
        val oh = max(2, (dh * scale).roundToInt())
        val planes = image.planes
        val y = planes[0]
        val u = planes[1]
        val v = planes[2]
        val yBuf = y.buffer
        val uBuf = u.buffer
        val vBuf = v.buffer
        val luma = ByteArray(ow * oh)
        val argb = if (withColor) IntArray(ow * oh) else null
        for (oy in 0 until oh) {
            val dy = min(dh - 1, (oy / scale).toInt())
            for (ox in 0 until ow) {
                val dx = min(dw - 1, (ox / scale).toInt())
                // Display pixel → coded pixel for a clockwise display rotation.
                val cx: Int
                val cy: Int
                when (rotation) {
                    90 -> { cx = dy; cy = ch - 1 - dx }
                    180 -> { cx = cw - 1 - dx; cy = ch - 1 - dy }
                    270 -> { cx = cw - 1 - dy; cy = dx }
                    else -> { cx = dx; cy = dy }
                }
                val yy = yBuf.get(cy * y.rowStride + cx * y.pixelStride).toInt() and 0xFF
                val o = oy * ow + ox
                luma[o] = yy.toByte()
                if (argb != null) {
                    val cu = (uBuf.get((cy / 2) * u.rowStride + (cx / 2) * u.pixelStride).toInt() and 0xFF) - 128
                    val cv = (vBuf.get((cy / 2) * v.rowStride + (cx / 2) * v.pixelStride).toInt() and 0xFF) - 128
                    val r = (yy + 1.402 * cv).roundToInt().coerceIn(0, 255)
                    val g = (yy - 0.344 * cu - 0.714 * cv).roundToInt().coerceIn(0, 255)
                    val b = (yy + 1.772 * cu).roundToInt().coerceIn(0, 255)
                    argb[o] = (0xFF shl 24) or (r shl 16) or (g shl 8) or b
                }
            }
        }
        return SampledFrame(timeUs, ow, oh, luma, argb)
    }
}
