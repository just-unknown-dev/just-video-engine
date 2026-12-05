package com.justunknown.just_video_engine.analysis

import android.os.SystemClock
import android.util.Log

/** Thrown inside analysis work when the job was cancelled. */
internal class CancelledException : RuntimeException("cancelled")

/**
 * A long-running on-device analysis (scene detection, captions, mattes…) on
 * its own thread, reporting progress and a result as `analysis` events.
 */
internal class AnalysisJob(
    val id: Int,
    private val name: String,
    private val emit: (Map<String, Any?>) -> Unit,
    private val onFinished: (AnalysisJob) -> Unit,
    private val work: (AnalysisJob) -> Any?,
) {
    @Volatile var cancelled = false
        private set
    @Volatile private var finished = false
    private var lastProgressAt = 0L
    private val startedAt = SystemClock.elapsedRealtime()

    fun start() {
        Thread({
            try {
                val result = work(this)
                finish("completed", result = result)
            } catch (_: CancelledException) {
                finish("cancelled")
            } catch (e: Throwable) {
                Log.w(TAG, "Analysis $name failed", e)
                finish("failed", error = e.message ?: e.toString())
            }
        }, "jve-$name-$id").start()
        send("running", progress = 0.0)
    }

    fun cancel() {
        cancelled = true
    }

    /** Throws [CancelledException] once cancelled; call between units of work. */
    fun checkCancelled() {
        if (cancelled) throw CancelledException()
    }

    /** Reports 0..1 progress (throttled). */
    fun progress(value: Double) {
        val now = SystemClock.elapsedRealtime()
        if (now - lastProgressAt < 120) return
        lastProgressAt = now
        send("running", progress = value.coerceIn(0.0, 1.0))
    }

    private fun finish(state: String, result: Any? = null, error: String? = null) {
        if (finished) return
        finished = true
        send(state, progress = if (state == "completed") 1.0 else null, result = result, error = error)
        onFinished(this)
    }

    private fun send(state: String, progress: Double? = null, result: Any? = null, error: String? = null) {
        emit(
            mapOf(
                "type" to "analysis",
                "jobId" to id,
                "state" to state,
                "progress" to progress,
                "result" to result,
                "error" to error,
                "elapsedMs" to SystemClock.elapsedRealtime() - startedAt,
            ),
        )
    }

    companion object {
        private const val TAG = "JveAnalysis"
    }
}
