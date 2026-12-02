package dev.livephoto.kit

import android.content.ContentUris
import android.content.Context
import android.provider.MediaStore
import java.io.File
import java.io.IOException

/** Read the user-visible still representation without requesting original location metadata. */
internal fun exportCurrentAlbumImage(context: Context, assetId: String?, destination: String?): Map<String, Any> {
    val id = assetId?.toLongOrNull()?.takeIf { it > 0 } ?: throw IOException("无效的媒体标识")
    val dir = destination?.let(::File) ?: throw IOException("缺少照片目录")
    val drafts = File(context.filesDir.canonicalFile, "exports/.photo_kit_drafts")
    val session = dir.parentFile
    require(dir == dir.canonicalFile && dir.isDirectory && dir.name.startsWith("album_image_") &&
            session?.parentFile == drafts && session.name.startsWith("session_")) { "照片草稿目录无效" }
    val uri = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, id)
    val columns = arrayOf(MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.MIME_TYPE)
    val (name, mime) = context.contentResolver.query(uri, columns, null, null, null)?.use { cursor ->
        if (!cursor.moveToFirst()) throw IOException("照片已移除")
        Pair(cursor.getString(0), cursor.getString(1) ?: "")
    } ?: throw IOException("照片不可读取")
    require(mime.startsWith("image/") && !mime.equals("image/gif", true)) { "不支持此图片格式" }
    val extension = android.webkit.MimeTypeMap.getSingleton().getExtensionFromMimeType(mime)
        ?: name?.substringAfterLast('.', "")?.takeIf { it.matches(Regex("[A-Za-z0-9]{1,8}")) } ?: "img"
    val output = File.createTempFile("image-", ".$extension", dir)
    try {
        val bytes = context.contentResolver.openInputStream(uri)?.use { input ->
            output.outputStream().use { input.copyTo(it) }
        } ?: throw IOException("无法读取照片")
        check(bytes > 0 && bytes == output.length()) { "照片内容为空或不完整" }
        return mapOf("path" to output.path, "name" to (name ?: output.name), "mimeType" to mime, "bytes" to bytes)
    } catch (error: Exception) {
        output.delete()
        throw error
    }
}
