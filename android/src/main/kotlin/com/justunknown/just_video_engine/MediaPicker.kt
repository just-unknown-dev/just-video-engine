package com.justunknown.just_video_engine

import android.app.Activity
import android.content.Intent
import android.net.Uri
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import io.flutter.plugin.common.PluginRegistry

/**
 * System pickers that return `content://` URIs without copying files.
 *
 * Photos and videos use the Android photo picker; audio (and anything when
 * the photo picker is unavailable) uses the document picker. Read access is
 * persisted so projects keep working after a restart.
 */
internal class MediaPicker : PluginRegistry.ActivityResultListener {
    private var activity: Activity? = null
    private var pending: ((List<Uri>) -> Unit)? = null
    private var pendingParser: ((Int, Intent?) -> List<Uri>)? = null

    fun attach(activity: Activity?) {
        this.activity = activity
    }

    fun pick(video: Boolean, image: Boolean, audio: Boolean, multiple: Boolean, onResult: (List<Uri>?) -> Unit) {
        val activity = activity ?: return onResult(null)
        if (pending != null) return onResult(null)

        val visualOnly = !audio && (video || image)
        val intent: Intent
        if (visualOnly && ActivityResultContracts.PickVisualMedia.isPhotoPickerAvailable(activity)) {
            val type = when {
                video && image -> ActivityResultContracts.PickVisualMedia.ImageAndVideo
                video -> ActivityResultContracts.PickVisualMedia.VideoOnly
                else -> ActivityResultContracts.PickVisualMedia.ImageOnly
            }
            val request = PickVisualMediaRequest.Builder().setMediaType(type).build()
            if (multiple) {
                val contract = ActivityResultContracts.PickMultipleVisualMedia(MAX_ITEMS)
                intent = contract.createIntent(activity, request)
                pendingParser = { code, data -> contract.parseResult(code, data) }
            } else {
                val contract = ActivityResultContracts.PickVisualMedia()
                intent = contract.createIntent(activity, request)
                pendingParser = { code, data -> listOfNotNull(contract.parseResult(code, data)) }
            }
        } else {
            val types = buildList {
                if (video) add("video/*")
                if (image) add("image/*")
                if (audio) add("audio/*")
            }.toTypedArray()
            intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = if (types.size == 1) types[0] else "*/*"
                putExtra(Intent.EXTRA_MIME_TYPES, types)
                putExtra(Intent.EXTRA_ALLOW_MULTIPLE, multiple)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
            }
            pendingParser = { code, data -> documentUris(code, data) }
        }
        pending = { uris -> onResult(uris) }
        activity.startActivityForResult(intent, REQUEST_CODE)
    }

    /** Any single document (for files without a media MIME type, such as LUTs). */
    fun pickDocument(onResult: (Uri?) -> Unit) {
        val activity = activity ?: return onResult(null)
        if (pending != null) return onResult(null)
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
        }
        pendingParser = { code, data -> documentUris(code, data) }
        pending = { uris -> onResult(uris.firstOrNull()) }
        activity.startActivityForResult(intent, REQUEST_CODE)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_CODE) return false
        val callback = pending
        val parser = pendingParser
        pending = null
        pendingParser = null
        val uris = if (resultCode == Activity.RESULT_OK && parser != null) parser(resultCode, data) else emptyList()
        uris.forEach(::persist)
        callback?.invoke(uris)
        return true
    }

    private fun documentUris(resultCode: Int, data: Intent?): List<Uri> {
        if (resultCode != Activity.RESULT_OK || data == null) return emptyList()
        val clip = data.clipData
        if (clip != null) return List(clip.itemCount) { clip.getItemAt(it).uri }
        return listOfNotNull(data.data)
    }

    private fun persist(uri: Uri) {
        val resolver = activity?.contentResolver ?: return
        runCatching { resolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
    }

    companion object {
        private const val REQUEST_CODE = 0x4A56
        private const val MAX_ITEMS = 50
    }
}
