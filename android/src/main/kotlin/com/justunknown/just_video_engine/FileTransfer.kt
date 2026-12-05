package com.justunknown.just_video_engine

import android.app.Activity
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import androidx.core.content.FileProvider
import java.io.File

/** FileProvider of its own, so it never clashes with one the app declares. */
class JveFileProvider : FileProvider()

/** Moving files in and out of the app: copies, Downloads and the share sheet. */
internal class FileTransfer(private val context: Context) {

    /** Copies any readable [uri] (content or file) to [path]; returns the byte count. */
    fun copyToFile(uri: String, path: String): Long {
        val target = File(path)
        target.parentFile?.mkdirs()
        val tmp = File("$path.part")
        val input = context.contentResolver.openInputStream(Uri.parse(uri)) ?: error("Cannot read $uri")
        val bytes = input.use { i -> tmp.outputStream().use { o -> i.copyTo(o, 1 shl 16) } }
        if (target.exists()) target.delete()
        check(tmp.renameTo(target)) { "Cannot write $path" }
        return bytes
    }

    /** Copies [path] into Downloads/Just Video Editor; returns its URI. */
    fun saveToDownloads(path: String, displayName: String, mimeType: String): String {
        val source = File(path)
        if (Build.VERSION.SDK_INT >= 29) {
            val resolver = context.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, displayName)
                put(MediaStore.Downloads.MIME_TYPE, mimeType)
                put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/Just Video Editor")
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val collection = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
            val target = resolver.insert(collection, values) ?: error("Could not create the download")
            try {
                resolver.openOutputStream(target)!!.use { out -> source.inputStream().use { it.copyTo(out, 1 shl 16) } }
            } catch (e: Exception) {
                resolver.delete(target, null, null)
                throw e
            }
            values.clear()
            values.put(MediaStore.Downloads.IS_PENDING, 0)
            resolver.update(target, values, null, null)
            return target.toString()
        }
        val dir = context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: context.filesDir
        val target = File(dir, displayName)
        source.copyTo(target, overwrite = true)
        return Uri.fromFile(target).toString()
    }

    /** Opens the share sheet for a file in the app's cache or files directory. */
    fun share(activity: Activity?, path: String, mimeType: String, title: String?) {
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.jve.files", File(path))
        val send = Intent(Intent.ACTION_SEND).apply {
            type = mimeType
            putExtra(Intent.EXTRA_STREAM, uri)
            if (title != null) putExtra(Intent.EXTRA_SUBJECT, title)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val chooser = Intent.createChooser(send, title)
        if (activity != null) {
            activity.startActivity(chooser)
        } else {
            context.startActivity(chooser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        }
    }
}
