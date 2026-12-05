package com.justunknown.just_video_engine

import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.pow

/** Mirrors `RenderPlan` in package:just_video_core. Parsed from its JSON. */
internal class Plan(
    val width: Int,
    val height: Int,
    val frameRate: Double,
    val backgroundColor: Int,
    val durationUs: Long,
    /** Bottom to top. */
    val videoLayers: List<Layer>,
    val audioLayers: List<Layer>,
) {
    val isEmpty get() = durationUs <= 0

    /** Highest frame rate of the bottom layer's video (what the compositor receives). */
    val maxBaseFrameRate: Double
        get() = videoLayers.firstOrNull()?.segments?.maxOfOrNull { it.frameRate } ?: 0.0

    /** Transfer of the first HDR source, or null if everything is SDR. */
    val hdrTransfer: String?
        get() = videoLayers.firstNotNullOfOrNull { l -> l.segments.firstNotNullOfOrNull { it.colorTransfer } }

    companion object {
        fun parse(source: String): Plan {
            val json = JSONObject(source)
            return Plan(
                width = json.getInt("width"),
                height = json.getInt("height"),
                frameRate = json.optDouble("frameRate", 30.0),
                backgroundColor = json.optLong("backgroundColor", 0xFF000000).toInt(),
                durationUs = json.getLong("durationUs"),
                videoLayers = json.getJSONArray("videoLayers").mapObjects(Layer::parse),
                audioLayers = json.getJSONArray("audioLayers").mapObjects(Layer::parse),
            )
        }
    }
}

internal class Layer(val trackId: String, val segments: List<Segment>) {
    val hasAudio = segments.any { it.includeAudio }

    /** Segment showing at [timeUs], or null in a gap. */
    fun segmentAt(timeUs: Long): Segment? {
        var lo = 0
        var hi = segments.size - 1
        while (lo <= hi) {
            val mid = (lo + hi) ushr 1
            val s = segments[mid]
            when {
                timeUs < s.startUs -> hi = mid - 1
                timeUs >= s.endUs -> lo = mid + 1
                else -> return s
            }
        }
        return null
    }

    companion object {
        fun parse(json: JSONObject) = Layer(
            trackId = json.getString("trackId"),
            segments = json.getJSONArray("segments").mapObjects(Segment::parse),
        )
    }
}

internal enum class SegmentKind { VIDEO, IMAGE, AUDIO, SOLID, ADJUSTMENT }

internal class Segment(
    val clipId: String,
    val kind: SegmentKind,
    val uri: String?,
    val startUs: Long,
    val durationUs: Long,
    val sourceStartUs: Long,
    val sourceEndUs: Long,
    val mediaDurationUs: Long,
    val speed: Double,
    val includeAudio: Boolean,
    val includeVideo: Boolean,
    val displayWidth: Int,
    val displayHeight: Int,
    val volume: Animated,
    val fadeInUs: Long,
    val fadeOutUs: Long,
    val transform: Transform,
    val effects: List<PlanEffect>,
    val color: Int,
    val speedRamp: Ramp?,
    val crop: Crop?,
    val transitionIn: PlanTransition?,
    val transitionOut: PlanTransition?,
    val audioEffects: List<PlanEffect>,
    val mask: PlanMask?,
    /** `LayerBlend` name; "normal" for plain alpha compositing. */
    val blend: String,
    /** `hlg` / `pq` for HDR sources. */
    val colorTransfer: String?,
    /** Source frames per second of timeline (after speed); 0 if unknown. */
    val frameRate: Double,
) {
    val endUs get() = startUs + durationUs

    companion object {
        fun parse(json: JSONObject) = Segment(
            clipId = json.getString("clipId"),
            kind = SegmentKind.valueOf(json.getString("kind").uppercase()),
            uri = json.optString("uri").takeIf { it.isNotEmpty() },
            startUs = json.getLong("startUs"),
            durationUs = json.getLong("durationUs"),
            sourceStartUs = json.optLong("sourceStartUs"),
            sourceEndUs = json.optLong("sourceEndUs"),
            mediaDurationUs = json.optLong("mediaDurationUs"),
            speed = json.optDouble("speed", 1.0),
            includeAudio = json.optBoolean("includeAudio"),
            includeVideo = json.optBoolean("includeVideo"),
            displayWidth = json.optInt("displayWidth"),
            displayHeight = json.optInt("displayHeight"),
            volume = Animated.parse(json.opt("volume"), 1.0),
            fadeInUs = json.optLong("fadeInUs"),
            fadeOutUs = json.optLong("fadeOutUs"),
            transform = Transform.parse(json.optJSONObject("transform")),
            effects = json.optJSONArray("effects")?.mapObjects(PlanEffect::parse) ?: emptyList(),
            color = json.optLong("color", 0xFF000000).toInt(),
            speedRamp = json.optJSONArray("speedRamp")?.let(Ramp::parse),
            crop = json.optJSONArray("crop")?.let(Crop::parse),
            transitionIn = json.optJSONObject("transitionIn")?.let(PlanTransition::parse),
            transitionOut = json.optJSONObject("transitionOut")?.let(PlanTransition::parse),
            audioEffects = json.optJSONArray("audioEffects")?.mapObjects(PlanEffect::parse) ?: emptyList(),
            mask = json.optJSONObject("mask")?.let(PlanMask::parse),
            blend = json.optString("blend").takeIf { it.isNotEmpty() } ?: "normal",
            colorTransfer = json.optString("colorTransfer").takeIf { it.isNotEmpty() },
            frameRate = json.optDouble("frameRate", 0.0),
        )
    }
}

/** Piecewise-constant speed over source fractions, as in `SpeedRamp`. */
internal class Ramp(val positions: DoubleArray, val rates: DoubleArray) {
    fun rateAt(fraction: Double): Double {
        var rate = rates[0]
        for (i in positions.indices) if (positions[i] <= fraction) rate = rates[i]
        return rate
    }

    private fun end(i: Int) = if (i + 1 < positions.size) positions[i + 1] else 1.0

    /** Timeline length per unit of source at speed 1 (as `SpeedRamp.timeFactor`). */
    val timeFactor: Double by lazy {
        var sum = 0.0
        for (i in positions.indices) sum += (end(i) - positions[i]) / rates[i]
        sum
    }

    /** Source fraction reached after timeline fraction [t] (both 0..1). */
    fun sourceFractionAt(t: Double): Double {
        val target = t.coerceIn(0.0, 1.0) * timeFactor
        var elapsed = 0.0
        for (i in positions.indices) {
            val time = (end(i) - positions[i]) / rates[i]
            if (elapsed + time >= target) return positions[i] + (target - elapsed) * rates[i]
            elapsed += time
        }
        return 1.0
    }

    companion object {
        fun parse(json: JSONArray): Ramp {
            val n = json.length()
            return Ramp(
                DoubleArray(n) { json.getJSONArray(it).getDouble(0) },
                DoubleArray(n) { json.getJSONArray(it).getDouble(1) },
            )
        }
    }
}

/** Inset fractions of the source frame. */
internal class Crop(val left: Double, val top: Double, val right: Double, val bottom: Double) {
    val widthFactor get() = (1 - left - right).coerceIn(0.05, 1.0)
    val heightFactor get() = (1 - top - bottom).coerceIn(0.05, 1.0)

    companion object {
        fun parse(json: JSONArray) = Crop(json.getDouble(0), json.getDouble(1), json.getDouble(2), json.getDouble(3))
    }
}

internal class PlanTransition(val type: String, val durationUs: Long, val onTop: Boolean) {
    companion object {
        fun parse(json: JSONObject) = PlanTransition(
            json.getString("type"),
            json.getLong("durationUs"),
            json.optBoolean("onTop"),
        )
    }
}

internal class Transform(
    val x: Animated,
    val y: Animated,
    val scale: Animated,
    val rotation: Animated,
    val opacity: Animated,
    val flipX: Boolean,
    val flipY: Boolean,
    val fit: String,
) {
    companion object {
        fun parse(json: JSONObject?) = Transform(
            x = Animated.parse(json?.opt("x"), 0.0),
            y = Animated.parse(json?.opt("y"), 0.0),
            scale = Animated.parse(json?.opt("scale"), 1.0),
            rotation = Animated.parse(json?.opt("rotation"), 0.0),
            opacity = Animated.parse(json?.opt("opacity"), 1.0),
            flipX = json?.optBoolean("flipX") ?: false,
            flipY = json?.optBoolean("flipY") ?: false,
            fit = json?.optString("fit")?.takeIf { it.isNotEmpty() } ?: "fit",
        )
    }
}

internal class PlanEffect(val type: String, val params: Map<String, Animated>, val resource: String? = null) {
    fun param(key: String, default: Double = 0.0) = params[key]?.value ?: default

    companion object {
        fun parse(json: JSONObject): PlanEffect {
            val params = mutableMapOf<String, Animated>()
            json.optJSONObject("params")?.let { p ->
                for (key in p.keys()) params[key] = Animated.parse(p.get(key), 0.0)
            }
            return PlanEffect(
                json.getString("type"),
                params,
                json.optString("resource").takeIf { it.isNotEmpty() },
            )
        }
    }
}

/** Mirrors `ClipMask`: a shape in the clip's own frame. */
internal class PlanMask(
    val shape: String,
    val x: Animated,
    val y: Animated,
    val width: Animated,
    val height: Animated,
    val rotation: Animated,
    val feather: Animated,
    val roundness: Animated,
    val invert: Boolean,
) {
    companion object {
        fun parse(json: JSONObject) = PlanMask(
            shape = json.optString("shape", "circle"),
            x = Animated.parse(json.opt("x"), 0.0),
            y = Animated.parse(json.opt("y"), 0.0),
            width = Animated.parse(json.opt("width"), 0.6),
            height = Animated.parse(json.opt("height"), 0.6),
            rotation = Animated.parse(json.opt("rotation"), 0.0),
            feather = Animated.parse(json.opt("feather"), 0.1),
            roundness = Animated.parse(json.opt("roundness"), 0.0),
            invert = json.optBoolean("invert"),
        )
    }
}

/** Keyframed scalar, evaluated exactly like `AnimatedValue` in Dart. */
internal class Animated(val value: Double, private val times: LongArray, private val values: DoubleArray, private val easings: IntArray) {
    val isAnimated get() = times.isNotEmpty()

    fun at(timeUs: Long): Double {
        if (times.isEmpty()) return value
        if (timeUs <= times.first()) return values.first()
        if (timeUs >= times.last()) return values.last()
        var lo = 0
        var hi = times.size - 1
        while (hi - lo > 1) {
            val mid = (lo + hi) ushr 1
            if (times[mid] <= timeUs) lo = mid else hi = mid
        }
        val t = (timeUs - times[lo]).toDouble() / (times[hi] - times[lo])
        return values[lo] + (values[hi] - values[lo]) * ease(easings[lo], t)
    }

    companion object {
        private const val LINEAR = 0
        private const val HOLD = 1
        private const val EASE_IN = 2
        private const val EASE_OUT = 3
        private const val EASE_IN_OUT = 4

        private fun ease(easing: Int, t: Double): Double = when (easing) {
            HOLD -> 0.0
            EASE_IN -> t * t * t
            EASE_OUT -> 1 - (1 - t).pow(3)
            EASE_IN_OUT -> if (t < 0.5) 4 * t * t * t else 1 - (-2 * t + 2).pow(3) / 2
            else -> t
        }

        private fun easingOf(name: Any?) = when (name) {
            "hold" -> HOLD
            "easeIn" -> EASE_IN
            "easeOut" -> EASE_OUT
            "easeInOut" -> EASE_IN_OUT
            else -> LINEAR
        }

        fun constant(value: Double) = Animated(value, LongArray(0), DoubleArray(0), IntArray(0))

        fun parse(json: Any?, fallback: Double): Animated = when (json) {
            is Number -> constant(json.toDouble())
            is JSONObject -> {
                val keys = json.optJSONArray("k") ?: JSONArray()
                val n = keys.length()
                val times = LongArray(n)
                val values = DoubleArray(n)
                val easings = IntArray(n)
                for (i in 0 until n) {
                    val k = keys.getJSONArray(i)
                    times[i] = k.getLong(0)
                    values[i] = k.getDouble(1)
                    easings[i] = easingOf(k.opt(2))
                }
                Animated(json.optDouble("v", fallback), times, values, easings)
            }
            else -> constant(fallback)
        }
    }
}

private inline fun <T> JSONArray.mapObjects(transform: (JSONObject) -> T): List<T> =
    List(length()) { transform(getJSONObject(it)) }
