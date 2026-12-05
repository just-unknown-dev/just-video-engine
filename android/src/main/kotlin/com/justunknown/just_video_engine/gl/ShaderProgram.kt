package com.justunknown.just_video_engine.gl

import android.opengl.GLES11Ext
import android.opengl.GLES20
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer

/**
 * A linked GLSL program drawing the unit quad (`aFramePosition` in -1..1).
 *
 * Uniform setters look locations up lazily and silently skip uniforms the
 * compiler optimised away, so one call site can feed every shader variant.
 */
internal class ShaderProgram(vertexSource: String, fragmentSource: String) {
    val id: Int
    private val locations = HashMap<String, Int>()
    private val positionLocation: Int

    init {
        val vertex = compile(GLES20.GL_VERTEX_SHADER, vertexSource)
        val fragment = compile(GLES20.GL_FRAGMENT_SHADER, fragmentSource)
        id = GLES20.glCreateProgram()
        GLES20.glAttachShader(id, vertex)
        GLES20.glAttachShader(id, fragment)
        GLES20.glLinkProgram(id)
        val status = IntArray(1)
        GLES20.glGetProgramiv(id, GLES20.GL_LINK_STATUS, status, 0)
        GLES20.glDeleteShader(vertex)
        GLES20.glDeleteShader(fragment)
        if (status[0] != GLES20.GL_TRUE) {
            val log = GLES20.glGetProgramInfoLog(id)
            GLES20.glDeleteProgram(id)
            throw IllegalStateException("Program link failed: $log")
        }
        positionLocation = GLES20.glGetAttribLocation(id, "aFramePosition")
        // Resolve every active uniform up front, as Media3's GlProgram does.
        val count = IntArray(1)
        GLES20.glGetProgramiv(id, GLES20.GL_ACTIVE_UNIFORMS, count, 0)
        val size = IntArray(1)
        val type = IntArray(1)
        for (i in 0 until count[0]) {
            val name = GLES20.glGetActiveUniform(id, i, size, 0, type, 0).substringBefore('[')
            locations[name] = GLES20.glGetUniformLocation(id, name)
        }
    }

    fun use() = GLES20.glUseProgram(id)

    private fun loc(name: String): Int = locations[name] ?: -1


    fun float(name: String, v: Float) {
        val l = loc(name)
        if (l >= 0) GLES20.glUniform1f(l, v)
    }

    fun vec2(name: String, x: Float, y: Float) {
        val l = loc(name)
        if (l >= 0) GLES20.glUniform2f(l, x, y)
    }

    fun vec3(name: String, x: Float, y: Float, z: Float) {
        val l = loc(name)
        if (l >= 0) GLES20.glUniform3f(l, x, y, z)
    }

    fun vec3(name: String, v: FloatArray, offset: Int = 0) = vec3(name, v[offset], v[offset + 1], v[offset + 2])

    fun vec4(name: String, x: Float, y: Float, z: Float, w: Float) {
        val l = loc(name)
        if (l >= 0) GLES20.glUniform4f(l, x, y, z, w)
    }

    fun vec4(name: String, v: FloatArray, offset: Int = 0) = vec4(name, v[offset], v[offset + 1], v[offset + 2], v[offset + 3])

    fun mat4(name: String, m: FloatArray) {
        val l = loc(name)
        if (l >= 0) GLES20.glUniformMatrix4fv(l, 1, false, m, 0)
    }

    fun int(name: String, v: Int) {
        val l = loc(name)
        if (l >= 0) GLES20.glUniform1i(l, v)
    }

    /** Binds [texId] to texture [unit] for sampler [name]. */
    fun texture(name: String, texId: Int, unit: Int, external: Boolean = false) {
        val l = loc(name)
        if (l < 0) return
        val target = if (external) GLES11Ext.GL_TEXTURE_EXTERNAL_OES else GLES20.GL_TEXTURE_2D
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0 + unit)
        GLES20.glBindTexture(target, texId)
        // Sampling state is re-stated with every bind, as Media3 does.
        GLES20.glTexParameteri(target, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(target, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(target, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
        GLES20.glTexParameteri(target, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
        GLES20.glUniform1i(l, unit)
    }

    /** Draws the unit quad as a triangle strip. */
    fun draw() {
        if (positionLocation >= 0) {
            GLES20.glBindBuffer(GLES20.GL_ARRAY_BUFFER, 0)
            GLES20.glEnableVertexAttribArray(positionLocation)
            GLES20.glVertexAttribPointer(positionLocation, 4, GLES20.GL_FLOAT, false, 0, QUAD)
        }
        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        if (positionLocation >= 0) GLES20.glDisableVertexAttribArray(positionLocation)
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
    }

    fun delete() = GLES20.glDeleteProgram(id)

    companion object {
        /** (-1,-1) (1,-1) (-1,1) (1,1), homogeneous. */
        private val QUAD: FloatBuffer = ByteBuffer.allocateDirect(16 * 4).order(ByteOrder.nativeOrder()).asFloatBuffer().apply {
            put(floatArrayOf(-1f, -1f, 0f, 1f, 1f, -1f, 0f, 1f, -1f, 1f, 0f, 1f, 1f, 1f, 0f, 1f))
            position(0)
        }

        private fun compile(type: Int, source: String): Int {
            val shader = GLES20.glCreateShader(type)
            GLES20.glShaderSource(shader, source)
            GLES20.glCompileShader(shader)
            val status = IntArray(1)
            GLES20.glGetShaderiv(shader, GLES20.GL_COMPILE_STATUS, status, 0)
            if (status[0] != GLES20.GL_TRUE) {
                val log = GLES20.glGetShaderInfoLog(shader)
                GLES20.glDeleteShader(shader)
                throw IllegalStateException("Shader compile failed: $log\n" + source.lines().mapIndexed { i, l -> "${i + 1}: $l" }.joinToString("\n"))
            }
            return shader
        }
    }
}
