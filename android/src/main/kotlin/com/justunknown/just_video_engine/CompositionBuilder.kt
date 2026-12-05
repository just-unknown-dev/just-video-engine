@file:androidx.annotation.OptIn(
    markerClass = [androidx.media3.common.util.UnstableApi::class, androidx.media3.common.util.ExperimentalApi::class],
)

package com.justunknown.just_video_engine

import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.Effect
import androidx.media3.common.MediaItem
import androidx.media3.common.SpeedParameters
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.GainProcessor
import androidx.media3.common.audio.SpeedProvider
import androidx.media3.common.util.Size
import androidx.media3.transformer.Composition
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import com.justunknown.just_video_engine.gl.FrameRateStage
import com.justunknown.just_video_engine.gl.LayerCompositorEffect
import com.justunknown.just_video_engine.gl.PlanHolder
import java.io.File
import java.io.FileOutputStream
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.roundToLong
import kotlin.math.sin

/**
 * Turns a [Plan] into a Media3 [Composition].
 *
 * Media3 plays a single video sequence: the plan's bottom layer, with its
 * gaps filled by transparent stills so it spans the whole plan. Every visual
 * layer (including that bottom one) is drawn by [LayerCompositorEffect],
 * which receives the bottom layer's frames as input and decodes the other
 * layers itself. Sound from every layer is mixed through extra audio-only
 * sequences. One video input keeps seeking and paused previews reliable.
 */
internal class CompositionBuilder(private val context: Context) {

    class Result(val composition: Composition, val holder: PlanHolder)

    /**
     * [reuse] keeps the same plan holder across compositions, so a preview can
     * swap plans without rebuilding its effect pipeline.
     */
    fun build(
        plan: Plan,
        outputWidth: Int,
        outputHeight: Int,
        frameRate: Double = plan.frameRate,
        reuse: PlanHolder? = null,
        forExport: Boolean = false,
        keepHdr: Boolean = false,
    ): Result {
        val output = Size(outputWidth, outputHeight)
        val fps = frameRate.roundToInt().coerceIn(1, 240)
        val holder = reuse?.also { it.plan = plan } ?: PlanHolder(plan)
        holder.hdrWhite = if (plan.hdrTransfer == "pq") PlanHolder.PQ_WHITE else PlanHolder.HLG_WHITE

        val sequences = mutableListOf<EditedMediaItemSequence>()
        sequences += baseSequence(plan.videoLayers.firstOrNull(), plan.durationUs, fps)
        for (layer in plan.videoLayers.drop(1)) {
            if (layer.hasAudio) sequences += audioSequence(layer, plan.durationUs)
        }
        for (layer in plan.audioLayers) sequences += audioSequence(layer, plan.durationUs)

        val videoEffects = mutableListOf<Effect>()
        videoEffects += LayerCompositorEffect(context, holder, output)
        // Exports come out at exactly the chosen frame rate.
        if (forExport) videoEffects += FrameRateStage(frameRate)

        val composition = Composition.Builder(sequences)
            .setEffects(Effects(emptyList(), videoEffects))
            .setHdrMode(if (keepHdr) Composition.HDR_MODE_KEEP_HDR else Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL)
            .build()
        return Result(composition, holder)
    }

    /** Bottom layer, continuous from 0 to [totalUs]; empty stretches are transparent stills. */
    private fun baseSequence(layer: Layer?, totalUs: Long, fps: Int): EditedMediaItemSequence {
        val hasAudio = layer?.hasAudio == true
        val trackTypes = if (hasAudio) setOf(C.TRACK_TYPE_VIDEO, C.TRACK_TYPE_AUDIO) else setOf(C.TRACK_TYPE_VIDEO)
        val builder = EditedMediaItemSequence.Builder(trackTypes)
        var cursor = 0L
        for (segment in layer?.segments.orEmpty()) {
            if (segment.startUs > cursor) builder.addItem(fillerItem(segment.startUs - cursor, fps))
            builder.addItem(
                when (segment.kind) {
                    SegmentKind.VIDEO -> mediaItem(segment, removeVideo = false)
                    SegmentKind.IMAGE -> stillItem(Uri.parse(segment.uri), segment.durationUs, fps)
                    SegmentKind.SOLID, SegmentKind.AUDIO, SegmentKind.ADJUSTMENT -> fillerItem(segment.durationUs, fps)
                },
            )
            cursor = segment.endUs
        }
        if (totalUs > cursor || cursor == 0L) builder.addItem(fillerItem(max(1L, totalUs - cursor), fps))
        return builder.build()
    }

    private fun audioSequence(layer: Layer, totalUs: Long): EditedMediaItemSequence {
        val builder = EditedMediaItemSequence.Builder(setOf(C.TRACK_TYPE_AUDIO))
        var cursor = 0L
        for (segment in layer.segments) {
            if (!segment.includeAudio) continue
            if (segment.startUs > cursor) builder.addGap(segment.startUs - cursor)
            builder.addItem(mediaItem(segment, removeVideo = true))
            cursor = segment.endUs
        }
        if (totalUs > cursor) builder.addGap(totalUs - cursor)
        return builder.build()
    }

    private fun mediaItem(segment: Segment, removeVideo: Boolean): EditedMediaItem {
        val end = min(segment.sourceEndUs, segment.mediaDurationUs).coerceAtLeast(segment.sourceStartUs + 1)
        val item = MediaItem.Builder()
            .setUri(segment.uri)
            .setClippingConfiguration(
                MediaItem.ClippingConfiguration.Builder()
                    .setStartPositionUs(segment.sourceStartUs)
                    .setEndPositionUs(end)
                    .build(),
            )
            .build()
        val builder = EditedMediaItem.Builder(item)
            .setDurationUs(segment.mediaDurationUs.coerceAtLeast(1))
            .setRemoveAudio(!segment.includeAudio)
            .setRemoveVideo(removeVideo)
            .setEffects(Effects(audioProcessors(segment), emptyList()))
        val ramp = segment.speedRamp
        if (ramp != null) {
            val sourceDuration = (end - segment.sourceStartUs).coerceAtLeast(1)
            builder.setSpeed(SpeedParameters(RampSpeedProvider(segment.speed, ramp, sourceDuration), true))
        } else if (abs(segment.speed - 1.0) > 1e-6) {
            builder.setSpeed(SpeedParameters(ConstantSpeedProvider(segment.speed.toFloat()), true))
        }
        return builder.build()
    }

    private fun stillItem(uri: Uri, durationUs: Long, fps: Int): EditedMediaItem {
        val item = MediaItem.Builder().setUri(uri).setImageDurationMs(max(1L, durationUs / 1000)).build()
        return EditedMediaItem.Builder(item)
            .setDurationUs(max(1L, durationUs))
            .setFrameRate(fps)
            .build()
    }

    /** Transparent still: keeps the base sequence running where nothing is shown. */
    private fun fillerItem(durationUs: Long, fps: Int) = stillItem(solidImage(0x00000000), durationUs, fps)

    private fun audioProcessors(segment: Segment): List<AudioProcessor> {
        if (!segment.includeAudio) return emptyList()
        val provider = SegmentGainProvider(segment)
        val gain = if (provider.isUnity) emptyList() else listOf<AudioProcessor>(GainProcessor(provider))
        return AudioEffects.processors(segment.audioEffects) + gain
    }

    /** A cached 16×16 PNG of [argb]. */
    private fun solidImage(argb: Int): Uri {
        val dir = File(context.cacheDir, "jve_solids").apply { mkdirs() }
        val file = File(dir, "solid_%08x.png".format(argb))
        if (!file.exists()) {
            val bitmap = Bitmap.createBitmap(16, 16, Bitmap.Config.ARGB_8888)
            bitmap.eraseColor(argb)
            val tmp = File(dir, file.name + ".tmp")
            FileOutputStream(tmp).use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
            bitmap.recycle()
            tmp.renameTo(file)
        }
        return Uri.fromFile(file)
    }
}

/** Clip volume keyframes, fades and transition crossfades, applied after speed change. */
internal class SegmentGainProvider(private val segment: Segment) : GainProcessor.GainProvider {
    private val volume = segment.volume

    val isUnity = !volume.isAnimated && volume.value == 1.0 && segment.fadeInUs <= 0 && segment.fadeOutUs <= 0 &&
        segment.transitionIn == null && segment.transitionOut == null

    override fun getGainFactorAtSamplePosition(samplePosition: Long, sampleRate: Int): Float {
        val t = samplePosition * 1_000_000L / sampleRate
        var gain = volume.at(t)
        if (segment.fadeInUs > 0 && t < segment.fadeInUs) gain *= t.toDouble() / segment.fadeInUs
        val fadeOutStart = segment.durationUs - segment.fadeOutUs
        if (segment.fadeOutUs > 0 && t > fadeOutStart) {
            gain *= ((segment.durationUs - t).coerceAtLeast(0)).toDouble() / segment.fadeOutUs
        }
        // Equal-power crossfade across transitions.
        segment.transitionIn?.let { if (t < it.durationUs) gain *= sin(t.toDouble() / it.durationUs * PI / 2) }
        segment.transitionOut?.let {
            val start = segment.durationUs - it.durationUs
            if (t > start) gain *= cos((t - start).toDouble() / it.durationUs * PI / 2)
        }
        return gain.toFloat().coerceIn(0f, 4f)
    }

    override fun isUnityUntil(samplePosition: Long, sampleRate: Int): Long =
        if (isUnity) C.TIME_END_OF_SOURCE else samplePosition + 1
}

internal class ConstantSpeedProvider(private val speed: Float) : SpeedProvider {
    override fun getSpeed(timeUs: Long) = speed
    override fun getNextSpeedChangeTimeUs(timeUs: Long) = C.TIME_UNSET
}

/** [Ramp] steps over the clip's source range; times are relative to the clip start. */
internal class RampSpeedProvider(
    private val base: Double,
    private val ramp: Ramp,
    sourceDurationUs: Long,
) : SpeedProvider {
    private val boundaries = LongArray(ramp.positions.size) { (ramp.positions[it] * sourceDurationUs).roundToLong() }

    override fun getSpeed(timeUs: Long): Float {
        var rate = ramp.rates[0]
        for (i in boundaries.indices) if (boundaries[i] <= timeUs) rate = ramp.rates[i]
        return (base * rate).toFloat()
    }

    override fun getNextSpeedChangeTimeUs(timeUs: Long): Long {
        for (b in boundaries) if (b > timeUs) return b
        return C.TIME_UNSET
    }
}

/**
 * Placement of a layer for one frame, in model units: [x]/[y] in half-canvas
 * units (y down), [rotation] clockwise degrees.
 */
internal class Pose(var x: Double, var y: Double, var scale: Double, var rotation: Double, var alpha: Double)

/** Transition animations, applied to both overlapping segments. */
internal object Transitions {
    private fun smooth(p: Double) = p * p * (3 - 2 * p)

    fun apply(t: PlanTransition, progress: Double, incoming: Boolean, pose: Pose) {
        val p = progress.coerceIn(0.0, 1.0)
        val e = smooth(p)
        when (t.type) {
            "dissolve" -> if (t.onTop) pose.alpha *= if (incoming) p else 1 - p
            "dipBlack" ->
                pose.alpha *= if (incoming) ((p - 0.5) * 2).coerceIn(0.0, 1.0) else (1 - p * 2).coerceIn(0.0, 1.0)
            "pushLeft" -> pose.x += if (incoming) 2 * (1 - e) else -2 * e
            "pushRight" -> pose.x += if (incoming) -2 * (1 - e) else 2 * e
            "pushUp" -> pose.y += if (incoming) 2 * (1 - e) else -2 * e
            "pushDown" -> pose.y += if (incoming) -2 * (1 - e) else 2 * e
            "zoomIn" -> {
                pose.scale *= if (incoming) 0.6 + 0.4 * e else 1 + 0.6 * e
                if (t.onTop) pose.alpha *= if (incoming) p else 1 - p
            }
            "zoomOut" -> {
                pose.scale *= if (incoming) 1.5 - 0.5 * e else 1 - 0.5 * e
                if (t.onTop) pose.alpha *= if (incoming) p else 1 - p
            }
            "spin" -> {
                pose.rotation += if (incoming) -180 * (1 - e) else 180 * e
                pose.scale *= if (incoming) 0.3 + 0.7 * e else 1 - 0.7 * e
                if (t.onTop) pose.alpha *= if (incoming) p else 1 - p
            }
            // Text and sticker entrances / exits (incoming = entrance).
            "text.fade" -> pose.alpha *= if (incoming) p else 1 - p
            "text.slideUp" -> slide(pose, incoming, p, e, dx = 0.0, dy = 0.25)
            "text.slideDown" -> slide(pose, incoming, p, e, dx = 0.0, dy = -0.25)
            "text.slideLeft" -> slide(pose, incoming, p, e, dx = 0.35, dy = 0.0)
            "text.slideRight" -> slide(pose, incoming, p, e, dx = -0.35, dy = 0.0)
            "text.pop" -> {
                pose.scale *= if (incoming) backOut(p) else 1 - 0.4 * e
                pose.alpha *= if (incoming) (p * 3).coerceAtMost(1.0) else 1 - p
            }
            "text.zoom" -> {
                pose.scale *= if (incoming) 0.3 + 0.7 * e else 1 + 0.5 * e
                pose.alpha *= if (incoming) p else 1 - p
            }
            "text.spin" -> {
                pose.rotation += if (incoming) -90 * (1 - e) else 90 * e
                pose.scale *= if (incoming) 0.5 + 0.5 * e else 1 - 0.5 * e
                pose.alpha *= if (incoming) p else 1 - p
            }
        }
    }

    /** Entrance moves from (dx, dy) to place; exit moves on beyond it. */
    private fun slide(pose: Pose, incoming: Boolean, p: Double, e: Double, dx: Double, dy: Double) {
        val k = if (incoming) 1 - e else -e
        pose.x += dx * k
        pose.y += dy * k
        pose.alpha *= if (incoming) p else 1 - p
    }

    private fun backOut(p: Double): Double {
        val c1 = 1.70158
        val c3 = c1 + 1
        val x = p - 1
        return 1 + c3 * x * x * x + c1 * x * x
    }
}
