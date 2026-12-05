package com.justunknown.just_video_engine

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.justunknown.just_video_engine.analysis.AnalysisJob
import com.justunknown.just_video_engine.analysis.FrameReader
import com.justunknown.just_video_engine.analysis.MlVision
import com.justunknown.just_video_engine.analysis.RegionTracker
import com.justunknown.just_video_engine.analysis.SceneDetector
import com.justunknown.just_video_engine.analysis.SpeechSynth
import com.justunknown.just_video_engine.analysis.Transcriber
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import io.flutter.view.TextureRegistry
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * Method channel `just_video_engine` + event channel `just_video_engine/events`.
 *
 * Media work (probe, thumbnails, gallery copies) runs on a small pool; players
 * and transformers live on the main looper as Media3 requires.
 */
class JustVideoEnginePlugin :
    FlutterPlugin,
    ActivityAware,
    MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler,
    PluginRegistry.RequestPermissionsResultListener {
    private lateinit var context: Context
    private lateinit var textures: TextureRegistry
    private lateinit var channel: MethodChannel
    private lateinit var events: EventChannel
    private lateinit var tools: MediaTools
    private lateinit var files: FileTransfer
    private lateinit var waveforms: WaveformExtractor
    private lateinit var recorder: VoiceRecorder
    private var pendingPermission: ((Boolean) -> Unit)? = null
    private lateinit var workers: ExecutorService
    private val main = Handler(Looper.getMainLooper())
    private val picker = MediaPicker()
    private var activityBinding: ActivityPluginBinding? = null
    private var sink: EventChannel.EventSink? = null

    private val previews = mutableMapOf<Int, PreviewSession>()
    private val exports = mutableMapOf<Int, ExportJob>()
    private val reverses = mutableMapOf<Int, ReverseJob>()
    private val proxies = mutableMapOf<Int, ProxyJob>()
    private val analyses = mutableMapOf<Int, AnalysisJob>()
    private val transcriber by lazy { Transcriber(context) }
    private val speech by lazy { SpeechSynth(context) }
    private var nextId = 1

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        textures = binding.textureRegistry
        tools = MediaTools(context)
        files = FileTransfer(context)
        waveforms = WaveformExtractor(context)
        recorder = VoiceRecorder(context)
        workers = Executors.newFixedThreadPool(3)
        channel = MethodChannel(binding.binaryMessenger, "just_video_engine")
        channel.setMethodCallHandler(this)
        events = EventChannel(binding.binaryMessenger, "just_video_engine/events")
        events.setStreamHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        events.setStreamHandler(null)
        previews.values.forEach { it.dispose() }
        previews.clear()
        exports.values.toList().forEach { it.cancel() }
        analyses.values.toList().forEach { it.cancel() }
        exports.clear()
        tools.release()
        recorder.cancel()
        workers.shutdown()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        picker.attach(binding.activity)
        binding.addActivityResultListener(picker)
        binding.addRequestPermissionsResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)

    override fun onDetachedFromActivity() {
        activityBinding?.removeActivityResultListener(picker)
        activityBinding?.removeRequestPermissionsResultListener(this)
        activityBinding = null
        picker.attach(null)
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    private fun emit(event: Map<String, Any?>) {
        if (Looper.myLooper() == Looper.getMainLooper()) sink?.success(event) else main.post { sink?.success(event) }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "pickMedia" -> picker.pick(
                    video = call.argument<Boolean>("video") ?: true,
                    image = call.argument<Boolean>("image") ?: true,
                    audio = call.argument<Boolean>("audio") ?: false,
                    multiple = call.argument<Boolean>("multiple") ?: true,
                ) { uris -> result.success(uris?.map { it.toString() }) }

                "importFile" -> picker.pickDocument { uri ->
                    if (uri == null) {
                        result.success(null)
                    } else {
                        val directory = call.argument<String>("directory") ?: "imports"
                        val extensions = call.argument<List<String>>("extensions").orEmpty()
                        background(result) { tools.importFile(uri, directory, extensions) }
                    }
                }

                "hdrExportSupported" -> background(result) { tools.hdrExportSupported() }

                "analysis.scenes" -> analysis("scenes", call, result) { job, uri, start, end ->
                    val detector = SceneDetector(call.argument<Double>("sensitivity") ?: 0.5)
                    FrameReader.read(context, uri, start, end, call.argument<Double>("fps") ?: 6.0, 160, false, job) { detector.add(it) }
                    detector.cuts
                }

                "analysis.faces" -> analysis("faces", call, result) { job, uri, start, end ->
                    MlVision.faces(context, job, uri, start, end, call.argument<Double>("fps") ?: 4.0)
                }

                "analysis.track" -> analysis("track", call, result) { job, uri, start, end ->
                    val x = call.argument<Double>("x")!!
                    val y = call.argument<Double>("y")!!
                    val w = call.argument<Double>("w")!!
                    val h = call.argument<Double>("h")!!
                    var tracker: RegionTracker? = null
                    val samples = mutableListOf<Map<String, Any?>>()
                    FrameReader.read(context, uri, start, end, call.argument<Double>("fps") ?: 15.0, 320, false, job) { frame ->
                        val t = tracker
                        if (t == null) {
                            tracker = RegionTracker(frame, x, y, w, h)
                            samples += mapOf("timeUs" to frame.timeUs, "x" to x, "y" to y, "confidence" to 1.0)
                        } else {
                            val (cx, cy, confidence) = t.track(frame)
                            samples += mapOf("timeUs" to frame.timeUs, "x" to cx, "y" to cy, "confidence" to confidence)
                        }
                    }
                    samples
                }

                "analysis.matte" -> analysis("matte", call, result) { job, uri, start, end ->
                    MlVision.buildMatte(
                        context, job, uri, start, end,
                        call.argument<Double>("fps") ?: 15.0,
                        call.argument<Int>("maxSide") ?: 384,
                    )
                }

                "analysis.captions" -> analysis("captions", call, result) { job, uri, start, end ->
                    transcriber.transcribe(job, uri, start, end, call.argument<String>("language"))
                }

                "permissions.microphone" -> withMicrophone { granted -> result.success(granted) }

                "analysis.cancel" -> {
                    analyses[call.argument<Int>("jobId")]?.cancel()
                    result.success(null)
                }

                "tts.voices" -> background(result) { speech.voices() }

                "tts.speak" -> background(result) {
                    speech.synthesize(
                        call.argument<String>("text")!!,
                        call.argument<String>("voice"),
                        call.argument<String>("language"),
                        call.argument<Double>("rate") ?: 1.0,
                        call.argument<Double>("pitch") ?: 1.0,
                    )
                }

                "probe" -> background(result) { tools.probe(call.argument<String>("uri")!!) }

                "thumbnail" -> background(result) {
                    tools.thumbnail(
                        call.argument<String>("uri")!!,
                        call.argument<Number>("timeUs")!!.toLong(),
                        call.argument<Int>("maxSize") ?: 160,
                    )
                }

                "copyToFile" -> background(result) {
                    files.copyToFile(call.argument<String>("uri")!!, call.argument<String>("path")!!)
                }

                "saveToDownloads" -> background(result) {
                    files.saveToDownloads(
                        call.argument<String>("path")!!,
                        call.argument<String>("displayName")!!,
                        call.argument<String>("mimeType") ?: "application/octet-stream",
                    )
                }

                "shareFile" -> try {
                    files.share(
                        activityBinding?.activity,
                        call.argument<String>("path")!!,
                        call.argument<String>("mimeType") ?: "application/octet-stream",
                        call.argument<String>("title"),
                    )
                    result.success(null)
                } catch (e: Exception) {
                    result.error("engine_error", e.message ?: e.toString(), null)
                }

                "saveToGallery" -> background(result) {
                    tools.saveToGallery(call.argument<String>("path")!!, call.argument<String>("displayName") ?: "export")
                }

                "preview.create" -> {
                    val id = nextId++
                    val session = PreviewSession(id, context, textures, ::emit)
                    previews[id] = session
                    result.success(mapOf("sessionId" to id, "textureId" to session.textureId))
                }

                "preview.setPlan" -> withPreview(call, result) {
                    it.setPlan(Plan.parse(call.argument<String>("plan")!!), call.argument<Number>("positionUs")?.toLong())
                }

                "preview.updateLive" -> withPreview(call, result) {
                    it.updateLive(Plan.parse(call.argument<String>("plan")!!))
                }

                "extractFrame" -> background(result) {
                    tools.extractFrame(
                        call.argument<String>("uri")!!,
                        call.argument<Number>("timeUs")!!.toLong(),
                        call.argument<Int>("maxSide") ?: 1920,
                    )
                }

                "reverse.start" -> {
                    val id = nextId++
                    val job = ReverseJob(
                        id,
                        context,
                        call.argument<String>("uri")!!,
                        call.argument<Number>("startUs")!!.toLong(),
                        call.argument<Number>("endUs")!!.toLong(),
                        call.argument<Int>("frameRate") ?: 30,
                        call.argument<Int>("maxShortSide") ?: 1080,
                        ::emit,
                    ) { reverses.remove(it.id) }
                    reverses[id] = job
                    job.start()
                    result.success(id)
                }

                "proxy.start" -> {
                    val id = nextId++
                    val job = ProxyJob(
                        id,
                        context,
                        call.argument<String>("uri")!!,
                        call.argument<Int>("shortSide") ?: 540,
                        ::emit,
                    ) { proxies.remove(it.id) }
                    proxies[id] = job
                    job.start()
                    result.success(id)
                }

                "proxy.cancel" -> {
                    proxies[call.argument<Int>("jobId")]?.cancel()
                    result.success(null)
                }

                "reverse.cancel" -> {
                    reverses[call.argument<Int>("jobId")]?.cancel()
                    result.success(null)
                }

                "waveform" -> background(result) {
                    waveforms.peaks(call.argument<String>("uri")!!, call.argument<Int>("peaksPerSecond") ?: 50)
                }

                "voice.start" -> withMicrophone { granted ->
                    if (!granted) {
                        result.error("permission_denied", "Microphone permission is needed to record", null)
                    } else {
                        try {
                            recorder.start()
                            result.success(null)
                        } catch (e: Exception) {
                            result.error("engine_error", e.message ?: e.toString(), null)
                        }
                    }
                }

                "voice.level" -> result.success(recorder.level())
                "voice.stop" -> result.success(recorder.stop())
                "voice.cancel" -> {
                    recorder.cancel()
                    result.success(null)
                }

                "preview.play" -> withPreview(call, result) { it.play() }
                "preview.pause" -> withPreview(call, result) { it.pause() }
                "preview.seek" -> withPreview(call, result) { it.seekTo(call.argument<Number>("positionUs")!!.toLong()) }
                "preview.setScrubbing" -> withPreview(call, result) { it.setScrubbing(call.argument<Boolean>("enabled") ?: false) }
                "preview.dispose" -> {
                    previews.remove(call.argument<Int>("sessionId"))?.dispose()
                    result.success(null)
                }

                "export.start" -> {
                    val id = nextId++
                    val plan = Plan.parse(call.argument<String>("plan")!!)
                    val settings = ExportSettings.fromMap(call.argument<Map<*, *>>("settings")!!)
                    val job = ExportJob(id, context, plan, settings, ::emit) { exports.remove(it.id) }
                    exports[id] = job
                    job.start()
                    result.success(id)
                }

                "export.cancel" -> {
                    exports[call.argument<Int>("jobId")]?.cancel()
                    result.success(null)
                }

                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            Log.e(TAG, "${call.method} failed", e)
            result.error("engine_error", e.message ?: e.toString(), null)
        }
    }

    private fun withMicrophone(onResult: (Boolean) -> Unit) {
        if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
            onResult(true)
            return
        }
        val activity = activityBinding?.activity ?: return onResult(false)
        pendingPermission = onResult
        activity.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), PERMISSION_REQUEST)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray): Boolean {
        if (requestCode != PERMISSION_REQUEST) return false
        val callback = pendingPermission
        pendingPermission = null
        callback?.invoke(grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED)
        return true
    }

    private inline fun withPreview(call: MethodCall, result: MethodChannel.Result, block: (PreviewSession) -> Unit) {
        val session = previews[call.argument<Int>("sessionId")]
        if (session == null) {
            result.error("no_session", "Preview session not found", null)
            return
        }
        block(session)
        result.success(null)
    }

    /** Starts an [AnalysisJob] over `uri` from `startUs` to `endUs`; replies with its id. */
    private fun analysis(
        name: String,
        call: MethodCall,
        result: MethodChannel.Result,
        work: (AnalysisJob, String, Long, Long) -> Any?,
    ) {
        val uri = call.argument<String>("uri")!!
        val start = call.argument<Number>("startUs")!!.toLong()
        val end = call.argument<Number>("endUs")!!.toLong()
        val id = nextId++
        val job = AnalysisJob(id, name, ::emit, { done -> main.post { analyses.remove(done.id) } }) { work(it, uri, start, end) }
        analyses[id] = job
        job.start()
        result.success(id)
    }

    private fun background(result: MethodChannel.Result, work: () -> Any?) {
        workers.execute {
            try {
                val value = work()
                main.post { result.success(value) }
            } catch (e: Exception) {
                Log.w(TAG, "Background call failed", e)
                main.post { result.error("engine_error", e.message ?: e.toString(), null) }
            }
        }
    }

    companion object {
        private const val TAG = "JustVideoEngine"
        private const val PERMISSION_REQUEST = 0x4A57
    }
}
