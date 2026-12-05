@file:androidx.annotation.OptIn(markerClass = [androidx.media3.common.util.UnstableApi::class])

package com.justunknown.just_video_engine

import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * On-device noise reduction without a model: short-time spectral gating.
 *
 * Each channel is analysed in 50%-overlapping windows (√Hann in and out, so
 * the overlap-add reconstructs exactly). A per-bin noise floor follows the
 * minimum of the smoothed power spectrum (it drops instantly and rises
 * slowly, so steady hiss and hum are learnt while speech is not), and each bin
 * is scaled by an over-subtracting Wiener-style gain that is smoothed over
 * time to avoid "musical" artefacts. Output is delayed by one window.
 *
 * [amount] 0..1: 0 leaves audio untouched, 1 removes as much as possible.
 */
internal class DenoiseProcessor(private val amount: Double) : FloatPcmProcessor() {
    private val n = 1024
    private val hop = n / 2
    private val bins = n / 2 + 1
    private val window = FloatArray(n) { sqrt(0.5 - 0.5 * cos(2 * PI * it / n)).toFloat() }
    private val fft = Fft(n)

    private class Channel(n: Int, bins: Int) {
        /** Circular: [write] is the next slot, which also holds the oldest sample. */
        val input = FloatArray(n)
        var write = 0
        val overlap = FloatArray(n)
        val ready = FloatArray(n / 2)
        var filled = 0
        var readIndex = 0
        val smoothed = FloatArray(bins)
        val noise = FloatArray(bins)
        val gain = FloatArray(bins) { 1f }
        var frames = 0
    }

    private companion object {
        const val NOISE_BIAS = 3f
    }

    private var state = emptyArray<Channel>()
    private val re = FloatArray(n)
    private val im = FloatArray(n)

    override fun prepare() {
        state = Array(channels) { Channel(n, bins) }
    }

    override fun process(samples: FloatArray, frames: Int) {
        if (amount <= 0.0) return
        for (f in 0 until frames) {
            for (c in 0 until channels) {
                val ch = state[c]
                val i = f * channels + c
                ch.input[ch.write] = samples[i]
                ch.write = (ch.write + 1) % n
                samples[i] = ch.ready[ch.readIndex]
                ch.readIndex++
                if (++ch.filled == hop) {
                    analyse(ch)
                    ch.filled = 0
                    ch.readIndex = 0
                }
            }
        }
    }

    private fun analyse(ch: Channel) {
        for (k in 0 until n) {
            re[k] = ch.input[(ch.write + k) % n] * window[k]
            im[k] = 0f
        }
        fft.transform(re, im, inverse = false)

        val strength = amount.coerceIn(0.0, 1.0).toFloat()
        val floor = 1f - 0.92f * strength
        val overSubtract = 1.5f + strength
        val first = ch.frames == 0
        ch.frames++
        for (k in 0 until bins) {
            val power = re[k] * re[k] + im[k] * im[k]
            val s = if (first) power else 0.75f * ch.smoothed[k] + 0.25f * power
            ch.smoothed[k] = s
            // Minimum tracking: falls immediately, rises ~2 dB per second.
            ch.noise[k] = if (first) s else minOf(s, ch.noise[k] * 1.0025f + 1e-12f)
            // The minimum of the smoothed spectrum underestimates the mean
            // noise power (about threefold for white noise): compensate.
            val snrGain = if (power <= 1e-12f) 1f else 1f - overSubtract * NOISE_BIAS * ch.noise[k] / power
            val target = max(floor, snrGain)
            // Fast attack upwards keeps speech onsets crisp.
            val g = if (target > ch.gain[k]) 0.3f * ch.gain[k] + 0.7f * target else 0.7f * ch.gain[k] + 0.3f * target
            ch.gain[k] = g
            re[k] *= g
            im[k] *= g
            if (k in 1 until n / 2) {
                re[n - k] *= g
                im[n - k] *= g
            }
        }
        fft.transform(re, im, inverse = true)

        // Overlap-add; the first half is complete and becomes the next output.
        for (k in 0 until n) ch.overlap[k] += re[k] * window[k]
        System.arraycopy(ch.overlap, 0, ch.ready, 0, hop)
        System.arraycopy(ch.overlap, hop, ch.overlap, 0, hop)
        java.util.Arrays.fill(ch.overlap, hop, n, 0f)
    }
}

/** In-place iterative radix-2 complex FFT of a fixed power-of-two size. */
internal class Fft(private val n: Int) {
    private val cosTable = FloatArray(n / 2) { cos(2 * PI * it / n).toFloat() }
    private val sinTable = FloatArray(n / 2) { sin(2 * PI * it / n).toFloat() }
    private val reversed = IntArray(n)

    init {
        require(n > 1 && n and (n - 1) == 0) { "FFT size must be a power of two" }
        val bits = Integer.numberOfTrailingZeros(n)
        for (i in 0 until n) reversed[i] = Integer.reverse(i) ushr (32 - bits)
    }

    /** Forward (or inverse, scaled by 1/n) transform of [re] + i·[im]. */
    fun transform(re: FloatArray, im: FloatArray, inverse: Boolean) {
        for (i in 0 until n) {
            val j = reversed[i]
            if (j > i) {
                val tr = re[i]; re[i] = re[j]; re[j] = tr
                val ti = im[i]; im[i] = im[j]; im[j] = ti
            }
        }
        val sign = if (inverse) 1f else -1f
        var size = 2
        while (size <= n) {
            val half = size / 2
            val step = n / size
            var start = 0
            while (start < n) {
                var t = 0
                for (k in start until start + half) {
                    val wr = cosTable[t]
                    val wi = sign * sinTable[t]
                    val l = k + half
                    val xr = re[l] * wr - im[l] * wi
                    val xi = re[l] * wi + im[l] * wr
                    re[l] = re[k] - xr
                    im[l] = im[k] - xi
                    re[k] += xr
                    im[k] += xi
                    t += step
                }
                start += size
            }
            size *= 2
        }
        if (inverse) {
            val s = 1f / n
            for (i in 0 until n) {
                re[i] *= s
                im[i] *= s
            }
        }
    }
}
