package dev.livephoto.kit

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ImageDecoder
import android.graphics.PixelFormat
import android.graphics.PorterDuff
import android.media.MediaExtractor
import android.media.MediaFormat
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import androidx.exifinterface.media.ExifInterface
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.transformer.Composition
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.Transformer
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile

/** Creates disposable browser-compatible upload files. Album exports continue to keep their originals. */
internal class EssMediaNormalizer(private val context: Context) {
    private val thread = HandlerThread("live-photo-ess-codec").apply { start() }
    private val worker = Handler(thread.looper)
    private val main = Handler(Looper.getMainLooper())
    private val jobs = mutableMapOf<String, Job>() // owned by the channel thread

    private class Job(val id: String, val reply: MethodChannel.Result) {
        @Volatile var cancelled = false
        // The codec worker owns the transformer and every write to the output.
        var transformer: Transformer? = null
        var ownedOutput: File? = null
        var finished = false
    }

    fun normalize(call: MethodCall, reply: MethodChannel.Result) {
        val id = call.argument<String>("jobId")
        val source = call.argument<String>("sourcePath")
        val output = call.argument<String>("outputPath")
        val role = call.argument<String>("role")
        if (id.isNullOrBlank() || jobs.containsKey(id) || source.isNullOrBlank() ||
            output.isNullOrBlank() || (role != "image" && role != "video")) {
            reply.error("invalid_argument", "上传格式转换参数无效", null)
            return
        }
        val job = Job(id, reply)
        jobs[id] = job
        worker.post {
            try {
                val src = File(source).canonicalFile
                val dst = File(output).canonicalFile
                val dir = dst.parentFile ?: throw IOException()
                require(dir.name.startsWith("ess_media_") && dir.isDirectory &&
                    (dir.parentFile == context.cacheDir.canonicalFile ||
                     dir.parentFile == context.codeCacheDir.canonicalFile))
                require(src.isFile && src != dst && !dst.exists() &&
                    dst.extension == if (role == "image") "jpg" else "mp4")
                if (job.cancelled) { finish(job, null); return@post }
                val tracks = if (role == "video") videoTracks(src) else null
                val original = if (tracks == null) isJpeg(src) else isMp4(src) && tracks.compatible
                if (original) { finish(job, "original"); return@post }
                check(dst.createNewFile())
                job.ownedOutput = dst
                if (tracks == null) {
                    writeJpeg(src, dst)
                    check(isJpeg(dst))
                    finish(job, "converted")
                } else {
                    exportVideo(job, src, dst, tracks)
                }
            } catch (_: Exception) {
                finish(job, null)
            } catch (_: OutOfMemoryError) {
                finish(job, null)
            }
        }
    }

    fun cancel(id: String) {
        val job = jobs[id] ?: return
        job.cancelled = true
        worker.post {
            if (job.transformer != null) finish(job, null)
        }
    }

    fun close() {
        jobs.keys.toList().forEach(::cancel)
        thread.quitSafely()
    }

    private fun finish(job: Job, status: String?) {
        if (job.finished) return
        job.finished = true
        if (status == null || job.cancelled) {
            // cancel() releases an active encoder synchronously on its application looper.
            runCatching { job.transformer?.cancel() }
            job.ownedOutput?.delete()
        }
        job.transformer = null
        main.post {
            jobs.remove(job.id)
            when {
                job.cancelled -> job.reply.error("cancelled", "已取消转换", null)
                status == null -> job.reply.error("conversion_failed", "媒体无法转换为上传格式", null)
                else -> job.reply.success(status)
            }
        }
    }

    private fun exportVideo(job: Job, src: File, dst: File, tracks: VideoTracks) {
        val media = EditedMediaItem.Builder(MediaItem.fromUri(Uri.fromFile(src))).build()
        val composition = Composition.Builder(EditedMediaItemSequence(media))
            .apply {
                if (tracks.isHdr) setHdrMode(Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL)
            }.build()
        val transformer = Transformer.Builder(context)
            .setLooper(thread.looper)
            .setVideoMimeType(MimeTypes.VIDEO_H264)
            .setAudioMimeType(MimeTypes.AUDIO_AAC)
            .addListener(object : Transformer.Listener {
                override fun onCompleted(composition: Composition, result: ExportResult) {
                    val valid = runCatching {
                        val out = videoTracks(dst)
                        isMp4(dst) && out.compatible && out.hasAudio == tracks.hasAudio
                    }.getOrDefault(false)
                    finish(job, if (valid) "converted" else null)
                }
                override fun onError(composition: Composition, result: ExportResult, error: ExportException) {
                    finish(job, null)
                }
            }).build()
        job.transformer = transformer
        transformer.start(composition, dst.path)
    }

    private data class VideoTracks(val compatible: Boolean, val hasAudio: Boolean, val isHdr: Boolean)

    private fun videoTracks(file: File): VideoTracks {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(file.path)
            val formats = (0 until extractor.trackCount).map { extractor.getTrackFormat(it) }
            val types = formats.mapNotNull { it.getString(MediaFormat.KEY_MIME) }
            val video = types.filter { it.startsWith("video/") }
            val audio = types.filter { it.startsWith("audio/") }
            require(video.isNotEmpty())
            val hdr = formats.any {
                it.containsKey(MediaFormat.KEY_COLOR_TRANSFER) &&
                    it.getInteger(MediaFormat.KEY_COLOR_TRANSFER) in setOf(
                        MediaFormat.COLOR_TRANSFER_ST2084, MediaFormat.COLOR_TRANSFER_HLG)
            }
            return VideoTracks(!hdr && video.all { it == MimeTypes.VIDEO_H264 } &&
                audio.all { it == MimeTypes.AUDIO_AAC }, audio.isNotEmpty(), hdr)
        } finally {
            extractor.release()
        }
    }

    // MOV also typically contains an ftyp atom; require an MP4 major brand.
    private fun isMp4(file: File): Boolean = RandomAccessFile(file, "r").use { input ->
        if (input.length() < 16) return false
        val boxSize = input.readInt().toLong() and 0xffffffffL
        if (boxSize !in 16..input.length() || input.readInt() != 0x66747970) return false
        val brand = ByteArray(4)
        input.readFully(brand)
        String(brand, Charsets.US_ASCII) in setOf("isom", "iso2", "iso3", "iso4", "iso5", "iso6", "mp41", "mp42", "avc1", "M4V ")
    }

    private fun isJpeg(file: File): Boolean {
        RandomAccessFile(file, "r").use {
            if (it.length() < 4 || it.readUnsignedShort() != 0xffd8) return false
            it.seek(it.length() - 2)
            if (it.readUnsignedShort() != 0xffd9) return false
        }
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.path, bounds)
        return bounds.outMimeType == "image/jpeg" && bounds.outWidth > 0 && bounds.outHeight > 0
    }

    private fun writeJpeg(src: File, dst: File) {
        val bitmap = if (Build.VERSION.SDK_INT >= 28) {
            ImageDecoder.decodeBitmap(ImageDecoder.createSource(src)) { decoder, _, _ ->
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                decoder.setPostProcessor { canvas ->
                    canvas.drawColor(Color.WHITE, PorterDuff.Mode.DST_OVER)
                    PixelFormat.OPAQUE
                }
            }
        } else {
            BitmapFactory.decodeFile(src.path, BitmapFactory.Options().apply { inMutable = true })
                ?.apply { if (hasAlpha()) Canvas(this).drawColor(Color.WHITE, PorterDuff.Mode.DST_OVER) }
                ?: throw IOException()
        }
        try {
            dst.outputStream().use { check(bitmap.compress(Bitmap.CompressFormat.JPEG, 90, it)) }
        } finally {
            bitmap.recycle()
        }
        // ImageDecoder applies EXIF rotation/mirroring; older BitmapFactory does not.
        if (Build.VERSION.SDK_INT < 28) {
            val orientation = runCatching { ExifInterface(src).getAttributeInt(
                ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL) }
                .getOrDefault(ExifInterface.ORIENTATION_NORMAL)
            if (orientation in 2..8) {
                ExifInterface(dst).apply { setAttribute(ExifInterface.TAG_ORIENTATION, orientation.toString()); saveAttributes() }
            }
        }
    }
}
