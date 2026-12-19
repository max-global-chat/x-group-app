package dev.xgroup.app

import android.content.ContentValues
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Save-to-Gallery (default ON): received photos/audio/video are
 * inserted into Android MediaStore under the "X Group" album
 * (Pictures/X Group, Music/X Group, Movies/X Group), like
 * WhatsApp. Scoped storage: an app inserting its OWN media
 * needs no permission on Android 10+. When the user turns the
 * setting OFF, Dart never calls this channel and media stays
 * in private app storage only.
 */
class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.xgroup.app/gallery")
            .setMethodCallHandler { call, result ->
                if (call.method != "saveToGallery") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                try {
                    val bytes = call.argument<ByteArray>("bytes")
                    val fileName = call.argument<String>("fileName") ?: "file"
                    val mimeType = call.argument<String>("mimeType")
                        ?: "application/octet-stream"
                    val album = call.argument<String>("album") ?: "X Group"
                    val kind = call.argument<String>("kind") ?: "photo"
                    if (bytes == null) {
                        result.error("bad_args", "bytes missing", null)
                        return@setMethodCallHandler
                    }
                    result.success(saveToGallery(bytes, fileName, mimeType, album, kind))
                } catch (e: Exception) {
                    result.error("gallery_failed", e.message, null)
                }
            }
    }

    private fun saveToGallery(
        bytes: ByteArray,
        fileName: String,
        mimeType: String,
        album: String,
        kind: String,
    ): String? {
        val (collection, relativeDir) = when (kind) {
            "audio" -> MediaStore.Audio.Media.EXTERNAL_CONTENT_URI to
                "${Environment.DIRECTORY_MUSIC}/$album"
            "video" -> MediaStore.Video.Media.EXTERNAL_CONTENT_URI to
                "${Environment.DIRECTORY_MOVIES}/$album"
            else -> MediaStore.Images.Media.EXTERNAL_CONTENT_URI to
                "${Environment.DIRECTORY_PICTURES}/$album"
        }
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
            put(MediaStore.MediaColumns.MIME_TYPE, mimeType)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                put(MediaStore.MediaColumns.RELATIVE_PATH, relativeDir)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
        }
        val uri = contentResolver.insert(collection, values) ?: return null
        try {
            contentResolver.openOutputStream(uri)?.use { it.write(bytes) }
                ?: return null
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                values.clear()
                values.put(MediaStore.MediaColumns.IS_PENDING, 0)
                contentResolver.update(uri, values, null, null)
            }
        } catch (e: Exception) {
            try { contentResolver.delete(uri, null, null) } catch (_: Exception) {}
            throw e
        }
        return uri.toString()
    }
}
