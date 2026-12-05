@file:androidx.annotation.OptIn(
    markerClass = [androidx.media3.common.util.UnstableApi::class, androidx.media3.common.util.ExperimentalApi::class],
)

package com.justunknown.just_video_engine

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.Size
import com.justunknown.just_video_engine.gl.PlanHolder
import androidx.media3.transformer.CompositionPlayer
import io.flutter.view.TextureRegistry
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * Real-time preview of a [Plan] into a Flutter texture.
 *
 * Plans are rendered at a reduced preview resolution; every edit sends a new
 * plan and the composition is rebuilt at the current position.
 */
internal class PreviewSession(
    val id: Int,
    private val context: Context,
    textureRegistry: TextureRegistry,
    private val emit: (Map<String, Any?>) -> Unit,
) {
    private val producer = textureRegistry.createSurfaceProducer()
    val textureId: Long = producer.id()

    private val handler = Handler(Looper.getMainLooper())
    private val builder = CompositionBuilder(context)
    private var player: CompositionPlayer? = null
    private var holder: PlanHolder? = null
    private var composition: androidx.media3.transformer.Composition? = null

    /** Set once playback reaches the end; cleared when the composition is re-applied. */
    private var endedSinceComposition = false
    private var plan: Plan? = null
    private var outputWidth = 0
    private var outputHeight = 0
    private var surfaceAttached = false
    private var lastError: String? = null
    private var disposed = false
    private var structure: String? = null

    private val ticker = object : Runnable {
        override fun run() {
            if (disposed) return
            emitState()
            if (player?.isPlaying == true) handler.postDelayed(this, TICK_MS)
        }
    }

    private val listener = object : Player.Listener {
        override fun onPlaybackStateChanged(playbackState: Int) {
            if (playbackState == Player.STATE_ENDED) {
                endedSinceComposition = true
                player?.pause()
            }
            emitState()
        }

        override fun onIsPlayingChanged(isPlaying: Boolean) {
            emitState()
            if (isPlaying) {
                handler.removeCallbacks(ticker)
                handler.post(ticker)
            }
        }

        override fun onPlayerError(error: PlaybackException) {
            if (isReleaseTimeout(error)) {
                // A replaced player was slow to let go of its codecs; the
                // current one is unaffected.
                Log.w(TAG, "Previous player was slow to release", error)
                return
            }
            Log.e(TAG, "Preview error", error)
            lastError = error.message ?: error.errorCodeName
            emitState()
        }
    }

    init {
        producer.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
            override fun onSurfaceAvailable() {
                surfaceAttached = false
                attachSurface()
            }

            override fun onSurfaceCleanup() {
                surfaceAttached = false
                player?.clearVideoSurface()
            }
        })
    }

    fun setPlan(newPlan: Plan, positionUs: Long?) {
        val previous = plan
        plan = newPlan
        lastError = null
        if (newPlan.isEmpty) {
            releasePlayer()
            emitState()
            return
        }
        val (w, h) = previewSize(newPlan)
        val wasPlaying = player?.playWhenReady ?: false
        val currentUs = player?.let { it.currentPosition * 1000 } ?: 0L
        if (w != outputWidth || h != outputHeight) {
            outputWidth = w
            outputHeight = h
            producer.setSize(w, h)
            surfaceAttached = false
        }
        // The player's effect pipeline is built once per output size, and its
        // sequences follow the plan's sound sources; when those change, start
        // a fresh player.
        val audioSequences = newPlan.videoLayers.drop(1).count { it.hasAudio } + newPlan.audioLayers.size
        val newStructure = "${newPlan.videoLayers.firstOrNull()?.hasAudio}|$audioSequences|${w}x$h"
        if (newStructure != structure) {
            releasePlayer()
            structure = newStructure
        }
        val p = ensurePlayer()
        val startUs = (positionUs ?: if (previous == null) 0L else currentUs)
            .coerceIn(0, max(0, newPlan.durationUs - 1))
        val result = builder.build(newPlan, w, h, reuse = holder)
        holder = result.holder
        composition = result.composition
        endedSinceComposition = false
        result.holder.stillTimeUs = if (wasPlaying) -1 else startUs
        p.setComposition(result.composition, startUs / 1000)
        p.prepare()
        p.playWhenReady = wasPlaying
        attachSurface()
        emitState()
    }

    /**
     * Swaps in a plan whose media and timing are unchanged (only transforms or
     * effect settings differ). The compositor reads it on the next frame, so
     * no rebuild is needed; when paused, the frame is re-rendered.
     */
    fun updateLive(newPlan: Plan) {
        val h = holder
        val p = player
        if (h == null || p == null) {
            setPlan(newPlan, null)
            return
        }
        plan = newPlan
        h.plan = newPlan
        if (!p.isPlaying) {
            if (h.stillTimeUs < 0) h.stillTimeUs = p.currentPosition * 1000
            // ExoPlayer ignores a seek to where it already is, so step away and
            // back: the frame is decoded and drawn again with the new plan.
            val position = p.currentPosition
            p.seekTo(position + 1)
            p.seekTo(position)
        }
    }

    fun play() {
        val p = player ?: return
        val atEnd = p.playbackState == Player.STATE_ENDED ||
            p.currentPosition * 1000 >= (plan?.durationUs ?: 0) - 50_000
        val startMs = if (atEnd) 0L else p.currentPosition
        val c = composition
        if (endedSinceComposition && c != null) {
            // Once a composition has played to its end, seeking alone leaves
            // the player stuck; re-applying it resets the end-of-stream state.
            endedSinceComposition = false
            p.setComposition(c, startMs)
            p.prepare()
        } else if (atEnd) {
            p.seekTo(0)
        }
        holder?.stillTimeUs = -1
        p.play()
    }

    fun pause() {
        player?.pause()
        emitState()
    }

    fun seekTo(positionUs: Long) {
        val p = player ?: return
        val limit = max(0, (plan?.durationUs ?: 0) - 1)
        val target = positionUs.coerceIn(0, limit)
        holder?.stillTimeUs = if (p.playWhenReady) -1 else target
        p.seekTo(target / 1000)
        if (DEBUG) Log.d(TAG, "seekTo $positionUs -> pos=${p.currentPosition}")
        emitState()
    }

    fun setScrubbing(enabled: Boolean) {
        if (DEBUG) Log.d(TAG, "scrubbing $enabled")
        player?.setScrubbingModeEnabled(enabled)
    }

    fun dispose() {
        disposed = true
        handler.removeCallbacksAndMessages(null)
        releasePlayer()
        producer.release()
    }

    private fun ensurePlayer(): CompositionPlayer {
        player?.let { return it }
        // One video input; every layer is drawn by LayerCompositorEffect.
        val p = CompositionPlayer.Builder(context).build()
        p.addListener(listener)
        player = p
        surfaceAttached = false
        return p
    }

    private fun isReleaseTimeout(error: Throwable): Boolean {
        var cause: Throwable? = error
        while (cause != null) {
            if (cause is androidx.media3.exoplayer.ExoTimeoutException &&
                cause.timeoutOperation == androidx.media3.exoplayer.ExoTimeoutException.TIMEOUT_OPERATION_RELEASE
            ) {
                return true
            }
            cause = cause.cause
        }
        return false
    }

    private fun releasePlayer() {
        player?.let {
            it.removeListener(listener)
            it.release()
        }
        player = null
        holder = null
        composition = null
        surfaceAttached = false
    }

    private fun attachSurface() {
        val p = player ?: return
        if (surfaceAttached || outputWidth == 0) return
        val surface = producer.surface ?: return
        p.setVideoSurface(surface, Size(outputWidth, outputHeight))
        surfaceAttached = true
    }

    private fun emitState() {
        if (disposed) return
        val p = player
        emit(
            mapOf(
                "type" to "preview",
                "sessionId" to id,
                "positionUs" to (p?.currentPosition ?: 0L) * 1000,
                "durationUs" to (plan?.durationUs ?: 0L),
                "isPlaying" to (p?.isPlaying ?: false),
                "isBuffering" to (p?.playbackState == Player.STATE_BUFFERING),
                "isReady" to (p?.playbackState == Player.STATE_READY),
                "width" to outputWidth,
                "height" to outputHeight,
                "error" to lastError,
                "timestampMs" to SystemClock.elapsedRealtime(),
            ),
        )
    }

    /** Canvas aspect, longest side capped for real-time performance. */
    private fun previewSize(plan: Plan): Pair<Int, Int> {
        val longSide = max(plan.width, plan.height)
        val scale = if (longSide > MAX_PREVIEW_SIDE) MAX_PREVIEW_SIDE.toDouble() / longSide else 1.0
        fun even(v: Double) = max(2, (v / 2).roundToInt() * 2)
        return even(plan.width * scale) to even(plan.height * scale)
    }

    companion object {
        private const val TAG = "JvePreview"
        private const val TICK_MS = 33L
        private const val MAX_PREVIEW_SIDE = 1280
        private const val DEBUG = false
    }
}
