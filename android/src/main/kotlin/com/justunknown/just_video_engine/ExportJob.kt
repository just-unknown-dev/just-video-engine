@file:androidx.annotation.OptIn(
    markerClass = [androidx.media3.common.util.UnstableApi::class, androidx.media3.common.util.ExperimentalApi::class],
)

package com.justunknown.just_video_engine

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import androidx.media3.common.MimeTypes
import androidx.media3.transformer.Composition
import androidx.media3.transformer.DefaultEncoderFactory
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import com.justunknown.just_video_engine.analysis.FrameReader
import java.io.File
import kotlin.math.max

internal class ExportSettings(
    val width: Int,
    val height: Int,
    val frameRate: Double,
    val videoBitrate: Int,
    val codec: String,
    val fileName: String,
    val hdr: Boolean,
    /** `mp4` or `gif`. */
    val format: String,
) {
    val isGif get() = format == "gif"

    /** HDR needs HEVC (10-bit); otherwise the requested codec. */
    val videoMimeType get() = if (codec == "hevc" || hdr) MimeTypes.VIDEO_H265 else MimeTypes.VIDEO_H264

    companion object {
        fun fromMap(map: Map<*, *>) = ExportSettings(
            width = (map["width"] as Number).toInt(),
            height = (map["height"] as Number).toInt(),
            frameRate = (map["frameRate"] as Number?)?.toDouble() ?: 30.0,
            videoBitrate = (map["videoBitrate"] as Number?)?.toInt() ?: 8_000_000,
            codec = map["codec"] as String? ?: "h264",
            fileName = map["fileName"] as String? ?: "export",
            hdr = map["hdr"] as Boolean? ?: false,
            format = map["format"] as String? ?: "mp4",
        )
    }
}

/** Renders a [Plan] to an MP4 file with Media3 Transformer. */
internal class ExportJob(
    val id: Int,
    private val context: Context,
    private val plan: Plan,
    private val settings: ExportSettings,
    private val emit: (Map<String, Any?>) -> Unit,
    private val onFinished: (ExportJob) -> Unit,
) {
    private val handler = Handler(Looper.getMainLooper())
    private val progressHolder = ProgressHolder()
    private var transformer: Transformer? = null
    private var startedAt = 0L
    private var finished = false
    private lateinit var outputFile: File

    private val poll = object : Runnable {
        override fun run() {
            val t = transformer ?: return
            if (finished) return
            if (t.getProgress(progressHolder) == Transformer.PROGRESS_STATE_AVAILABLE) {
                val p = progressHolder.progress / 100.0
                send("running", progress = if (settings.isGif) p * VIDEO_SHARE else p)
                ExportService.progress(context, settings.fileName, if (settings.isGif) p * VIDEO_SHARE else p)
            }
            handler.postDelayed(this, POLL_MS)
        }
    }

    fun start() {
        val dir = File(context.cacheDir, "jve_exports").apply { mkdirs() }
        val safeName = settings.fileName.replace(Regex("[^A-Za-z0-9._ -]"), "_").ifBlank { "export" }
        outputFile = File(dir, "$safeName.mp4")
        if (outputFile.exists()) outputFile.delete()
        ExportService.started(context, settings.fileName)

        val composition = CompositionBuilder(context)
            .build(
                plan,
                settings.width,
                settings.height,
                settings.frameRate,
                forExport = true,
                keepHdr = settings.hdr && plan.hdrTransfer != null,
            )
            .composition
        val encoderFactory = DefaultEncoderFactory.Builder(context)
            .setRequestedVideoEncoderSettings(
                VideoEncoderSettings.Builder().setBitrate(settings.videoBitrate).build(),
            )
            .setEnableFallback(true)
            .build()
        val t = Transformer.Builder(context)
            .setVideoMimeType(settings.videoMimeType)
            .setAudioMimeType(MimeTypes.AUDIO_AAC)
            .setEncoderFactory(encoderFactory)
            .addListener(object : Transformer.Listener {
                override fun onCompleted(composition: Composition, exportResult: ExportResult) {
                    if (settings.isGif) {
                        encodeGif(exportResult)
                    } else {
                        finish("completed", result = exportResult)
                    }
                }

                override fun onError(
                    composition: Composition,
                    exportResult: ExportResult,
                    exportException: ExportException,
                ) {
                    Log.e(TAG, "Export failed", exportException)
                    finish("failed", error = exportException.message ?: exportException.errorCodeName)
                }
            })
            .build()
        transformer = t
        startedAt = SystemClock.elapsedRealtime()
        t.start(composition, outputFile.absolutePath)
        send("running", progress = 0.0)
        handler.postDelayed(poll, POLL_MS)
    }

    fun cancel() {
        if (finished) return
        cancelled = true
        transformer?.cancel()
        outputFile.delete()
        finish("cancelled")
    }

    @Volatile private var cancelled = false

    /** Turns the rendered MP4 into a looping GIF (palette pass, then frames). */
    private fun encodeGif(video: ExportResult) {
        val mp4 = outputFile
        val gif = File(mp4.parentFile, mp4.nameWithoutExtension + ".gif")
        Thread({
            try {
                val uri = android.net.Uri.fromFile(mp4).toString()
                val durationUs = max(1L, video.approximateDurationMs * 1000)
                val fps = settings.frameRate.coerceIn(1.0, 30.0)
                val side = max(settings.width, settings.height)
                // Pass 1: colours from a sample of frames and pixels.
                val samples = ArrayList<Int>()
                var frameIndex = 0
                FrameReader.read(context, uri, 0, durationUs, fps, side, true, null) { frame ->
                    if (cancelled) throw InterruptedException()
                    if (frameIndex++ % 4 == 0) {
                        val argb = frame.argb!!
                        var i = 0
                        while (i < argb.size) {
                            samples += argb[i]
                            i += 7
                        }
                    }
                }
                val palette = GifEncoder.palette(samples.toIntArray())
                // Pass 2: the frames.
                var encoder: GifEncoder? = null
                try {
                    FrameReader.read(context, uri, 0, durationUs, fps, side, true, null) { frame ->
                        if (cancelled) throw InterruptedException()
                        val e = encoder ?: GifEncoder(gif, frame.width, frame.height, palette, (1000 / fps).toInt()).also { encoder = it }
                        e.addFrame(frame.argb!!)
                        val p = VIDEO_SHARE + (1 - VIDEO_SHARE) * frame.timeUs / durationUs.toDouble()
                        handler.post { send("running", progress = p) }
                        ExportService.progress(context, settings.fileName, p)
                    }
                } finally {
                    encoder?.close()
                }
                mp4.delete()
                outputFile = gif
                handler.post { finish("completed", result = video) }
            } catch (_: InterruptedException) {
                gif.delete()
            } catch (e: Exception) {
                Log.e(TAG, "GIF encoding failed", e)
                gif.delete()
                handler.post { finish("failed", error = e.message ?: e.toString()) }
            }
        }, "jve-gif-$id").start()
    }

    private fun finish(state: String, result: ExportResult? = null, error: String? = null) {
        if (finished) return
        finished = true
        handler.removeCallbacks(poll)
        send(
            state,
            progress = if (state == "completed") 1.0 else null,
            extra = buildMap {
                if (result != null) {
                    put("path", outputFile.absolutePath)
                    put("sizeBytes", outputFile.length())
                    put("durationUs", result.approximateDurationMs * 1000)
                }
                put("elapsedMs", SystemClock.elapsedRealtime() - startedAt)
                if (error != null) put("error", error)
            },
        )
        transformer = null
        ExportService.finished(context)
        onFinished(this)
    }

    private fun send(state: String, progress: Double? = null, extra: Map<String, Any?> = emptyMap()) {
        emit(
            buildMap {
                put("type", "export")
                put("jobId", id)
                put("state", state)
                if (progress != null) put("progress", progress)
                putAll(extra)
            },
        )
    }

    companion object {
        private const val TAG = "JveExport"
        private const val POLL_MS = 250L

        /** Share of a GIF export's progress spent rendering the video. */
        private const val VIDEO_SHARE = 0.6
    }
}
