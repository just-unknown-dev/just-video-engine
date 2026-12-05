package com.justunknown.just_video_engine

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.ExifInterface
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.util.LruCache
import java.io.ByteArrayOutputStream
import java.io.File
import kotlin.math.max
import kotlin.math.roundToInt

/** Probing, thumbnails and saving to the gallery. Call off the main thread. */
internal class MediaTools(private val context: Context) {

    private val retrievers = object : LruCache<String, MediaMetadataRetriever>(4) {
        override fun entryRemoved(evicted: Boolean, key: String, old: MediaMetadataRetriever, new: MediaMetadataRetriever?) {
            runCatching { old.release() }
        }
    }

    /**
     * Photo-picker URIs are backed by a synthetic FUSE path that MediaProvider
     * prepares lazily; concurrent first opens can fail transiently, so retry.
     */
    private fun <T> retrying(block: () -> T): T {
        var attempt = 0
        while (true) {
            try {
                return block()
            } catch (e: Exception) {
                if (++attempt >= 4) throw e
            }
            Thread.sleep(150L * attempt)
        }
    }

    fun probe(uriString: String): Map<String, Any?> = retrying { probeOnce(uriString) }

    /**
     * Copies a picked document into app storage (`files/<directory>/`) so it
     * stays readable, and returns its `file://` URI and display name. Fails if
     * its extension is not one of [extensions] (when given).
     */
    fun importFile(uri: Uri, directory: String, extensions: List<String>): Map<String, Any?> {
        val (name, _) = nameAndSize(uri)
        val fileName = (name ?: "file").replace(Regex("[^A-Za-z0-9._ -]"), "_")
        val ext = fileName.substringAfterLast('.', "").lowercase()
        require(extensions.isEmpty() || ext in extensions.map { it.lowercase() }) {
            "Expected a .${extensions.joinToString(" / .")} file"
        }
        val dir = File(context.filesDir, directory).apply { mkdirs() }
        var target = File(dir, fileName)
        var n = 1
        while (target.exists()) target = File(dir, "${fileName.substringBeforeLast('.')}_${n++}.$ext")
        context.contentResolver.openInputStream(uri)!!.use { input -> target.outputStream().use { input.copyTo(it) } }
        return mapOf("uri" to Uri.fromFile(target).toString(), "name" to fileName.substringBeforeLast('.'))
    }

    /** Whether this device can encode 10-bit HDR (HEVC, HLG) while editing. */
    fun hdrExportSupported(): Boolean = runCatching {
        val color = androidx.media3.common.ColorInfo.Builder()
            .setColorSpace(androidx.media3.common.C.COLOR_SPACE_BT2020)
            .setColorTransfer(androidx.media3.common.C.COLOR_TRANSFER_HLG)
            .setColorRange(androidx.media3.common.C.COLOR_RANGE_LIMITED)
            .build()
        androidx.media3.transformer.EncoderUtil
            .getSupportedEncodersForHdrEditing(androidx.media3.common.MimeTypes.VIDEO_H265, color)
            .isNotEmpty()
    }.getOrDefault(false)

    private fun probeOnce(uriString: String): Map<String, Any?> {
        val uri = Uri.parse(uriString)
        val mime = context.contentResolver.getType(uri) ?: guessMime(uriString)
        val (name, size) = nameAndSize(uri)
        if (mime?.startsWith("image/") == true) return probeImage(uri, mime, name, size)

        val r = MediaMetadataRetriever()
        try {
            r.setDataSource(context, uri)
            fun int(key: Int) = r.extractMetadata(key)?.toIntOrNull() ?: 0
            val hasVideo = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_VIDEO) == "yes"
            val hasAudio = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_AUDIO) == "yes"
            val durationUs = (r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L) * 1000
            var frameRate = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_CAPTURE_FRAMERATE)?.toDoubleOrNull() ?: 0.0
            if (frameRate <= 0 && Build.VERSION.SDK_INT >= 28 && durationUs > 0) {
                val frames = int(MediaMetadataRetriever.METADATA_KEY_VIDEO_FRAME_COUNT)
                if (frames > 0) frameRate = frames * 1_000_000.0 / durationUs
            }
            return mapOf(
                "kind" to if (hasVideo) "video" else "audio",
                "mimeType" to (mime ?: r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_MIMETYPE)),
                "name" to name,
                "sizeBytes" to size,
                "durationUs" to durationUs,
                "width" to int(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH),
                "height" to int(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT),
                "rotation" to int(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION),
                "frameRate" to (frameRate * 100).roundToInt() / 100.0,
                "hasAudio" to hasAudio,
                "hasVideo" to hasVideo,
                "colorTransfer" to colorTransferOf(r),
            )
        } finally {
            r.release()
        }
    }

    /** `hlg` / `pq` for HDR video, else null (API 30+ reports it). */
    private fun colorTransferOf(r: MediaMetadataRetriever): String? {
        if (Build.VERSION.SDK_INT < 30) return null
        return when (r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_COLOR_TRANSFER)?.toIntOrNull()) {
            MediaFormat.COLOR_TRANSFER_HLG -> "hlg"
            MediaFormat.COLOR_TRANSFER_ST2084 -> "pq"
            else -> null
        }
    }

    private fun probeImage(uri: Uri, mime: String, name: String?, size: Long): Map<String, Any?> {
        val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        context.contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, options) }
        val rotation = runCatching {
            context.contentResolver.openInputStream(uri)?.use {
                when (ExifInterface(it).getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)) {
                    ExifInterface.ORIENTATION_ROTATE_90, ExifInterface.ORIENTATION_TRANSPOSE -> 90
                    ExifInterface.ORIENTATION_ROTATE_180 -> 180
                    ExifInterface.ORIENTATION_ROTATE_270, ExifInterface.ORIENTATION_TRANSVERSE -> 270
                    else -> 0
                }
            } ?: 0
        }.getOrDefault(0)
        return mapOf(
            "kind" to "image",
            "mimeType" to mime,
            "name" to name,
            "sizeBytes" to size,
            "durationUs" to 0L,
            "width" to options.outWidth,
            "height" to options.outHeight,
            "rotation" to rotation,
            "frameRate" to 0.0,
            "hasAudio" to false,
            "hasVideo" to true,
        )
    }

    /** JPEG thumbnail whose longest side is at most [maxSize]. */
    fun thumbnail(uriString: String, timeUs: Long, maxSize: Int): ByteArray? {
        val cacheFile = thumbCacheFile(uriString, timeUs, maxSize)
        if (cacheFile.exists()) return cacheFile.readBytes()
        val uri = Uri.parse(uriString)
        val mime = context.contentResolver.getType(uri) ?: guessMime(uriString)
        val bitmap = retrying {
            if (mime?.startsWith("image/") == true) {
                decodeImage(uri, maxSize)
            } else {
                videoFrame(uriString, uri, timeUs, maxSize)
            }
        } ?: return null
        val bytes = ByteArrayOutputStream().use {
            bitmap.compress(Bitmap.CompressFormat.JPEG, 80, it)
            it.toByteArray()
        }
        bitmap.recycle()
        runCatching { cacheFile.writeBytes(bytes) }
        return bytes
    }

    private fun videoFrame(key: String, uri: Uri, timeUs: Long, maxSize: Int): Bitmap? {
        val r = synchronized(retrievers) {
            retrievers.get(key) ?: MediaMetadataRetriever().also {
                it.setDataSource(context, uri)
                retrievers.put(key, it)
            }
        }
        synchronized(r) {
            val w = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: return null
            val h = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: return null
            val rotation = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
            val (dw, dh) = if (rotation % 180 == 0) w to h else h to w
            val scale = maxSize.toDouble() / max(dw, dh)
            val option = MediaMetadataRetriever.OPTION_CLOSEST_SYNC
            return if (Build.VERSION.SDK_INT >= 27) {
                r.getScaledFrameAtTime(timeUs, option, max(1, (dw * scale).roundToInt()), max(1, (dh * scale).roundToInt()))
            } else {
                r.getFrameAtTime(timeUs, option)?.let { scaled(it, maxSize) }
            }
        }
    }

    private fun decodeImage(uri: Uri, maxSize: Int): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        context.contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, bounds) }
        var sample = 1
        while (max(bounds.outWidth, bounds.outHeight) / (sample * 2) >= maxSize) sample *= 2
        val options = BitmapFactory.Options().apply { inSampleSize = sample }
        val bitmap = context.contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, options) } ?: return null
        return scaled(bitmap, maxSize)
    }

    private fun scaled(bitmap: Bitmap, maxSize: Int): Bitmap {
        val longest = max(bitmap.width, bitmap.height)
        if (longest <= maxSize) return bitmap
        val s = maxSize.toDouble() / longest
        val out = Bitmap.createScaledBitmap(bitmap, max(1, (bitmap.width * s).roundToInt()), max(1, (bitmap.height * s).roundToInt()), true)
        if (out !== bitmap) bitmap.recycle()
        return out
    }

    private fun thumbCacheFile(uri: String, timeUs: Long, maxSize: Int): File {
        val dir = File(context.cacheDir, "jve_thumbs").apply { mkdirs() }
        val key = "%08x_%d_%d".format(uri.hashCode(), timeUs / 1000, maxSize)
        return File(dir, "$key.jpg")
    }

    /**
     * Saves the exact frame at [timeUs] as a JPEG in app storage (for freeze
     * frames) and returns its file URI and size.
     */
    fun extractFrame(uriString: String, timeUs: Long, maxSide: Int): Map<String, Any?> = retrying {
        val uri = Uri.parse(uriString)
        val r = MediaMetadataRetriever()
        try {
            r.setDataSource(context, uri)
            val w = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0
            val h = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0
            val rotation = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
            val (dw, dh) = if (rotation % 180 == 0) w to h else h to w
            val scale = minOf(1.0, maxSide.toDouble() / max(1, max(dw, dh)))
            val bitmap = if (Build.VERSION.SDK_INT >= 27) {
                r.getScaledFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST, max(2, (dw * scale).roundToInt()), max(2, (dh * scale).roundToInt()))
            } else {
                r.getFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST)
            } ?: error("No frame at $timeUs")
            val dir = File(context.filesDir, "jve_media").apply { mkdirs() }
            val file = File(dir, "frame_%08x_%d.jpg".format(uriString.hashCode(), timeUs))
            file.outputStream().use { bitmap.compress(Bitmap.CompressFormat.JPEG, 95, it) }
            val result = mapOf("uri" to Uri.fromFile(file).toString(), "width" to bitmap.width, "height" to bitmap.height)
            bitmap.recycle()
            result
        } finally {
            r.release()
        }
    }

    /** Copies an exported file into the shared Movies collection. */
    fun saveToGallery(path: String, displayName: String): String {
        val source = File(path)
        if (source.extension.equals("gif", ignoreCase = true)) return saveImageToGallery(source, displayName, "image/gif")
        if (Build.VERSION.SDK_INT >= 29) {
            val resolver = context.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Video.Media.DISPLAY_NAME, "$displayName.mp4")
                put(MediaStore.Video.Media.MIME_TYPE, "video/mp4")
                put(MediaStore.Video.Media.RELATIVE_PATH, "${Environment.DIRECTORY_MOVIES}/Just Video Editor")
                put(MediaStore.Video.Media.IS_PENDING, 1)
            }
            val collection = MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
            val target = resolver.insert(collection, values) ?: error("Could not create gallery entry")
            resolver.openOutputStream(target)?.use { out -> source.inputStream().use { it.copyTo(out) } }
            values.clear()
            values.put(MediaStore.Video.Media.IS_PENDING, 0)
            resolver.update(target, values, null, null)
            return target.toString()
        }
        val dir = context.getExternalFilesDir(Environment.DIRECTORY_MOVIES) ?: context.filesDir
        val target = File(dir, "$displayName.mp4")
        source.copyTo(target, overwrite = true)
        return Uri.fromFile(target).toString()
    }

    private fun saveImageToGallery(source: File, displayName: String, mime: String): String {
        val ext = source.extension
        if (Build.VERSION.SDK_INT >= 29) {
            val resolver = context.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, "$displayName.$ext")
                put(MediaStore.Images.Media.MIME_TYPE, mime)
                put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/Just Video Editor")
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
            val collection = MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
            val target = resolver.insert(collection, values) ?: error("Could not create gallery entry")
            resolver.openOutputStream(target)?.use { out -> source.inputStream().use { it.copyTo(out) } }
            values.clear()
            values.put(MediaStore.Images.Media.IS_PENDING, 0)
            resolver.update(target, values, null, null)
            return target.toString()
        }
        val dir = context.getExternalFilesDir(Environment.DIRECTORY_PICTURES) ?: context.filesDir
        val target = File(dir, "$displayName.$ext")
        source.copyTo(target, overwrite = true)
        return Uri.fromFile(target).toString()
    }

    fun release() {
        synchronized(retrievers) { retrievers.evictAll() }
    }

    private fun nameAndSize(uri: Uri): Pair<String?, Long> {
        if (uri.scheme == "file") {
            val f = File(uri.path ?: "")
            return f.name to f.length()
        }
        return runCatching {
            context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
                if (!c.moveToFirst()) return@use null to 0L
                val name = c.getColumnIndex(OpenableColumns.DISPLAY_NAME).takeIf { it >= 0 }?.let(c::getString)
                val size = c.getColumnIndex(OpenableColumns.SIZE).takeIf { it >= 0 }?.let(c::getLong) ?: 0L
                name to size
            } ?: (null to 0L)
        }.getOrDefault(null to 0L)
    }

    private fun guessMime(uri: String): String? {
        val ext = uri.substringAfterLast('.', "").lowercase()
        return when (ext) {
            "jpg", "jpeg" -> "image/jpeg"
            "png" -> "image/png"
            "webp" -> "image/webp"
            "heic", "heif" -> "image/heif"
            "mp4", "m4v" -> "video/mp4"
            "mov" -> "video/quicktime"
            "webm" -> "video/webm"
            "mkv" -> "video/x-matroska"
            "mp3" -> "audio/mpeg"
            "m4a", "aac" -> "audio/mp4"
            "wav" -> "audio/wav"
            "ogg", "opus" -> "audio/ogg"
            "flac" -> "audio/flac"
            else -> null
        }
    }
}
