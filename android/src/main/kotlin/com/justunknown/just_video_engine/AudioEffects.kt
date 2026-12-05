@file:androidx.annotation.OptIn(markerClass = [androidx.media3.common.util.UnstableApi::class])

package com.justunknown.just_video_engine

import androidx.media3.common.C
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.AudioProcessor.AudioFormat
import androidx.media3.common.audio.BaseAudioProcessor
import androidx.media3.common.audio.SonicAudioProcessor
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt

/** Maps a plan's audio effects to Media3 audio processors (applied after speed). */
internal object AudioEffects {
    fun processors(effects: List<PlanEffect>): List<AudioProcessor> = effects.mapNotNull { e ->
        when (e.type) {
            "audio.pitch" -> e.param("semitones").takeIf { it != 0.0 }?.let { st ->
                SonicAudioProcessor().apply { setPitch(2.0.pow(st / 12).toFloat()) }
            }
            "audio.bass" -> ShelfEqProcessor(lowShelf = true, freq = 200.0, gainDb = e.param("gainDb", 4.0))
            "audio.treble" -> ShelfEqProcessor(lowShelf = false, freq = 4000.0, gainDb = e.param("gainDb", 4.0))
            "audio.reverb" -> ReverbProcessor(mix = e.param("mix", 0.3), room = e.param("room", 0.6))
            "audio.echo" -> EchoProcessor(
                delayMs = e.param("delayMs", 250.0),
                feedback = e.param("feedback", 0.35),
                mix = e.param("mix", 0.35),
            )
            "audio.robot" -> RobotProcessor()
            "audio.telephone" -> TelephoneProcessor()
            "audio.denoise" -> e.param("amount", 0.7).takeIf { it > 0.0 }?.let { DenoiseProcessor(it) }
            else -> null
        }
    }
}

/**
 * Base for effects written on float samples: accepts 16-bit or float PCM,
 * hands [process] interleaved floats in -1..1, and writes them back in the
 * input encoding.
 */
internal abstract class FloatPcmProcessor : BaseAudioProcessor() {
    protected var sampleRate = 44100
    protected var channels = 2
    private var buffer = FloatArray(0)

    override fun onConfigure(inputAudioFormat: AudioFormat): AudioFormat {
        if (inputAudioFormat.encoding != C.ENCODING_PCM_16BIT && inputAudioFormat.encoding != C.ENCODING_PCM_FLOAT) {
            throw AudioProcessor.UnhandledAudioFormatException(inputAudioFormat)
        }
        sampleRate = inputAudioFormat.sampleRate
        channels = inputAudioFormat.channelCount
        prepare()
        return inputAudioFormat
    }

    override fun queueInput(inputBuffer: ByteBuffer) {
        val remaining = inputBuffer.remaining()
        if (remaining == 0) return
        val float = inputAudioFormat.encoding == C.ENCODING_PCM_FLOAT
        val count = if (float) remaining / 4 else remaining / 2
        if (buffer.size < count) buffer = FloatArray(count)
        val src = inputBuffer.order(ByteOrder.nativeOrder())
        for (i in 0 until count) buffer[i] = if (float) src.getFloat() else src.getShort() / 32768f
        process(buffer, count / channels)
        val out = replaceOutputBuffer(remaining)
        for (i in 0 until count) {
            val v = buffer[i].coerceIn(-1f, 1f)
            if (float) out.putFloat(v) else out.putShort((v * 32767f).roundToInt().toShort())
        }
        out.flip()
    }

    override fun onFlush() = prepare()

    override fun onReset() = prepare()

    /** (Re)allocate state for the current [sampleRate] / [channels]. */
    protected abstract fun prepare()

    /** Process [frames] frames of interleaved samples in place. */
    protected abstract fun process(samples: FloatArray, frames: Int)
}

/** RBJ biquad, per channel. */
internal class Biquad(private val b0: Double, private val b1: Double, private val b2: Double, private val a1: Double, private val a2: Double) {
    private var x1 = 0.0
    private var x2 = 0.0
    private var y1 = 0.0
    private var y2 = 0.0

    fun step(x: Double): Double {
        val y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1
        x1 = x
        y2 = y1
        y1 = y
        return y
    }

    companion object {
        private fun norm(b0: Double, b1: Double, b2: Double, a0: Double, a1: Double, a2: Double) =
            Biquad(b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0)

        fun shelf(low: Boolean, sampleRate: Int, freq: Double, gainDb: Double): Biquad {
            val a = 10.0.pow(gainDb / 40)
            val w = 2 * PI * freq / sampleRate
            val cw = cos(w)
            val alpha = sin(w) / 2 * sqrt(2.0)
            val s = 2 * sqrt(a) * alpha
            return if (low) {
                norm(
                    a * ((a + 1) - (a - 1) * cw + s), 2 * a * ((a - 1) - (a + 1) * cw), a * ((a + 1) - (a - 1) * cw - s),
                    (a + 1) + (a - 1) * cw + s, -2 * ((a - 1) + (a + 1) * cw), (a + 1) + (a - 1) * cw - s,
                )
            } else {
                norm(
                    a * ((a + 1) + (a - 1) * cw + s), -2 * a * ((a - 1) + (a + 1) * cw), a * ((a + 1) + (a - 1) * cw - s),
                    (a + 1) - (a - 1) * cw + s, 2 * ((a - 1) - (a + 1) * cw), (a + 1) - (a - 1) * cw - s,
                )
            }
        }

        fun pass(high: Boolean, sampleRate: Int, freq: Double, q: Double = 0.707): Biquad {
            val w = 2 * PI * freq / sampleRate
            val cw = cos(w)
            val alpha = sin(w) / (2 * q)
            return if (high) {
                norm((1 + cw) / 2, -(1 + cw), (1 + cw) / 2, 1 + alpha, -2 * cw, 1 - alpha)
            } else {
                norm((1 - cw) / 2, 1 - cw, (1 - cw) / 2, 1 + alpha, -2 * cw, 1 - alpha)
            }
        }
    }
}

internal class ShelfEqProcessor(private val lowShelf: Boolean, private val freq: Double, private val gainDb: Double) : FloatPcmProcessor() {
    private var filters = emptyArray<Biquad>()

    override fun isActive() = super.isActive() && gainDb != 0.0

    override fun prepare() {
        filters = Array(channels) { Biquad.shelf(lowShelf, sampleRate, freq, gainDb) }
    }

    override fun process(samples: FloatArray, frames: Int) {
        for (f in 0 until frames) for (c in 0 until channels) {
            val i = f * channels + c
            samples[i] = filters[c].step(samples[i].toDouble()).toFloat()
        }
    }
}

internal class TelephoneProcessor : FloatPcmProcessor() {
    private var high = emptyArray<Biquad>()
    private var low = emptyArray<Biquad>()

    override fun prepare() {
        high = Array(channels) { Biquad.pass(true, sampleRate, 300.0) }
        low = Array(channels) { Biquad.pass(false, sampleRate, 3400.0) }
    }

    override fun process(samples: FloatArray, frames: Int) {
        for (f in 0 until frames) for (c in 0 until channels) {
            val i = f * channels + c
            samples[i] = (low[c].step(high[c].step(samples[i].toDouble())) * 1.6).toFloat()
        }
    }
}

/** Ring modulation at a low carrier gives the classic metallic voice. */
internal class RobotProcessor : FloatPcmProcessor() {
    private var phase = 0.0

    override fun prepare() {
        phase = 0.0
    }

    override fun process(samples: FloatArray, frames: Int) {
        val step = 2 * PI * 60.0 / sampleRate
        for (f in 0 until frames) {
            val m = sin(phase).toFloat()
            phase += step
            for (c in 0 until channels) samples[f * channels + c] *= m * 1.4f
        }
        if (phase > 2 * PI) phase %= 2 * PI
    }
}

internal class EchoProcessor(private val delayMs: Double, private val feedback: Double, private val mix: Double) : FloatPcmProcessor() {
    private var line = FloatArray(0)
    private var pos = 0

    override fun prepare() {
        line = FloatArray(((delayMs / 1000 * sampleRate).roundToInt().coerceAtLeast(1)) * channels)
        pos = 0
    }

    override fun process(samples: FloatArray, frames: Int) {
        for (i in 0 until frames * channels) {
            val delayed = line[pos]
            val dry = samples[i]
            line[pos] = (dry + delayed * feedback).toFloat()
            samples[i] = (dry + delayed * mix).toFloat()
            pos = (pos + 1) % line.size
        }
    }
}

/** Schroeder reverb: four parallel combs into two series all-passes, per channel. */
internal class ReverbProcessor(private val mix: Double, private val room: Double) : FloatPcmProcessor() {
    private class Comb(size: Int, val feedback: Double) {
        val buf = FloatArray(size)
        var i = 0
        fun step(x: Float): Float {
            val y = buf[i]
            buf[i] = (x + y * feedback).toFloat()
            i = (i + 1) % buf.size
            return y
        }
    }

    private class AllPass(size: Int) {
        val buf = FloatArray(size)
        var i = 0
        fun step(x: Float): Float {
            val b = buf[i]
            val y = -x + b
            buf[i] = (x + b * 0.5f)
            i = (i + 1) % buf.size
            return y
        }
    }

    private var combs = emptyArray<Array<Comb>>()
    private var allPasses = emptyArray<Array<AllPass>>()

    override fun prepare() {
        val k = sampleRate / 44100.0
        val fb = 0.7 + 0.28 * room.coerceIn(0.0, 1.0)
        combs = Array(channels) { ch ->
            arrayOf(1116, 1188, 1277, 1356).map { Comb(((it + ch * 23) * k).roundToInt(), fb) }.toTypedArray()
        }
        allPasses = Array(channels) { ch ->
            arrayOf(556, 441).map { AllPass(((it + ch * 23) * k).roundToInt()) }.toTypedArray()
        }
    }

    override fun process(samples: FloatArray, frames: Int) {
        val wet = mix.coerceIn(0.0, 1.0).toFloat()
        for (f in 0 until frames) for (c in 0 until channels) {
            val i = f * channels + c
            val x = samples[i]
            var y = 0f
            for (comb in combs[c]) y += comb.step(x * 0.25f)
            for (ap in allPasses[c]) y = ap.step(y)
            samples[i] = x * (1 - wet * 0.5f) + y * wet
        }
    }
}
