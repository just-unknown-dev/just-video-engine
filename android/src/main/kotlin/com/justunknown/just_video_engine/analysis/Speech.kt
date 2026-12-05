package com.justunknown.just_video_engine.analysis

import android.content.Context
import android.content.Intent
import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.util.Log
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Locale
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/** Decodes an audio track to 16 kHz mono 16-bit PCM (what recognisers want). */
internal object AudioPcm {
    const val RATE = 16_000

    fun decodeMono16k(context: Context, uri: String, startUs: Long, endUs: Long, job: AnalysisJob?): ShortArray {
        val extractor = MediaExtractor()
        extractor.setDataSource(context, Uri.parse(uri), null)
        val track = (0 until extractor.trackCount).firstOrNull {
            extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
        } ?: run {
            extractor.release()
            error("This clip has no sound to transcribe")
        }
        extractor.selectTrack(track)
        val format = extractor.getTrackFormat(track)
        var sampleRate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
        var channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
        val codec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
        val out = ShortBuilder()
        // Resampler state: position of the next output sample in input samples.
        var nextInput = 0.0
        var inputIndex = 0L
        var previous = 0f
        // Decoded bytes that didn't complete a frame wait for the next buffer.
        var carry = ByteArray(0)
        var float = false
        var firstPtsUs = -1L
        var framesSeen = 0L
        try {
            codec.configure(format, null, null, 0)
            codec.start()
            extractor.seekTo(startUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
            val info = MediaCodec.BufferInfo()
            var inputDone = false
            val span = max(1L, endUs - startUs).toDouble()
            loop@ while (true) {
                job?.checkCancelled()
                if (!inputDone) {
                    val i = codec.dequeueInputBuffer(5_000)
                    if (i >= 0) {
                        val size = extractor.readSampleData(codec.getInputBuffer(i)!!, 0)
                        if (size < 0 || extractor.sampleTime > endUs) {
                            codec.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            codec.queueInputBuffer(i, 0, size, extractor.sampleTime, 0)
                            extractor.advance()
                        }
                    }
                }
                val o = codec.dequeueOutputBuffer(info, 5_000)
                when {
                    o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        val f = codec.outputFormat
                        sampleRate = f.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                        channels = f.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                        float = f.containsKey(MediaFormat.KEY_PCM_ENCODING) &&
                            f.getInteger(MediaFormat.KEY_PCM_ENCODING) == AudioFormat.ENCODING_PCM_FLOAT
                    }
                    o >= 0 -> {
                        val eos = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
                        if (info.size > 0) {
                            if (firstPtsUs < 0) firstPtsUs = info.presentationTimeUs
                            val buffer = codec.getOutputBuffer(o)!!
                            buffer.position(info.offset)
                            buffer.limit(info.offset + info.size)
                            val bytes = ByteArray(carry.size + info.size)
                            System.arraycopy(carry, 0, bytes, 0, carry.size)
                            buffer.get(bytes, carry.size, info.size)
                            val sampleBytes = if (float) 4 else 2
                            val frameBytes = sampleBytes * channels
                            val frames = bytes.size / frameBytes
                            carry = bytes.copyOfRange(frames * frameBytes, bytes.size)
                            val data = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
                            val step = sampleRate.toDouble() / RATE
                            for (f in 0 until frames) {
                                val timeUs = firstPtsUs + framesSeen * 1_000_000L / sampleRate
                                framesSeen++
                                var sum = 0f
                                for (c in 0 until channels) {
                                    val at = (f * channels + c) * sampleBytes
                                    sum += if (float) data.getFloat(at) * 32768f else data.getShort(at).toFloat()
                                }
                                val sample = sum / channels
                                if (timeUs < startUs || timeUs >= endUs) continue
                                // Linear interpolation onto the 16 kHz grid.
                                while (nextInput <= inputIndex) {
                                    val t = (nextInput - (inputIndex - 1)).toFloat()
                                    out.add((previous + (sample - previous) * t).toInt().coerceIn(-32768, 32767).toShort())
                                    nextInput += step
                                }
                                previous = sample
                                inputIndex++
                            }
                            job?.progress(0.3 * ((info.presentationTimeUs - startUs) / span).coerceIn(0.0, 1.0))
                        }
                        codec.releaseOutputBuffer(o, false)
                        if (eos) break@loop
                    }
                }
            }
        } finally {
            runCatching { codec.stop() }
            runCatching { codec.release() }
            extractor.release()
        }
        return out.toArray()
    }

    private class ShortBuilder {
        private var data = ShortArray(1 shl 16)
        private var size = 0
        fun add(v: Short) {
            if (size == data.size) data = data.copyOf(size * 2)
            data[size++] = v
        }
        fun toArray(): ShortArray = data.copyOf(size)
    }
}

/** Energy-based voice activity: phrases of speech separated by pauses. */
internal object Phrases {
    /** (start, end) sample ranges of speech in [pcm] at [rate] Hz. */
    fun find(pcm: ShortArray, rate: Int): List<Pair<Int, Int>> {
        val frame = rate * 30 / 1000
        val count = pcm.size / frame
        if (count == 0) return emptyList()
        val db = DoubleArray(count) { i ->
            var sum = 0.0
            for (k in i * frame until (i + 1) * frame) sum += pcm[k].toDouble() * pcm[k]
            20 * log10(max(1e-9, sqrt(sum / frame) / 32768))
        }
        val sorted = db.sorted()
        val noise = sorted[(count * 0.1).toInt().coerceAtMost(count - 1)]
        val threshold = max(noise + 10, -50.0)
        val speech = BooleanArray(count) { db[it] > threshold }

        val raw = mutableListOf<Pair<Int, Int>>()
        var i = 0
        while (i < count) {
            if (!speech[i]) {
                i++
                continue
            }
            var j = i
            var gap = 0
            var lastSpeech = i
            while (j < count && gap < 14) { // close gaps shorter than ~0.4 s
                if (speech[j]) {
                    gap = 0
                    lastSpeech = j
                } else {
                    gap++
                }
                j++
            }
            raw += i to lastSpeech + 1
            i = lastSpeech + 1
        }
        // Pad, drop blips, split anything longer than ~12 s at its quietest frame.
        val out = mutableListOf<Pair<Int, Int>>()
        for ((a, b) in raw) {
            if (b - a < 10) continue
            var start = max(0, a - 5)
            val end = min(count, b + 5)
            while (end - start > 400) {
                val from = start + 260
                val to = min(end, start + 400)
                var split = from
                for (k in from until to) if (db[k] < db[split]) split = k
                out += start * frame to split * frame
                start = split
            }
            out += start * frame to end * frame
        }
        return out
    }
}

/**
 * Captions with Android's speech recogniser, fed audio through a pipe
 * (Android 13+).
 *
 * On-device first: the dedicated on-device recogniser, then the default
 * recogniser kept offline, and only if neither can serve the language, the
 * default recogniser online (asking the device to fetch the offline pack for
 * next time). The result says whether everything stayed on the device.
 */
internal class Transcriber(private val context: Context) {
    private val main = Handler(Looper.getMainLooper())

    private enum class Mode { ON_DEVICE, OFFLINE, ONLINE }

    /** What one recognition attempt produced. */
    private sealed interface Outcome {
        data class Text(val text: String) : Outcome
        data class ServiceFailure(val code: Int?) : Outcome
        data object LanguageUnavailable : Outcome
    }

    fun transcribe(job: AnalysisJob, uri: String, startUs: Long, endUs: Long, language: String?): Map<String, Any?> {
        check(Build.VERSION.SDK_INT >= 33) { "Auto captions need Android 13 or newer" }
        val hasOnDevice = SpeechRecognizer.isOnDeviceRecognitionAvailable(context)
        val hasDefault = SpeechRecognizer.isRecognitionAvailable(context)
        check(hasOnDevice || hasDefault) { "This device has no speech recognition service" }
        var mode = if (hasOnDevice) Mode.ON_DEVICE else Mode.OFFLINE
        val tag = language ?: Locale.getDefault().toLanguageTag()
        var missingPack: Mode? = null

        val pcm = AudioPcm.decodeMono16k(context, uri, startUs, endUs, job)
        val phrases = Phrases.find(pcm, AudioPcm.RATE)
        Log.d(TAG, "${pcm.size / AudioPcm.RATE} s of audio, ${phrases.size} phrases")
        val segments = mutableListOf<Map<String, Any?>>()
        phrases.forEachIndexed { index, (a, b) ->
            job.checkCancelled()
            var text: String? = null
            var retries = 0
            while (text == null) {
                val outcome = recognize(pcm, a, b, tag, mode)
                Log.d(TAG, "Phrase ${index + 1}/${phrases.size} in $mode: $outcome")
                when (outcome) {
                    is Outcome.Text -> text = outcome.text.trim()
                    is Outcome.ServiceFailure -> {
                        // Give a service that is still closing the last session a moment.
                        Thread.sleep(700)
                        if (retries++ < 1 && mode != Mode.ON_DEVICE) continue
                        retries = 0
                        mode = when {
                            mode == Mode.ON_DEVICE && hasDefault -> Mode.OFFLINE
                            mode == Mode.OFFLINE -> Mode.ONLINE
                            else -> error("Speech recognition isn't working on this device (${outcome.code ?: "no answer"})")
                        }
                    }
                    Outcome.LanguageUnavailable -> {
                        if (missingPack == null) missingPack = mode
                        Thread.sleep(500)
                        retries = 0
                        mode = when {
                            mode == Mode.ON_DEVICE && hasDefault -> Mode.OFFLINE
                            mode == Mode.OFFLINE -> Mode.ONLINE
                            else -> error("Speech recognition for ${Locale.forLanguageTag(tag).displayName} isn't available on this device")
                        }
                    }
                }
            }
            if (text.isNotEmpty()) {
                segments += mapOf(
                    "startUs" to startUs + a * 1_000_000L / AudioPcm.RATE,
                    "endUs" to startUs + b * 1_000_000L / AudioPcm.RATE,
                    "text" to text,
                )
            }
            job.progress(0.3 + 0.7 * (index + 1) / phrases.size)
        }
        // Next time this language can stay on the device.
        missingPack?.let { requestLanguagePack(tag, it) }
        return mapOf("segments" to segments, "onDevice" to (mode != Mode.ONLINE))
    }

    private fun createRecognizer(mode: Mode): SpeechRecognizer =
        if (mode == Mode.ON_DEVICE) SpeechRecognizer.createOnDeviceSpeechRecognizer(context) else SpeechRecognizer.createSpeechRecognizer(context)

    /** Asks the recogniser to fetch the offline pack for [tag] (best effort). */
    private fun requestLanguagePack(tag: String, mode: Mode) {
        if (Build.VERSION.SDK_INT < 33) return
        main.post {
            runCatching {
                val r = createRecognizer(mode)
                r.triggerModelDownload(Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).putExtra(RecognizerIntent.EXTRA_LANGUAGE, tag))
                r.destroy()
            }.onFailure { Log.w(TAG, "Could not request the $tag speech pack", it) }
        }
    }

    private fun recognize(pcm: ShortArray, from: Int, to: Int, tag: String, mode: Mode): Outcome {
        val pipe = ParcelFileDescriptor.createPipe()
        val done = CountDownLatch(1)
        var text = ""
        var latestPartial = ""
        var error: Int? = null
        var recognizer: SpeechRecognizer? = null
        main.post {
            val r = runCatching { createRecognizer(mode) }.getOrNull()
            if (r == null) {
                error = SpeechRecognizer.ERROR_CLIENT
                done.countDown()
                return@post
            }
            recognizer = r
            r.setRecognitionListener(object : RecognitionListener {
                override fun onResults(results: Bundle?) {
                    // Some services deliver the final text only as a (final) partial result.
                    text = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()
                        ?.takeIf { it.isNotBlank() } ?: latestPartial
                    done.countDown()
                }

                override fun onError(code: Int) {
                    error = code
                    done.countDown()
                }

                override fun onReadyForSpeech(params: Bundle?) {}
                override fun onBeginningOfSpeech() {}
                override fun onRmsChanged(rmsdB: Float) {}
                override fun onBufferReceived(buffer: ByteArray?) {}
                override fun onEndOfSpeech() {}
                override fun onPartialResults(partialResults: Bundle?) {
                    partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()
                        ?.takeIf { it.isNotBlank() }?.let { latestPartial = it }
                }
                override fun onEvent(eventType: Int, params: Bundle?) {}
            })
            val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                putExtra(RecognizerIntent.EXTRA_LANGUAGE, tag)
                putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, mode != Mode.ONLINE)
                putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
                putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE, pipe[0])
                putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_CHANNEL_COUNT, 1)
                putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_ENCODING, AudioFormat.ENCODING_PCM_16BIT)
                putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_SAMPLING_RATE, AudioPcm.RATE)
            }
            r.startListening(intent)
        }
        // Written on its own thread: if the recogniser never reads, the write
        // blocks until the pipe is closed below.
        val writer = Thread({
            try {
                ParcelFileDescriptor.AutoCloseOutputStream(pipe[1]).use { stream ->
                    val bytes = ByteBuffer.allocate((to - from + AudioPcm.RATE / 2) * 2).order(ByteOrder.LITTLE_ENDIAN)
                    for (k in from until to) bytes.putShort(pcm[k])
                    // Half a second of silence lets the recogniser finish the phrase.
                    repeat(AudioPcm.RATE / 2) { bytes.putShort(0) }
                    stream.write(bytes.array())
                }
            } catch (e: Exception) {
                Log.d(TAG, "Recogniser input closed: ${e.message}")
            }
        }, "jve-recognizer-input").apply { start() }
        // A working recogniser answers soon after the audio ends.
        val seconds = 12L + (to - from) / AudioPcm.RATE
        val finished = done.await(seconds, TimeUnit.SECONDS)
        main.post { recognizer?.destroy() }
        runCatching { pipe[1].close() }
        runCatching { pipe[0].close() }
        writer.join(2000)
        if (!finished) return Outcome.ServiceFailure(null)
        return when (error) {
            null, SpeechRecognizer.ERROR_NO_MATCH, SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> Outcome.Text(text)
            SpeechRecognizer.ERROR_LANGUAGE_UNAVAILABLE, SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED -> Outcome.LanguageUnavailable
            SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> error("The speech service needs the microphone permission")
            // Network, server, binding, busy…: the service itself failed.
            else -> Outcome.ServiceFailure(error)
        }
    }

    companion object {
        private const val TAG = "JveTranscriber"
    }
}

/** On-device text-to-speech into WAV files. */
internal class SpeechSynth(private val context: Context) {
    private var tts: TextToSpeech? = null
    private val ready = CountDownLatch(1)
    private var ok = false

    private fun engine(): TextToSpeech {
        synchronized(this) {
            if (tts == null) {
                tts = TextToSpeech(context) { status ->
                    ok = status == TextToSpeech.SUCCESS
                    ready.countDown()
                }
            }
        }
        check(ready.await(10, TimeUnit.SECONDS) && ok) { "Text-to-speech isn't available on this device" }
        return tts!!
    }

    /** Installed voices, on-device ones first. */
    fun voices(): List<Map<String, Any?>> {
        val engine = engine()
        return engine.voices.orEmpty()
            .sortedWith(compareBy({ it.isNetworkConnectionRequired }, { it.locale.toLanguageTag() }, { it.name }))
            .map {
                mapOf(
                    "id" to it.name,
                    "locale" to it.locale.toLanguageTag(),
                    "language" to it.locale.displayName,
                    "offline" to !it.isNetworkConnectionRequired,
                    "quality" to it.quality,
                )
            }
    }

    fun synthesize(text: String, voice: String?, language: String?, rate: Double, pitch: Double): Map<String, Any?> {
        val engine = engine()
        synchronized(this) {
            val chosen = voice?.let { name -> engine.voices.orEmpty().firstOrNull { it.name == name } }
            if (chosen != null) {
                engine.voice = chosen
            } else if (language != null) {
                engine.language = Locale.forLanguageTag(language)
            }
            engine.setSpeechRate(rate.toFloat().coerceIn(0.25f, 4f))
            engine.setPitch(pitch.toFloat().coerceIn(0.25f, 4f))
            val dir = File(context.filesDir, "jve_tts").apply { mkdirs() }
            val file = File(dir, "tts_${System.currentTimeMillis()}.wav")
            val done = CountDownLatch(1)
            var failed: String? = null
            val id = "jve-${file.name}"
            engine.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                override fun onStart(utteranceId: String?) {}
                override fun onDone(utteranceId: String?) {
                    if (utteranceId == id) done.countDown()
                }

                @Deprecated("Deprecated in Java")
                override fun onError(utteranceId: String?) {
                    failed = "Text-to-speech failed"
                    done.countDown()
                }

                override fun onError(utteranceId: String?, errorCode: Int) {
                    failed = "Text-to-speech failed ($errorCode)"
                    done.countDown()
                }
            })
            check(engine.synthesizeToFile(text, Bundle(), file, id) == TextToSpeech.SUCCESS) { "Text-to-speech failed" }
            check(done.await(60, TimeUnit.SECONDS)) { "Text-to-speech timed out" }
            failed?.let { error(it) }
            val r = MediaMetadataRetriever()
            val durationUs = try {
                r.setDataSource(file.absolutePath)
                (r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L) * 1000
            } finally {
                r.release()
            }
            return mapOf("uri" to Uri.fromFile(file).toString(), "durationUs" to durationUs)
        }
    }

    fun release() {
        tts?.shutdown()
        tts = null
    }
}
