@file:androidx.annotation.OptIn(markerClass = [androidx.media3.common.util.UnstableApi::class])

package com.justunknown.just_video_engine.gl

import android.content.Context
import android.opengl.GLES20
import androidx.media3.common.GlObjectsProvider
import androidx.media3.common.GlTextureInfo
import androidx.media3.common.VideoFrameProcessingException
import androidx.media3.common.util.GlUtil
import androidx.media3.effect.GlEffect
import androidx.media3.effect.GlShaderProgram
import java.util.ArrayDeque
import java.util.concurrent.Executor
import kotlin.math.ceil

/**
 * Re-times frames onto a constant [fps] grid for export: each output tick
 * shows the latest input frame at or before it, so faster sources are thinned
 * and gaps in variable-frame-rate sources are filled.
 *
 * Replaces Media3's frame dropper, which failed in this pipeline. Its input is
 * the compositor's output, whose size never changes.
 */
internal class FrameRateStage(private val fps: Double) : GlEffect {
    override fun toGlShaderProgram(context: Context, useHdr: Boolean): GlShaderProgram = FrameRateProgram(fps, useHdr)
}

internal class FrameRateProgram(fps: Double, private val hdr: Boolean) : GlShaderProgram {
    private val stepUs = 1_000_000.0 / fps

    private var inputListener: GlShaderProgram.InputListener = object : GlShaderProgram.InputListener {}
    private var outputListener: GlShaderProgram.OutputListener = object : GlShaderProgram.OutputListener {}
    private var errorListener: GlShaderProgram.ErrorListener = GlShaderProgram.ErrorListener { }
    private var errorExecutor: Executor = Executor { it.run() }

    private var copy: ShaderProgram? = null
    private val identity = GlUtil.create4x4IdentityMatrix()
    private var glObjects: GlObjectsProvider? = null

    /** The latest input frame, copied so the input can be released. */
    private var held: GlTextureInfo? = null
    private var heldPtsUs = NONE

    /** An input that arrived while ticks of the previous frame were still due. */
    private var waiting: GlTextureInfo? = null
    private var waitingPtsUs = NONE

    /** Index of the next output tick (its time is index × step). */
    private var nextTick = 0L
    private val pending = ArrayDeque<Long>()
    private var endRequested = false
    private var finalTicksAdded = false
    private var readySignalled = false

    private val free = ArrayDeque<GlTextureInfo>()
    private val all = mutableListOf<GlTextureInfo>()

    override fun setInputListener(inputListener: GlShaderProgram.InputListener) {
        this.inputListener = inputListener
        signalReady()
    }

    override fun setOutputListener(outputListener: GlShaderProgram.OutputListener) {
        this.outputListener = outputListener
    }

    override fun setErrorListener(executor: Executor, errorListener: GlShaderProgram.ErrorListener) {
        errorExecutor = executor
        this.errorListener = errorListener
    }

    override fun queueInputFrame(glObjectsProvider: GlObjectsProvider, inputTexture: GlTextureInfo, presentationTimeUs: Long) {
        glObjects = glObjectsProvider
        readySignalled = false
        if (heldPtsUs == NONE) {
            // First frame (after a start or flush): the grid starts with it.
            nextTick = ceil(presentationTimeUs / stepUs - 1e-6).toLong()
        } else {
            // Ticks before this frame show the held one.
            while (nextTick * stepUs < presentationTimeUs) {
                if (nextTick * stepUs >= heldPtsUs) pending.add(nextTick)
                nextTick++
            }
        }
        waiting = inputTexture
        waitingPtsUs = presentationTimeUs
        drain()
    }

    override fun releaseOutputFrame(outputTexture: GlTextureInfo) {
        free.add(outputTexture)
        if (pending.isNotEmpty() || waiting != null || endRequested) drain()
    }

    override fun signalEndOfCurrentInputStream() {
        endRequested = true
        drain()
    }

    override fun flush() {
        pending.clear()
        waiting = null
        waitingPtsUs = NONE
        heldPtsUs = NONE
        endRequested = false
        finalTicksAdded = false
        readySignalled = false
        free.clear()
        free.addAll(all)
        inputListener.onFlush()
        signalReady()
    }

    override fun release() {
        try {
            held?.let { runCatching { it.release() } }
            held = null
            all.forEach { runCatching { it.release() } }
            all.clear()
            free.clear()
            copy?.delete()
            copy = null
        } catch (e: Exception) {
            throw VideoFrameProcessingException(e)
        }
    }

    /** Emits due ticks, takes in the waiting input, ends the stream, or asks for more. */
    private fun drain() {
        try {
            while (true) {
                while (pending.isNotEmpty()) {
                    val texture = obtain() ?: return // wait for releaseOutputFrame
                    val tick = pending.poll()!!
                    draw(held!!, texture)
                    outputListener.onOutputFrameAvailable(texture, (tick * stepUs).toLong())
                }
                val input = waiting
                if (input != null) {
                    held = copyInto(held, input)
                    heldPtsUs = waitingPtsUs
                    waiting = null
                    inputListener.onInputFrameProcessed(input)
                    continue
                }
                if (endRequested) {
                    if (!finalTicksAdded && heldPtsUs != NONE) {
                        // The last frame covers one tick of its own.
                        while (nextTick * stepUs < heldPtsUs + stepUs) {
                            pending.add(nextTick)
                            nextTick++
                        }
                        finalTicksAdded = true
                        continue
                    }
                    endRequested = false
                    finalTicksAdded = false
                    heldPtsUs = NONE
                    outputListener.onCurrentOutputStreamEnded()
                    signalReady()
                    return
                }
                signalReady()
                return
            }
        } catch (e: Exception) {
            errorExecutor.execute { errorListener.onError(VideoFrameProcessingException.from(e)) }
        }
    }

    private fun signalReady() {
        if (readySignalled) return
        readySignalled = true
        inputListener.onReadyToAcceptInputFrame()
    }

    private fun obtain(): GlTextureInfo? {
        free.poll()?.let { return it }
        if (all.size >= CAPACITY) return null
        val h = held ?: return null
        return create(h.width, h.height).also { all += it }
    }

    private fun create(width: Int, height: Int): GlTextureInfo =
        glObjects!!.createBuffersForTexture(GlUtil.createTexture(width, height, hdr), width, height)

    private fun copyInto(target: GlTextureInfo?, source: GlTextureInfo): GlTextureInfo {
        val t = if (target != null && target.width == source.width && target.height == source.height) {
            target
        } else {
            target?.let { runCatching { it.release() } }
            create(source.width, source.height)
        }
        draw(source, t)
        return t
    }

    private fun draw(source: GlTextureInfo, target: GlTextureInfo) {
        GlUtil.focusFramebufferUsingCurrentContext(target.fboId, target.width, target.height)
        GLES20.glDisable(GLES20.GL_BLEND)
        val p = copy ?: ShaderProgram(Shaders.VERTEX, COPY_FRAGMENT).also { copy = it }
        p.use()
        p.mat4("uTransform", identity)
        p.mat4("uTexTransform", identity)
        p.texture("uTex", source.texId, 0)
        p.draw()
    }

    companion object {
        private const val NONE = Long.MIN_VALUE
        private const val CAPACITY = 3

        private const val COPY_FRAGMENT = """
precision mediump float;
uniform sampler2D uTex;
varying vec2 vTexCoord;
void main() {
  gl_FragColor = texture2D(uTex, vTexCoord);
}
"""
    }
}
