@file:androidx.annotation.OptIn(
    markerClass = [androidx.media3.common.util.UnstableApi::class, androidx.media3.common.util.ExperimentalApi::class],
)

package com.justunknown.just_video_engine

import android.content.Context
import android.graphics.Bitmap
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.transformer.Composition
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.Transformer
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Makes a reversed copy of `[startUs, endUs)` of a video.
 *
 * Media3 cannot play backwards, so frames are pulled one by one from the end,
 * the audio is decoded and its samples reversed, and the result is encoded
 * into a new MP4 that the editor then uses as the clip's source.
 */
internal class ReverseJob(
    val id: Int,
    private val context: Context,
    private val uri: String,
    private val startUs: Long,
    private val endUs: Long,
    private val frameRate: Int,
    private val maxShortSide: Int,
    private val emit: (Map<String, Any?>) -> Unit,
    private val onFinished: (ReverseJob) -> Unit,
) {
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var cancelled = false
    private var transformer: Transformer? = null
    private val workDir = File(context.cacheDir, "jve_reverse/$id")

    fun start() {
        Thread({ runCatching { extract() }.onFailure { fail(it) } }, "jve-reverse-$id").start()
    }

    fun cancel() {
        cancelled = true
        main.post { transformer?.cancel() }
        finish("cancelled")
    }

    private fun extract() {
        workDir.deleteRecursively()
        workDir.mkdirs()
        val r = MediaMetadataRetriever()
        r.setDataSource(context, Uri.parse(uri))
        val w = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0
        val h = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0
        val rotation = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
        val hasAudio = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_AUDIO) == "yes"
        val (dw, dh) = if (rotation % 180 == 0) w to h else h to w
        val scale = min(1.0, maxShortSide.toDouble() / max(1, min(dw, dh)))
        val ow = max(2, (dw * scale / 2).roundToInt() * 2)
        val oh = max(2, (dh * scale / 2).roundToInt() * 2)

        val step = 1_000_000L / frameRate
        val frames = mutableListOf<File>()
        var t = endUs - step / 2
        val total = max(1L, (endUs - startUs) / step)
        while (t >= startUs && !cancelled) {
            val bitmap = if (Build.VERSION.SDK_INT >= 27) {
                r.getScaledFrameAtTime(t, MediaMetadataRetriever.OPTION_CLOSEST, ow, oh)
            } else {
                r.getFrameAtTime(t, MediaMetadataRetriever.OPTION_CLOSEST)
            }
            if (bitmap != null) {
                val f = File(workDir, "f_%05d.jpg".format(frames.size))
                FileOutputStream(f).use { bitmap.compress(Bitmap.CompressFormat.JPEG, 92, it) }
                bitmap.recycle()
                frames += f
            } else if (frames.isNotEmpty()) {
                frames += frames.last()
            }
            if (frames.size % 5 == 0) progress(0.6 * frames.size / total)
            t -= step
        }
        r.release()
        if (cancelled) return
        if (frames.isEmpty()) error("No frames could be read")

        val wav = if (hasAudio) runCatching { reverseAudio() }.onFailure { Log.w(TAG, "Audio reverse failed", it) }.getOrNull() else null
        progress(0.7)
        main.post { encode(frames, step, wav) }
    }

    /** Decodes the audio range to PCM 16-bit, reverses it frame-wise, writes WAV. */
    private fun reverseAudio(): File? {
        val extractor = MediaExtractor()
        extractor.setDataSource(context, Uri.parse(uri), null)
        val track = (0 until extractor.trackCount).firstOrNull {
            extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
        } ?: return null
        extractor.selectTrack(track)
        val format = extractor.getTrackFormat(track)
        val codec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
        codec.configure(format, null, null, 0)
        codec.start()
        extractor.seekTo(startUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)

        var sampleRate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
        var channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
        val pcm = java.io.ByteArrayOutputStream()
        val info = MediaCodec.BufferInfo()
        var inputDone = false
        var outputDone = false
        while (!outputDone && !cancelled) {
            if (!inputDone) {
                val inIndex = codec.dequeueInputBuffer(10_000)
                if (inIndex >= 0) {
                    val buffer = codec.getInputBuffer(inIndex)!!
                    val size = extractor.readSampleData(buffer, 0)
                    if (size < 0 || extractor.sampleTime > endUs) {
                        codec.queueInputBuffer(inIndex, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                        inputDone = true
                    } else {
                        codec.queueInputBuffer(inIndex, 0, size, extractor.sampleTime, 0)
                        extractor.advance()
                    }
                }
            }
            val outIndex = codec.dequeueOutputBuffer(info, 10_000)
            when {
                outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    val out = codec.outputFormat
                    sampleRate = out.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                    channels = out.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                }
                outIndex >= 0 -> {
                    if (info.size > 0 && info.presentationTimeUs in startUs until endUs) {
                        val buffer = codec.getOutputBuffer(outIndex)!!
                        val bytes = ByteArray(info.size)
                        buffer.position(info.offset)
                        buffer.get(bytes)
                        pcm.write(bytes)
                    }
                    codec.releaseOutputBuffer(outIndex, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) outputDone = true
                }
            }
        }
        codec.stop()
        codec.release()
        extractor.release()
        if (cancelled) return null

        val data = pcm.toByteArray()
        val frameBytes = 2 * channels
        val frames = data.size / frameBytes
        val reversed = ByteArray(frames * frameBytes)
        for (i in 0 until frames) {
            System.arraycopy(data, (frames - 1 - i) * frameBytes, reversed, i * frameBytes, frameBytes)
        }
        val wav = File(workDir, "audio.wav")
        writeWav(wav, reversed, sampleRate, channels)
        return wav
    }

    private fun writeWav(file: File, pcm: ByteArray, sampleRate: Int, channels: Int) {
        RandomAccessFile(file, "rw").use { out ->
            out.setLength(0)
            val header = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
            header.put("RIFF".toByteArray()).putInt(36 + pcm.size).put("WAVE".toByteArray())
            header.put("fmt ".toByteArray()).putInt(16).putShort(1).putShort(channels.toShort())
            header.putInt(sampleRate).putInt(sampleRate * channels * 2).putShort((channels * 2).toShort()).putShort(16)
            header.put("data".toByteArray()).putInt(pcm.size)
            out.write(header.array())
            out.write(pcm)
        }
    }

    private fun encode(frames: List<File>, stepUs: Long, wav: File?) {
        if (cancelled) return
        val video = EditedMediaItemSequence.Builder(setOf(C.TRACK_TYPE_VIDEO))
        for (f in frames) {
            val item = MediaItem.Builder()
                .setUri(Uri.fromFile(f))
                .setImageDurationMs(max(1L, stepUs / 1000))
                .build()
            video.addItem(EditedMediaItem.Builder(item).setDurationUs(stepUs).setFrameRate(frameRate).build())
        }
        val sequences = mutableListOf(video.build())
        if (wav != null) {
            val audio = EditedMediaItem.Builder(MediaItem.fromUri(Uri.fromFile(wav))).setRemoveVideo(true).build()
            sequences += EditedMediaItemSequence.Builder(setOf(C.TRACK_TYPE_AUDIO)).addItem(audio).build()
        }
        val outDir = File(context.filesDir, "jve_media").apply { mkdirs() }
        val output = File(outDir, "reversed_${uri.hashCode().toUInt().toString(16)}_${startUs}_$endUs.mp4")
        val t = Transformer.Builder(context)
            .setVideoMimeType(MimeTypes.VIDEO_H264)
            .setAudioMimeType(MimeTypes.AUDIO_AAC)
            .addListener(object : Transformer.Listener {
                override fun onCompleted(composition: Composition, exportResult: ExportResult) {
                    workDir.deleteRecursively()
                    finish("completed", output.absolutePath)
                }

                override fun onError(composition: Composition, exportResult: ExportResult, exportException: ExportException) {
                    fail(exportException)
                }
            })
            .build()
        transformer = t
        t.start(Composition.Builder(sequences).build(), output.absolutePath)
        val holder = ProgressHolder()
        val poll = object : Runnable {
            override fun run() {
                val tr = transformer ?: return
                if (tr.getProgress(holder) == Transformer.PROGRESS_STATE_AVAILABLE) {
                    progress(0.7 + 0.3 * holder.progress / 100.0)
                }
                main.postDelayed(this, 250)
            }
        }
        main.postDelayed(poll, 250)
    }

    private fun progress(p: Double) = emit(mapOf("type" to "reverse", "jobId" to id, "state" to "running", "progress" to p))

    private fun fail(t: Throwable) {
        Log.e(TAG, "Reverse failed", t)
        finish("failed", error = t.message ?: t.toString())
    }

    @Volatile private var finished = false

    private fun finish(state: String, path: String? = null, error: String? = null) {
        if (finished) return
        finished = true
        main.post {
            transformer = null
            emit(mapOf("type" to "reverse", "jobId" to id, "state" to state, "progress" to 1.0, "path" to path, "error" to error))
            onFinished(this)
        }
    }

    companion object {
        private const val TAG = "JveReverse"
    }
}
