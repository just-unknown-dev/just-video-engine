@file:androidx.annotation.OptIn(markerClass = [androidx.media3.common.util.UnstableApi::class])

package com.justunknown.just_video_engine

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.media3.common.Effect
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.effect.Presentation
import androidx.media3.transformer.Composition
import androidx.media3.transformer.DefaultEncoderFactory
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import java.io.File

/**
 * Makes an editing proxy of a video: SDR H.264 at [shortSide], with a key
 * frame every half second so seeking and scrubbing stay fast. Proxies are
 * cached by source and size, so asking again returns the existing file.
 */
internal class ProxyJob(
    val id: Int,
    private val context: Context,
    private val uri: String,
    private val shortSide: Int,
    private val emit: (Map<String, Any?>) -> Unit,
    private val onFinished: (ProxyJob) -> Unit,
) {
    private val main = Handler(Looper.getMainLooper())
    private var transformer: Transformer? = null
    private val output = File(
        File(context.filesDir, "jve_proxies").apply { mkdirs() },
        "proxy_${uri.hashCode().toUInt().toString(16)}_$shortSide.mp4",
    )
    private val partial = File(output.path + ".part.mp4")

    fun start() {
        if (output.exists() && output.length() > 0) {
            finish("completed", output.absolutePath)
            return
        }
        val item = EditedMediaItem.Builder(MediaItem.fromUri(uri))
            .setEffects(Effects(emptyList(), listOf<Effect>(Presentation.createForShortSide(shortSide))))
            .build()
        val encoders = DefaultEncoderFactory.Builder(context)
            .setRequestedVideoEncoderSettings(
                VideoEncoderSettings.Builder()
                    .setBitrate(bitrateFor(shortSide))
                    .setiFrameIntervalSeconds(0.5f)
                    .build(),
            )
            .setEnableFallback(true)
            .build()
        val t = Transformer.Builder(context)
            .setVideoMimeType(MimeTypes.VIDEO_H264)
            .setAudioMimeType(MimeTypes.AUDIO_AAC)
            .setEncoderFactory(encoders)
            .addListener(object : Transformer.Listener {
                override fun onCompleted(composition: Composition, exportResult: ExportResult) {
                    if (partial.renameTo(output)) {
                        finish("completed", output.absolutePath)
                    } else {
                        finish("failed", error = "Could not save the proxy")
                    }
                }

                override fun onError(composition: Composition, exportResult: ExportResult, exportException: ExportException) {
                    Log.e(TAG, "Proxy failed", exportException)
                    partial.delete()
                    finish("failed", error = exportException.message ?: exportException.toString())
                }
            })
            .build()
        transformer = t
        val composition = Composition.Builder(EditedMediaItemSequence.Builder(item).build())
            .setHdrMode(Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL)
            .build()
        t.start(composition, partial.absolutePath)
        val holder = ProgressHolder()
        val poll = object : Runnable {
            override fun run() {
                val tr = transformer ?: return
                if (tr.getProgress(holder) == Transformer.PROGRESS_STATE_AVAILABLE) {
                    emit(mapOf("type" to "proxy", "jobId" to id, "state" to "running", "progress" to holder.progress / 100.0))
                }
                main.postDelayed(this, 300)
            }
        }
        main.postDelayed(poll, 300)
    }

    fun cancel() {
        main.post {
            transformer?.cancel()
            partial.delete()
            finish("cancelled")
        }
    }

    @Volatile private var finished = false

    private fun finish(state: String, path: String? = null, error: String? = null) {
        if (finished) return
        finished = true
        main.post {
            transformer = null
            emit(mapOf("type" to "proxy", "jobId" to id, "state" to state, "progress" to 1.0, "path" to path, "error" to error))
            onFinished(this)
        }
    }

    companion object {
        private const val TAG = "JveProxy"

        private fun bitrateFor(shortSide: Int) = when {
            shortSide <= 360 -> 1_200_000
            shortSide <= 540 -> 2_500_000
            else -> 4_500_000
        }
    }
}
