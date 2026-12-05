package com.justunknown.just_video_engine.analysis

import android.content.Context
import android.util.Log
import com.google.android.gms.common.api.OptionalModuleApi
import com.google.android.gms.common.moduleinstall.ModuleInstall
import com.google.android.gms.common.moduleinstall.ModuleInstallRequest
import com.google.android.gms.tasks.Task
import com.google.android.gms.tasks.Tasks
import com.google.mlkit.common.MlKitException
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.face.FaceDetection
import com.google.mlkit.vision.face.FaceDetectorOptions
import com.google.mlkit.vision.segmentation.subject.SubjectSegmentation
import com.google.mlkit.vision.segmentation.subject.SubjectSegmenterOptions
import java.io.File
import java.util.concurrent.TimeUnit
import kotlin.math.roundToInt

/** ML Kit vision on sampled frames (models come from Google Play services). */
internal object MlVision {
    private const val TAG = "JveMlVision"

    /**
     * The biggest face in frames sampled at [fps]: per sample, its centre and
     * size (0..1 of the frame), or no entry when there is none.
     */
    fun faces(context: Context, job: AnalysisJob, uri: String, startUs: Long, endUs: Long, fps: Double): List<Map<String, Any?>> {
        val detector = FaceDetection.getClient(
            FaceDetectorOptions.Builder()
                .setPerformanceMode(FaceDetectorOptions.PERFORMANCE_MODE_FAST)
                .setMinFaceSize(0.08f)
                .build(),
        )
        try {
            ensureModule(context, detector, job)
            val out = mutableListOf<Map<String, Any?>>()
            FrameReader.read(context, uri, startUs, endUs, fps, 480, withColor = true, job = job) { frame ->
                val faces = await(detector.process(InputImage.fromBitmap(frame.toBitmap(), 0)))
                val face = faces.maxByOrNull { it.boundingBox.width() * it.boundingBox.height() } ?: return@read
                val b = face.boundingBox
                out += mapOf(
                    "timeUs" to frame.timeUs,
                    "x" to b.exactCenterX() / frame.width.toDouble(),
                    "y" to b.exactCenterY() / frame.height.toDouble(),
                    "w" to b.width() / frame.width.toDouble(),
                    "h" to b.height() / frame.height.toDouble(),
                )
            }
            return out
        } finally {
            detector.close()
        }
    }

    /**
     * Separates the subject from the background in every sampled frame and
     * writes the confidence masks to a matte file; returns its `file://` URI.
     */
    fun buildMatte(context: Context, job: AnalysisJob, uri: String, startUs: Long, endUs: Long, fps: Double, maxSide: Int): String {
        val segmenter = SubjectSegmentation.getClient(
            SubjectSegmenterOptions.Builder().enableForegroundConfidenceMask().build(),
        )
        val dir = File(context.filesDir, "jve_mattes").apply { mkdirs() }
        val name = "%08x_%d_%d_%d".format(uri.hashCode(), startUs / 1000, endUs / 1000, fps.roundToInt())
        val file = File(dir, "$name.matte")
        val partial = File(dir, "$name.partial")
        try {
            ensureModule(context, segmenter, job)
            MatteWriter(partial).use { writer ->
                FrameReader.read(context, uri, startUs, endUs, fps, maxSide, withColor = true, job = job) { frame ->
                    val result = await(segmenter.process(InputImage.fromBitmap(frame.toBitmap(), 0)))
                    val confidence = result.foregroundConfidenceMask ?: error("No mask from the segmenter")
                    confidence.rewind()
                    val bytes = ByteArray(frame.width * frame.height)
                    for (i in bytes.indices) bytes[i] = (confidence.get().coerceIn(0f, 1f) * 255f).roundToInt().toByte()
                    writer.add(frame.timeUs, frame.width, frame.height, bytes)
                }
            }
            if (file.exists()) file.delete()
            check(partial.renameTo(file)) { "Could not save the matte" }
            return android.net.Uri.fromFile(file).toString()
        } finally {
            partial.delete()
            segmenter.close()
        }
    }

    private fun <T> await(task: Task<T>): T = Tasks.await(task, 30, TimeUnit.SECONDS)

    /** Makes sure Play services has the detector's model, downloading it if needed. */
    private fun ensureModule(context: Context, api: OptionalModuleApi, job: AnalysisJob) {
        val client = ModuleInstall.getClient(context)
        val available = runCatching { await(client.areModulesAvailable(api)).areModulesAvailable() }.getOrDefault(true)
        if (available) return
        Log.i(TAG, "Downloading the on-device model through Google Play services")
        val request = ModuleInstallRequest.newBuilder().addApi(api).build()
        try {
            await(client.installModules(request))
        } catch (e: Exception) {
            throw MlKitException("The on-device model could not be downloaded: ${e.message}", MlKitException.UNAVAILABLE)
        }
        // Installation finishes in the background; wait for it.
        repeat(120) {
            job.checkCancelled()
            if (runCatching { await(client.areModulesAvailable(api)).areModulesAvailable() }.getOrDefault(false)) return
            Thread.sleep(1000)
        }
        throw MlKitException("The on-device model is still downloading; try again shortly", MlKitException.UNAVAILABLE)
    }
}
