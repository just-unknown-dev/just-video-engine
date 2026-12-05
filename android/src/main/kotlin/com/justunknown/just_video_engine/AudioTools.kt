package com.justunknown.just_video_engine

import android.content.Context
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaRecorder
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import java.io.File
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.max

/** Waveform peaks for timelines and beat detection. Call off the main thread. */
internal class WaveformExtractor(private val context: Context) {

    /**
     * Peak level (0..255) of every 1/[peaksPerSecond] s of the first audio
     * track, cached on disk.
     */
    fun peaks(uriString: String, peaksPerSecond: Int): ByteArray? {
        val dir = File(context.cacheDir, "jve_waveforms").apply { mkdirs() }
        val cache = File(dir, "%08x_%d.peaks".format(uriString.hashCode(), peaksPerSecond))
        if (cache.exists()) return cache.readBytes()

        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(context, Uri.parse(uriString), null)
            val track = (0 until extractor.trackCount).firstOrNull {
                extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
            } ?: return null
            extractor.selectTrack(track)
            val format = extractor.getTrackFormat(track)
            val codec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
            codec.configure(format, null, null, 0)
            codec.start()
            var sampleRate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            var channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            var floatPcm = false
            val out = java.io.ByteArrayOutputStream()
            var bucketPeak = 0
            var bucketFill = 0
            val info = MediaCodec.BufferInfo()
            var inputDone = false
            var done = false
            while (!done) {
                if (!inputDone) {
                    val i = codec.dequeueInputBuffer(10_000)
                    if (i >= 0) {
                        val size = extractor.readSampleData(codec.getInputBuffer(i)!!, 0)
                        if (size < 0) {
                            codec.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            codec.queueInputBuffer(i, 0, size, extractor.sampleTime, 0)
                            extractor.advance()
                        }
                    }
                }
                val o = codec.dequeueOutputBuffer(info, 10_000)
                if (o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    val f = codec.outputFormat
                    sampleRate = f.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                    channels = f.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                    floatPcm = Build.VERSION.SDK_INT >= 24 && f.containsKey(MediaFormat.KEY_PCM_ENCODING) &&
                        f.getInteger(MediaFormat.KEY_PCM_ENCODING) == android.media.AudioFormat.ENCODING_PCM_FLOAT
                } else if (o >= 0) {
                    val buf = codec.getOutputBuffer(o)!!.order(ByteOrder.nativeOrder())
                    buf.position(info.offset)
                    buf.limit(info.offset + info.size)
                    val framesPerPeak = max(1, sampleRate / peaksPerSecond)
                    while (buf.remaining() >= (if (floatPcm) 4 else 2) * channels) {
                        var frameMax = 0
                        for (c in 0 until channels) {
                            val v = if (floatPcm) (abs(buf.getFloat()) * 32767).toInt() else abs(buf.getShort().toInt())
                            if (v > frameMax) frameMax = v
                        }
                        if (frameMax > bucketPeak) bucketPeak = frameMax
                        if (++bucketFill >= framesPerPeak) {
                            out.write((bucketPeak.coerceAtMost(32767) * 255 / 32767))
                            bucketPeak = 0
                            bucketFill = 0
                        }
                    }
                    codec.releaseOutputBuffer(o, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) done = true
                }
            }
            if (bucketFill > 0) out.write(bucketPeak.coerceAtMost(32767) * 255 / 32767)
            codec.stop()
            codec.release()
            val bytes = out.toByteArray()
            runCatching { cache.writeBytes(bytes) }
            return bytes
        } finally {
            extractor.release()
        }
    }
}

/** Records voice-overs to AAC/M4A in app storage. Main thread only. */
internal class VoiceRecorder(private val context: Context) {
    private var recorder: MediaRecorder? = null
    private var file: File? = null
    private var startedAt = 0L

    val isRecording get() = recorder != null

    fun start(): String {
        stopInternal()
        val dir = File(context.filesDir, "jve_media").apply { mkdirs() }
        val target = File(dir, "voice_${System.currentTimeMillis()}.m4a")
        val r = if (Build.VERSION.SDK_INT >= 31) MediaRecorder(context) else @Suppress("DEPRECATION") MediaRecorder()
        r.setAudioSource(MediaRecorder.AudioSource.MIC)
        r.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
        r.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
        r.setAudioEncodingBitRate(128_000)
        r.setAudioSamplingRate(44_100)
        r.setOutputFile(target.absolutePath)
        r.prepare()
        r.start()
        recorder = r
        file = target
        startedAt = SystemClock.elapsedRealtime()
        return target.absolutePath
    }

    /** Current input level 0..1, for the record meter. */
    fun level(): Double = (recorder?.maxAmplitude ?: 0) / 32767.0

    /** Stops and returns the recording's file URI and duration. */
    fun stop(): Map<String, Any?>? {
        val f = file ?: return null
        val durationMs = SystemClock.elapsedRealtime() - startedAt
        stopInternal()
        return mapOf("uri" to Uri.fromFile(f).toString(), "durationUs" to durationMs * 1000)
    }

    fun cancel() {
        val f = file
        stopInternal()
        f?.delete()
    }

    private fun stopInternal() {
        recorder?.let { runCatching { it.stop() }; it.release() }
        recorder = null
        file = null
    }
}
