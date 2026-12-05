package com.justunknown.just_video_engine.gl

import android.net.Uri
import android.opengl.GLES20
import android.util.Log
import com.justunknown.just_video_engine.analysis.MatteReader
import java.io.File
import java.nio.ByteBuffer

/**
 * Serves a matte file's frame for a source time as a luminance texture
 * (rows top first). Must be used on the GL thread.
 */
internal class MatteSource(uri: String) {
    private val reader: MatteReader? = runCatching { MatteReader(File(Uri.parse(uri).path!!)) }
        .onFailure { Log.w(TAG, "Cannot open matte $uri", it) }
        .getOrNull()
    private var texId = 0
    private var loaded = -1

    /** Texture for [sourceUs], or 0 if the matte is unavailable. */
    fun textureAt(sourceUs: Long): Int {
        val r = reader ?: return 0
        val i = r.frameAt(sourceUs)
        if (i < 0) return 0
        if (i != loaded) {
            val frame = r.read(i)
            if (texId == 0) {
                val ids = IntArray(1)
                GLES20.glGenTextures(1, ids, 0)
                texId = ids[0]
            }
            GLES20.glActiveTexture(GLES20.GL_TEXTURE0 + LookTables.SCRATCH_UNIT)
            GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, texId)
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
            // Mask rows are tightly packed, whatever their width.
            GLES20.glPixelStorei(GLES20.GL_UNPACK_ALIGNMENT, 1)
            GLES20.glTexImage2D(
                GLES20.GL_TEXTURE_2D, 0, GLES20.GL_LUMINANCE, frame.width, frame.height, 0,
                GLES20.GL_LUMINANCE, GLES20.GL_UNSIGNED_BYTE, ByteBuffer.wrap(frame.mask),
            )
            GLES20.glPixelStorei(GLES20.GL_UNPACK_ALIGNMENT, 4)
            loaded = i
        }
        return texId
    }

    fun release() {
        if (texId != 0) GLES20.glDeleteTextures(1, intArrayOf(texId), 0)
        texId = 0
        runCatching { reader?.close() }
    }

    companion object {
        private const val TAG = "JveMatte"
    }
}
