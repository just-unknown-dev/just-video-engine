package com.justunknown.just_video_engine.gl

import android.content.Context
import android.graphics.SurfaceTexture
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.net.Uri
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.view.Surface
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Decodes one video file into an OES texture, frame-accurately, on demand.
 *
 * [frameAt] shows the latest frame whose timestamp is at or before the
 * requested source time, decoding forward from the current position or
 * seeking to the previous sync frame when time jumps. Must be created, used
 * and released on the GL thread whose context owns [textureId].
 */
internal class VideoFrameSource(context: Context, val uri: String) {
    val textureId: Int
    val width: Int
    val height: Int
    val rotation: Int

    enum class Transfer { SDR, HLG, PQ }

    /** Transfer of the decoded signal; HDR frames reach the texture as HLG/PQ signal. */
    val transfer: Transfer

    /** SurfaceTexture transform for the current frame (column-major). */
    val texMatrix = FloatArray(16)

    private val extractor = MediaExtractor()
    private val codec: MediaCodec
    private val surfaceTexture: SurfaceTexture
    private val surface: Surface
    private val info = MediaCodec.BufferInfo()
    private var frameReady = CountDownLatch(1)
    private var inputDone = false
    private var outputDone = false
    private var held: Pair<Int, Long>? = null
    private var shownPtsUs = -1L

    /** Any input queued since start; any output (or format change) seen since start. */
    private var queuedAny = false
    private var outputSeen = false

    init {
        extractor.setDataSource(context, Uri.parse(uri), null)
        val track = (0 until extractor.trackCount).first {
            extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("video/") == true
        }
        extractor.selectTrack(track)
        val format = extractor.getTrackFormat(track)
        width = format.getInteger(MediaFormat.KEY_WIDTH)
        height = format.getInteger(MediaFormat.KEY_HEIGHT)
        rotation = if (format.containsKey(MediaFormat.KEY_ROTATION)) format.getInteger(MediaFormat.KEY_ROTATION) else 0
        transfer = when (if (format.containsKey(MediaFormat.KEY_COLOR_TRANSFER)) format.getInteger(MediaFormat.KEY_COLOR_TRANSFER) else 0) {
            MediaFormat.COLOR_TRANSFER_HLG -> Transfer.HLG
            MediaFormat.COLOR_TRANSFER_ST2084 -> Transfer.PQ
            else -> Transfer.SDR
        }

        val ids = IntArray(1)
        GLES20.glGenTextures(1, ids, 0)
        textureId = ids[0]
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, textureId)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)

        surfaceTexture = SurfaceTexture(textureId)
        surfaceTexture.setOnFrameAvailableListener({ frameReady.countDown() }, callbackHandler)
        surface = Surface(surfaceTexture)
        codec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
        // The compositor applies [rotation] itself; a codec given the key would
        // rotate its surface output too (on some devices), turning it twice.
        if (format.containsKey(MediaFormat.KEY_ROTATION)) format.setInteger(MediaFormat.KEY_ROTATION, 0)
        codec.configure(format, surface, null, 0)
        codec.start()
    }

    /** Shows the frame for [sourceUs]. Returns false if nothing could be shown. */
    fun frameAt(sourceUs: Long): Boolean {
        val target = sourceUs.coerceAtLeast(0)
        val jumpedBack = shownPtsUs >= 0 && target < shownPtsUs - 1_000
        val jumpedFar = shownPtsUs >= 0 && target > shownPtsUs + SEEK_AHEAD_US
        if (shownPtsUs < 0 || jumpedBack || jumpedFar) seek(target)
        var guard = 0
        while (guard++ < MAX_STEPS) {
            val current = held ?: nextOutput() ?: return shownPtsUs >= 0
            held = current
            if (current.second > target) {
                // Before the first frame (or between frames): show what we have.
                if (shownPtsUs < 0) {
                    render(current)
                    held = null
                }
                return true
            }
            // `current` is due; look one frame ahead to see if a later one is too.
            val next = nextOutput()
            if (next != null && next.second <= target) {
                codec.releaseOutputBuffer(current.first, false)
                held = next
                continue
            }
            render(current)
            held = next
            return true
        }
        return shownPtsUs >= 0
    }

    private fun seek(target: Long) {
        held?.let { codec.releaseOutputBuffer(it.first, false) }
        held = null
        extractor.seekTo(target, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
        // Flushing before the decoder's first output drops its codec config
        // (SPS/PPS) and stalls it, so until then just let in-flight frames
        // drain; frameAt skips frames that are too early anyway.
        if (outputSeen || inputDone) {
            codec.flush()
        }
        inputDone = false
        outputDone = false
        shownPtsUs = -1
    }

    private fun render(frame: Pair<Int, Long>) {
        frameReady = CountDownLatch(1)
        codec.releaseOutputBuffer(frame.first, true)
        if (!frameReady.await(500, TimeUnit.MILLISECONDS)) Log.w(TAG, "Frame ${frame.second} not delivered in time")
        surfaceTexture.updateTexImage()
        surfaceTexture.getTransformMatrix(texMatrix)
        shownPtsUs = frame.second
    }

    /** Next decoded frame (index, pts), feeding input as needed; null at end of stream. */
    private fun nextOutput(): Pair<Int, Long>? {
        if (outputDone) return null
        var idle = 0
        while (idle < 400) {
            if (!inputDone) {
                val inIndex = codec.dequeueInputBuffer(0)
                if (inIndex >= 0) {
                    val buffer = codec.getInputBuffer(inIndex)!!
                    val size = extractor.readSampleData(buffer, 0)
                    if (size < 0) {
                        codec.queueInputBuffer(inIndex, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                        inputDone = true
                        queuedAny = true
                    } else {
                        codec.queueInputBuffer(inIndex, 0, size, extractor.sampleTime, 0)
                        extractor.advance()
                        queuedAny = true
                    }
                }
            }
            val outIndex = codec.dequeueOutputBuffer(info, 5_000)
            when {
                outIndex >= 0 -> {
                    outputSeen = true
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                        codec.releaseOutputBuffer(outIndex, false)
                        outputDone = true
                        return null
                    }
                    return outIndex to info.presentationTimeUs
                }
                outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> outputSeen = true
                outIndex == MediaCodec.INFO_TRY_AGAIN_LATER -> idle++
            }
        }
        return null
    }

    fun release() {
        runCatching { codec.stop() }
        runCatching { codec.release() }
        runCatching { extractor.release() }
        runCatching { surface.release() }
        runCatching { surfaceTexture.release() }
        GLES20.glDeleteTextures(1, intArrayOf(textureId), 0)
    }

    companion object {
        private const val TAG = "JveFrameSource"
        private const val SEEK_AHEAD_US = 2_000_000L
        private const val MAX_STEPS = 600

        private val callbackHandler: Handler by lazy {
            Handler(HandlerThread("jve-frame-callbacks").apply { start() }.looper)
        }
    }
}
