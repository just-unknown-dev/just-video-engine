@file:androidx.annotation.OptIn(markerClass = [androidx.media3.common.util.UnstableApi::class])

package com.justunknown.just_video_engine.gl

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.opengl.GLES20
import android.opengl.GLES30
import android.opengl.GLUtils
import android.opengl.Matrix
import android.util.Log
import androidx.media3.common.util.GlUtil
import androidx.media3.common.util.Size
import androidx.media3.effect.BaseGlShaderProgram
import androidx.media3.effect.GlEffect
import androidx.media3.effect.GlShaderProgram
import com.justunknown.just_video_engine.Plan
import com.justunknown.just_video_engine.PlanMask
import com.justunknown.just_video_engine.Pose
import com.justunknown.just_video_engine.Segment
import com.justunknown.just_video_engine.SegmentKind
import com.justunknown.just_video_engine.Transitions
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

/** Holds the plan the compositor draws; swapped atomically for live edits. */
internal class PlanHolder(@Volatile var plan: Plan) {
    /**
     * While paused, the timeline time being shown. Variable-frame-rate media
     * (screen recordings, low-light phone video) has gaps between frames, so
     * after a seek the player may deliver a frame stamped later than the
     * playhead; layers are then evaluated at this time instead. -1 = use the
     * frame's own timestamp (playback, export).
     */
    @Volatile var stillTimeUs: Long = -1

    /**
     * For HDR output: the linear value of graphics white in Media3's linear
     * BT.2020 working textures (0.265 for HLG, 0.0203 for PQ).
     */
    @Volatile var hdrWhite: Float = HLG_WHITE

    companion object {
        const val HLG_WHITE = 0.265f
        const val PQ_WHITE = 0.0203f
    }
}

/**
 * Composition-level effect that draws every visual layer of the plan.
 *
 * Media3 plays only the bottom layer (its frames arrive as the input
 * texture); all other layers — overlays, the partner clip of a transition,
 * images, text and stickers — are drawn here from our own decoders and
 * bitmaps, with the clip's transform, crop, grade, mask, blend mode and
 * transition animation. Adjustment layers re-grade what is already drawn.
 * Preview and export run exactly the same code.
 */
internal class LayerCompositorEffect(
    private val context: Context,
    private val holder: PlanHolder,
    private val output: Size,
) : GlEffect {
    override fun toGlShaderProgram(context: Context, useHdr: Boolean): GlShaderProgram =
        LayerCompositorProgram(this.context, holder, output, useHdr)
}

internal class LayerCompositorProgram(
    private val context: Context,
    private val holder: PlanHolder,
    private val output: Size,
    private val hdr: Boolean,
) : BaseGlShaderProgram(/* useHighPrecisionColorComponents= */ hdr, /* texturePoolCapacity= */ 1) {

    private val programs = HashMap<Int, ShaderProgram>()
    private val blurProgram = ShaderProgram(Shaders.VERTEX, Shaders.BLUR_FRAGMENT)
    private val tables = LookTables(context)
    private val mattes = HashMap<String, MatteSource>()

    private var inputWidth = 1
    private var inputHeight = 1
    private val grade = Grade()
    private val pose = Pose(0.0, 0.0, 1.0, 0.0, 1.0)
    private val transform = FloatArray(16)
    private val texTransform = FloatArray(16)
    private val identity = GlUtil.create4x4IdentityMatrix()
    private val sources = LinkedHashMap<String, VideoFrameSource>()
    private val sourceLastUse = HashMap<String, Long>()
    private val bitmaps = HashMap<String, BitmapTexture>()
    private var frameCounter = 0L
    private var lastDebugUs = -10_000_000L
    private var outputFbo = 0
    private var scratchA: Fbo? = null
    private var scratchB: Fbo? = null
    private var backdrop: Fbo? = null

    private class BitmapTexture(val id: Int, val width: Int, val height: Int)
    private class Fbo(val texId: Int, val fboId: Int, val width: Int, val height: Int)

    override fun configure(inputWidth: Int, inputHeight: Int): Size {
        this.inputWidth = inputWidth
        this.inputHeight = inputHeight
        return output
    }

    override fun drawFrame(inputTexId: Int, framePtsUs: Long) {
        val plan = holder.plan
        val timeUs = holder.stillTimeUs.let { if (it >= 0) it else framePtsUs }
        frameCounter++
        outputFbo = currentFramebuffer()
        val bg = plan.backgroundColor
        GLES20.glClearColor(
            ((bg shr 16) and 0xFF) / 255f,
            ((bg shr 8) and 0xFF) / 255f,
            (bg and 0xFF) / 255f,
            1f,
        )
        GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT)
        GLES20.glEnable(GLES20.GL_BLEND)
        GLES20.glBlendFunc(GLES20.GL_ONE, GLES20.GL_ONE_MINUS_SRC_ALPHA)

        if (DEBUG && abs(timeUs - lastDebugUs) > 500_000) {
            lastDebugUs = timeUs
            Log.d(TAG, "frame t=$timeUs layers=" + plan.videoLayers.joinToString { it.segmentAt(timeUs)?.clipId ?: "-" })
        }
        plan.videoLayers.forEachIndexed { index, layer ->
            val segment = layer.segmentAt(timeUs) ?: return@forEachIndexed
            try {
                if (segment.kind == SegmentKind.ADJUSTMENT) {
                    drawAdjustment(segment, timeUs)
                } else {
                    drawSegment(plan, segment, timeUs, if (index == 0) inputTexId else null)
                }
            } catch (e: Exception) {
                Log.w(TAG, "Layer ${layer.trackId} failed at $timeUs", e)
                focusOutput()
            }
        }
        GLES20.glDisable(GLES20.GL_BLEND)
        releaseIdleSources()
    }

    // -------------------------------------------------------------------------
    // Layers
    // -------------------------------------------------------------------------

    private fun drawSegment(plan: Plan, segment: Segment, timeUs: Long, baseTexId: Int?) {
        val local = timeUs - segment.startUs
        val t = segment.transform
        pose.x = t.x.at(local)
        pose.y = t.y.at(local)
        pose.scale = t.scale.at(local)
        pose.rotation = t.rotation.at(local)
        pose.alpha = t.opacity.at(local)
        segment.transitionIn?.let { if (local < it.durationUs) Transitions.apply(it, local.toDouble() / it.durationUs, true, pose) }
        segment.transitionOut?.let {
            val start = segment.durationUs - it.durationUs
            if (local >= start) Transitions.apply(it, (local - start).toDouble() / it.durationUs, false, pose)
        }
        if (pose.alpha <= 0.001) return
        grade.build(segment.effects, local, output.height / 1080f)

        // Pick the texture, its natural size and what colour space it holds.
        var external = false
        var texId: Int
        var srcW: Int
        var srcH: Int
        var sourceSpace = SPACE_OUTPUT
        Matrix.setIdentityM(texTransform, 0)
        when {
            baseTexId != null && segment.kind != SegmentKind.SOLID -> {
                texId = baseTexId
                srcW = inputWidth
                srcH = inputHeight
            }
            segment.kind == SegmentKind.VIDEO -> {
                val source = sourceFor(segment) ?: return
                if (!source.frameAt(sourceTimeOf(segment, local))) {
                    if (DEBUG) Log.d(TAG, "no frame for ${segment.clipId} at ${sourceTimeOf(segment, local)}")
                    return
                }
                texId = source.textureId
                external = true
                sourceSpace = when (source.transfer) {
                    VideoFrameSource.Transfer.HLG -> SPACE_HLG
                    VideoFrameSource.Transfer.PQ -> SPACE_PQ
                    else -> if (hdr) SPACE_GRAPHIC else SPACE_OUTPUT
                }
                val rotated = source.rotation % 180 != 0
                srcW = if (rotated) source.height else source.width
                srcH = if (rotated) source.width else source.height
                // Display rotation, then the SurfaceTexture's own transform.
                val rot = FloatArray(16)
                Matrix.setIdentityM(rot, 0)
                Matrix.translateM(rot, 0, 0.5f, 0.5f, 0f)
                Matrix.rotateM(rot, 0, source.rotation.toFloat(), 0f, 0f, 1f)
                Matrix.translateM(rot, 0, -0.5f, -0.5f, 0f)
                Matrix.multiplyMM(texTransform, 0, source.texMatrix, 0, rot, 0)
            }
            segment.kind == SegmentKind.SOLID -> {
                val tex = solidTexture(segment.color)
                texId = tex.id
                srcW = output.width
                srcH = output.height
                sourceSpace = SPACE_GRAPHIC
            }
            else -> {
                val tex = bitmapTexture(segment.uri ?: return) ?: return
                texId = tex.id
                srcW = tex.width
                srcH = tex.height
                sourceSpace = SPACE_GRAPHIC
                // Bitmaps are uploaded top row first; flip to GL orientation.
                Matrix.translateM(texTransform, 0, 0f, 1f, 0f)
                Matrix.scaleM(texTransform, 0, 1f, -1f, 1f)
            }
        }
        // In SDR, our sRGB graphics are already output space.
        if (!hdr && sourceSpace == SPACE_GRAPHIC) sourceSpace = SPACE_OUTPUT

        // Crop, in display orientation.
        segment.crop?.let { c ->
            val crop = FloatArray(16)
            Matrix.setIdentityM(crop, 0)
            Matrix.translateM(crop, 0, c.left.toFloat(), c.bottom.toFloat(), 0f)
            Matrix.scaleM(crop, 0, c.widthFactor.toFloat(), c.heightFactor.toFloat(), 1f)
            val combined = FloatArray(16)
            Matrix.multiplyMM(combined, 0, texTransform, 0, crop, 0)
            System.arraycopy(combined, 0, texTransform, 0, 16)
            srcW = max(2, (srcW * c.widthFactor).roundToInt())
            srcH = max(2, (srcH * c.heightFactor).roundToInt())
        }

        // Blur first into a scratch texture, then grade and place that.
        if (grade.blurSigma > 0.05f) {
            val blurred = blur(texId, external, srcW, srcH) ?: return
            texId = blurred.texId
            external = false
            Matrix.setIdentityM(texTransform, 0)
        }

        // Placement on the canvas.
        val (w, h) = fittedSize(segment, srcW, srcH, plan)
        var sw = w * pose.scale
        var sh = h * pose.scale
        if (t.flipX) sw = -sw
        if (t.flipY) sh = -sh
        placementMatrix(sw, sh)

        val blendMode = blendIndex(segment.blend)
        if (blendMode > 0) copyBackdrop()
        val p = program(external, grade.full, blendMode > 0)
        p.use()
        p.mat4("uTransform", transform)
        p.mat4("uTexTransform", texTransform)
        p.float("uAlpha", pose.alpha.toFloat().coerceIn(0f, 1f))
        p.float("uSourceSpace", sourceSpace)
        setCommon(p)
        setMask(p, segment.mask, local, abs(sw).toFloat(), abs(sh).toFloat())
        if (grade.full) {
            setGrade(p, srcW, srcH)
            setMatte(p, segment, local)
        }
        if (blendMode > 0) setBlend(p, blendMode)
        // Bound last: loading tables above may change texture bindings.
        p.texture("uTex", texId, 0, external)
        p.draw()
    }

    /** Re-grades everything drawn so far (within the mask, at the layer's opacity). */
    private fun drawAdjustment(segment: Segment, timeUs: Long) {
        val local = timeUs - segment.startUs
        val opacity = segment.transform.opacity.at(local).toFloat().coerceIn(0f, 1f)
        if (opacity <= 0.001f) return
        grade.build(segment.effects, local, output.height / 1080f)
        val copy = copyBackdrop()
        var texId = copy.texId
        if (grade.blurSigma > 0.05f) {
            Matrix.setIdentityM(texTransform, 0)
            texId = (blur(texId, false, output.width, output.height) ?: return).texId
        }
        val p = program(external = false, full = grade.full, blend = false)
        p.use()
        p.mat4("uTransform", identity)
        p.mat4("uTexTransform", identity)
        p.float("uAlpha", opacity)
        p.float("uSourceSpace", SPACE_OUTPUT)
        setCommon(p)
        setMask(p, segment.mask, local, output.width.toFloat(), output.height.toFloat())
        if (grade.full) {
            setGrade(p, output.width, output.height)
            p.float("uMatteOn", 0f)
        }
        p.texture("uTex", texId, 0)
        p.draw()
    }

    // -------------------------------------------------------------------------
    // Uniforms
    // -------------------------------------------------------------------------

    private fun setCommon(p: ShaderProgram) {
        p.mat4("uColorMatrix", grade.color.matrix)
        p.vec4("uColorOffset", grade.color.offset)
        p.float("uHdrWhite", if (hdr) holder.hdrWhite else 0f)
    }

    private fun setMask(p: ShaderProgram, mask: PlanMask?, local: Long, quadW: Float, quadH: Float) {
        p.vec2("uQuadSize", max(quadW, 1f), max(quadH, 1f))
        if (mask == null) {
            p.vec4("uMaskA", 0f, 0f, 0f, 0f)
            return
        }
        val shape = when (mask.shape) {
            "linear" -> 1f
            "mirror" -> 2f
            "circle" -> 3f
            "rectangle" -> 4f
            "heart" -> 5f
            "star" -> 6f
            else -> 3f
        }
        val hw = (mask.width.at(local) * quadW / 2).toFloat()
        val hh = (mask.height.at(local) * quadH / 2).toFloat()
        val featherBase = if (shape <= 2f) min(quadW, quadH) else 2 * min(hw, hh)
        val angle = Math.toRadians(mask.rotation.at(local))
        p.vec4("uMaskA", shape, if (mask.invert) 1f else 0f, (mask.feather.at(local) * featherBase).toFloat(), mask.roundness.at(local).toFloat())
        p.vec4("uMaskB", (mask.x.at(local) * quadW / 2).toFloat(), (mask.y.at(local) * quadH / 2).toFloat(), hw, hh)
        p.vec2("uMaskRot", cos(angle).toFloat(), sin(angle).toFloat())
    }

    private fun setGrade(p: ShaderProgram, srcW: Int, srcH: Int) {
        p.vec4("uKey", grade.key)
        p.vec4("uKeyParams", grade.keyParams)
        p.vec4("uTone", grade.tone)
        p.vec2("uHiSh", grade.highlights, grade.shadows)
        p.float("uWheelsOn", if (grade.wheelsOn) 1f else 0f)
        p.vec3("uLift", grade.lift)
        p.vec3("uGammaInv", grade.gammaInv)
        p.vec3("uGain", grade.gain)
        p.float("uHslOn", if (grade.hslOn) 1f else 0f)
        p.vec4("uHslH0", grade.hslH, 0)
        p.vec4("uHslH1", grade.hslH, 4)
        p.vec4("uHslS0", grade.hslS, 0)
        p.vec4("uHslS1", grade.hslS, 4)
        p.vec4("uHslL0", grade.hslL, 0)
        p.vec4("uHslL1", grade.hslL, 4)
        val curves = grade.curves
        p.float("uCurvesOn", if (curves != null) 1f else 0f)
        if (curves != null) p.texture("uCurves", tables.curves(curves), UNIT_CURVES)
        val lut = grade.lutResource?.let { tables.lut(it) }
        p.float("uLutMix", if (lut != null) grade.lutMix else 0f)
        if (lut != null) {
            p.texture("uLut", lut.texId, UNIT_LUT)
            p.vec4("uLutInfo", lut.size.toFloat(), lut.tilesPerRow.toFloat(), lut.atlasWidth.toFloat(), lut.atlasHeight.toFloat())
        }
        p.float("uSharpen", grade.sharpen)
        // One source pixel along each quad axis, in texture coordinates.
        p.vec2("uTexelX", texTransform[0] / srcW, texTransform[1] / srcW)
        p.vec2("uTexelY", texTransform[4] / srcH, texTransform[5] / srcH)
        p.vec4("uVignette", grade.vignette[0], grade.vignette[1], grade.vignette[2], 0f)
        p.vec4("uGrain", grade.grain[0], grade.grain[1], (frameCounter % 997).toFloat() * 7.31f, 0f)
    }

    private fun setMatte(p: ShaderProgram, segment: Segment, local: Long) {
        val resource = grade.matteResource
        val tex = resource?.let { mattes.getOrPut(it) { MatteSource(it) }.textureAt(sourceTimeOf(segment, local)) } ?: 0
        p.float("uMatteOn", if (tex != 0) 1f else 0f)
        if (tex == 0) return
        p.texture("uMatte", tex, UNIT_MATTE)
        val c = segment.crop
        if (c == null) {
            p.vec4("uMatteRect", 0f, 0f, 1f, 1f)
        } else {
            p.vec4("uMatteRect", c.left.toFloat(), c.top.toFloat(), c.widthFactor.toFloat(), c.heightFactor.toFloat())
        }
        p.vec4("uMatteParams", grade.matte[0], grade.matte[1], grade.matte[2], 0f)
    }

    private fun setBlend(p: ShaderProgram, mode: Int) {
        p.texture("uBackdrop", backdrop!!.texId, UNIT_BACKDROP)
        p.vec2("uOutputSize", output.width.toFloat(), output.height.toFloat())
        p.float("uBlendMode", mode.toFloat())
    }

    private fun program(external: Boolean, full: Boolean, blend: Boolean): ShaderProgram {
        val key = (if (external) 1 else 0) or (if (full) 2 else 0) or (if (blend) 4 else 0)
        return programs.getOrPut(key) {
            ShaderProgram(Shaders.VERTEX, Shaders.fragment(external, full, blend)).apply {
                // Distinct units per sampler: samplers of different types may not share one.
                use()
                int("uTex", 0)
                int("uCurves", UNIT_CURVES)
                int("uLut", UNIT_LUT)
                int("uBackdrop", UNIT_BACKDROP)
                int("uMatte", UNIT_MATTE)
            }
        }
    }

    // -------------------------------------------------------------------------
    // Geometry
    // -------------------------------------------------------------------------

    /** Size before the clip's own scale, in output pixels. */
    private fun fittedSize(segment: Segment, srcW: Int, srcH: Int, plan: Plan): Pair<Double, Double> {
        val W = output.width.toDouble()
        val H = output.height.toDouble()
        return when {
            segment.kind == SegmentKind.SOLID || segment.transform.fit == "stretch" -> W to H
            segment.transform.fit == "none" -> {
                val k = W / plan.width
                srcW * k to srcH * k
            }
            else -> {
                val fx = W / srcW
                val fy = H / srcH
                val f = if (segment.transform.fit == "fill") max(fx, fy) else min(fx, fy)
                srcW * f to srcH * f
            }
        }
    }

    /** Unit quad → NDC: size [w]×[h] px, centred at the pose, rotated clockwise. */
    private fun placementMatrix(w: Double, h: Double) {
        val W = output.width.toDouble()
        val H = output.height.toDouble()
        val cx = W / 2 * (1 + pose.x)
        val cy = H / 2 * (1 + pose.y)
        val a = Math.toRadians(pose.rotation)
        val c = cos(a)
        val s = sin(a)
        transform.fill(0f)
        transform[0] = (c * w / W).toFloat()
        transform[1] = (-s * w / H).toFloat()
        transform[4] = (s * h / W).toFloat()
        transform[5] = (c * h / H).toFloat()
        transform[10] = 1f
        transform[12] = (2 * cx / W - 1).toFloat()
        transform[13] = (1 - 2 * cy / H).toFloat()
        transform[15] = 1f
    }

    // -------------------------------------------------------------------------
    // Off-screen passes
    // -------------------------------------------------------------------------

    /** Copies the output so far into [backdrop] (for blend modes and adjustment layers). */
    private fun copyBackdrop(): Fbo {
        val b = ensureFbo(backdrop, output.width, output.height).also { backdrop = it }
        if (hdr) {
            // Float buffers can't use CopyTexSubImage everywhere; blit instead.
            GLES30.glBindFramebuffer(GLES30.GL_READ_FRAMEBUFFER, outputFbo)
            GLES30.glBindFramebuffer(GLES30.GL_DRAW_FRAMEBUFFER, b.fboId)
            GLES30.glBlitFramebuffer(0, 0, b.width, b.height, 0, 0, b.width, b.height, GLES30.GL_COLOR_BUFFER_BIT, GLES30.GL_NEAREST)
            GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, outputFbo)
        } else {
            GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, b.texId)
            GLES20.glCopyTexSubImage2D(GLES20.GL_TEXTURE_2D, 0, 0, 0, 0, 0, b.width, b.height)
        }
        return b
    }

    /** Copies the source into scratch A (downscaled), blurs A→B horizontally, B→A vertically. */
    private fun blur(texId: Int, external: Boolean, srcW: Int, srcH: Int): Fbo? {
        val longSide = max(srcW, srcH)
        val scale = min(1.0, 720.0 / longSide)
        val bw = max(2, (srcW * scale).roundToInt())
        val bh = max(2, (srcH * scale).roundToInt())
        val a = ensureFbo(scratchA, bw, bh).also { scratchA = it }
        val b = ensureFbo(scratchB, bw, bh).also { scratchB = it }
        val sigma = grade.blurSigma * (bw / 1080f).coerceAtLeast(0.25f) * 1.5f

        GLES20.glDisable(GLES20.GL_BLEND)
        focus(a)
        // A plain copy: grading happens when the blurred result is drawn.
        val p = program(external, full = false, blend = false)
        p.use()
        p.texture("uTex", texId, 0, external)
        p.mat4("uTransform", identity)
        p.mat4("uTexTransform", texTransform)
        p.mat4("uColorMatrix", identity)
        p.vec4("uColorOffset", 0f, 0f, 0f, 0f)
        p.float("uAlpha", 1f)
        p.float("uHdrWhite", 0f)
        p.float("uSourceSpace", SPACE_OUTPUT)
        p.vec4("uMaskA", 0f, 0f, 0f, 0f)
        p.draw()

        blurPass(a, b, 1f / bw, 0f, sigma)
        blurPass(b, a, 0f, 1f / bh, sigma)

        focusOutput()
        GLES20.glEnable(GLES20.GL_BLEND)
        return a
    }

    private fun blurPass(from: Fbo, to: Fbo, dx: Float, dy: Float, sigma: Float) {
        focus(to)
        blurProgram.use()
        blurProgram.texture("uTex", from.texId, 0)
        blurProgram.mat4("uTransform", identity)
        blurProgram.mat4("uTexTransform", identity)
        blurProgram.vec2("uDirection", dx, dy)
        blurProgram.float("uSigma", sigma.coerceIn(0.5f, 40f))
        blurProgram.draw()
    }

    private fun focus(fbo: Fbo) {
        GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, fbo.fboId)
        GLES20.glViewport(0, 0, fbo.width, fbo.height)
        GLES20.glClearColor(0f, 0f, 0f, 0f)
        GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT)
    }

    private fun focusOutput() {
        GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, outputFbo)
        GLES20.glViewport(0, 0, output.width, output.height)
    }

    private fun ensureFbo(existing: Fbo?, w: Int, h: Int): Fbo {
        if (existing != null && existing.width == w && existing.height == h) return existing
        existing?.let { deleteFbo(it) }
        val tex = GlUtil.createTexture(w, h, /* useHighPrecisionColorComponents= */ hdr)
        val fbo = GlUtil.createFboForTexture(tex)
        GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, outputFbo)
        return Fbo(tex, fbo, w, h)
    }

    private fun deleteFbo(f: Fbo) {
        runCatching {
            GlUtil.deleteFbo(f.fboId)
            GlUtil.deleteTexture(f.texId)
        }
    }

    private fun currentFramebuffer(): Int {
        val out = IntArray(1)
        GLES20.glGetIntegerv(GLES20.GL_FRAMEBUFFER_BINDING, out, 0)
        return out[0]
    }

    // -------------------------------------------------------------------------
    // Sources
    // -------------------------------------------------------------------------

    private fun sourceFor(segment: Segment): VideoFrameSource? {
        val uri = segment.uri ?: return null
        val key = "${segment.clipId}|$uri"
        sourceLastUse[key] = frameCounter
        sources[key]?.let { return it }
        return try {
            VideoFrameSource(context, uri).also { sources[key] = it }
        } catch (e: Exception) {
            Log.w(TAG, "Cannot decode $uri", e)
            null
        }
    }

    /** Source time for [local] timeline time, honouring speed and ramps. */
    private fun sourceTimeOf(segment: Segment, local: Long): Long {
        val ramp = segment.speedRamp
        val sourceDuration = segment.sourceEndUs - segment.sourceStartUs
        if (ramp == null || segment.durationUs <= 0) return segment.sourceStartUs + (local * segment.speed).toLong()
        val f = ramp.sourceFractionAt(local.toDouble() / segment.durationUs)
        return segment.sourceStartUs + (f * sourceDuration).toLong()
    }

    private fun releaseIdleSources() {
        if (frameCounter % 30 != 0L) return
        val stale = sourceLastUse.filter { frameCounter - it.value > 90 }.keys
        for (key in stale) {
            sources.remove(key)?.release()
            sourceLastUse.remove(key)
        }
    }

    private fun bitmapTexture(uri: String): BitmapTexture? {
        bitmaps[uri]?.let { return it }
        val bitmap = decodeBitmap(uri) ?: return null
        val tex = upload(bitmap)
        bitmaps[uri] = tex
        if (bitmaps.size > 32) bitmaps.remove(bitmaps.keys.first())?.let { GlUtil.deleteTexture(it.id) }
        return tex
    }

    private fun solidTexture(argb: Int): BitmapTexture {
        val key = "solid:$argb"
        bitmaps[key]?.let { return it }
        val bitmap = Bitmap.createBitmap(1, 1, Bitmap.Config.ARGB_8888).apply { eraseColor(argb) }
        return upload(bitmap).also { bitmaps[key] = it }
    }

    private fun upload(bitmap: Bitmap): BitmapTexture {
        val ids = IntArray(1)
        GLES20.glGenTextures(1, ids, 0)
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, ids[0])
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
        GLUtils.texImage2D(GLES20.GL_TEXTURE_2D, 0, bitmap, 0)
        val tex = BitmapTexture(ids[0], bitmap.width, bitmap.height)
        bitmap.recycle()
        return tex
    }

    private fun decodeBitmap(uri: String): Bitmap? = runCatching {
        val u = Uri.parse(uri)
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        context.contentResolver.openInputStream(u)?.use { BitmapFactory.decodeStream(it, null, bounds) }
        val limit = max(output.width, output.height) * 2
        var sample = 1
        while (max(bounds.outWidth, bounds.outHeight) / (sample * 2) >= limit) sample *= 2
        val options = BitmapFactory.Options().apply { inSampleSize = sample }
        context.contentResolver.openInputStream(u)?.use { BitmapFactory.decodeStream(it, null, options) }
    }.onFailure { Log.w(TAG, "Cannot load $uri", it) }.getOrNull()

    override fun release() {
        super.release()
        sources.values.forEach { it.release() }
        sources.clear()
        bitmaps.values.forEach { runCatching { GlUtil.deleteTexture(it.id) } }
        bitmaps.clear()
        listOfNotNull(scratchA, scratchB, backdrop).forEach { deleteFbo(it) }
        tables.release()
        mattes.values.forEach { it.release() }
        mattes.clear()
        programs.values.forEach { runCatching { it.delete() } }
        programs.clear()
        runCatching { blurProgram.delete() }
    }

    companion object {
        private const val TAG = "JveCompositor"
        private const val DEBUG = false

        private const val UNIT_CURVES = 1
        private const val UNIT_LUT = 2
        private const val UNIT_BACKDROP = 3
        private const val UNIT_MATTE = 4

        private const val SPACE_OUTPUT = 0f
        private const val SPACE_GRAPHIC = 1f
        private const val SPACE_HLG = 2f
        private const val SPACE_PQ = 3f

        /** `LayerBlend` name → shader mode (0 = normal alpha compositing). */
        private val BLEND_MODES = listOf(
            "normal", "multiply", "screen", "overlay", "softLight", "hardLight", "darken", "lighten",
            "colorDodge", "colorBurn", "linearBurn", "add", "subtract", "difference", "exclusion",
            "divide", "hue", "saturation", "color", "luminosity",
        )

        fun blendIndex(name: String) = BLEND_MODES.indexOf(name).coerceAtLeast(0)
    }
}
