package dev.livephoto.kit

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ImageDecoder
import android.graphics.Matrix
import android.graphics.PixelFormat
import android.graphics.PorterDuff
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import androidx.exifinterface.media.ExifInterface
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.effect.Presentation
import androidx.media3.transformer.Composition
import androidx.media3.transformer.DefaultEncoderFactory
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import kotlin.math.min
import kotlin.math.sqrt

/** Local delivery only. No upload conversion, ticket requests or mutation of source files. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class LocalMediaProcessor(private val context: Context) {
    private val thread = HandlerThread("photo-kit-local-encode").apply { start() }
    private val worker = Handler(thread.looper)
    private val main = Handler(Looper.getMainLooper())
    private val running = mutableSetOf<Job>()
    @Volatile private var closed = false

    private inner class Job(val reply: MethodChannel.Result) {
        var output: File? = null
        var transformer: Transformer? = null

        fun finish(metadata: Map<String, Any>?) {
            if (!running.remove(this)) return
            if (metadata == null || closed) {
                runCatching { transformer?.cancel() }
                output?.delete()
            }
            transformer = null
            if (!closed) main.post {
                if (metadata == null) reply.error("conversion_failed", "无法处理媒体文件，请重试", null)
                else reply.success(metadata)
            }
        }

        fun attempt(action: () -> Unit) {
            try {
                if (closed) finish(null) else action()
            } catch (_: Exception) {
                finish(null)
            } catch (_: OutOfMemoryError) {
                finish(null)
            }
        }
    }

    fun close() {
        closed = true
        worker.post {
            running.toList().forEach { it.finish(null) }
            thread.quitSafely()
        }
    }

    fun prepare(call: MethodCall, reply: MethodChannel.Result) {
        worker.post {
            val job = Job(reply)
            running.add(job)
            job.attempt {
                val video = requireNotNull(call.argument<Boolean>("isVideo"))
                val source = privateMedia(context, call.argument("sourcePath"))
                val dest = File(LocalPairSource.resolveDataAlias(requireNotNull(call.argument<String>("outputPath")),
                    File(context.applicationInfo.dataDir)))
                require(dest.extension == (if (video) "mp4" else "jpg"))
                requireDraft(context, dest)
                check(dest.createNewFile())
                job.output = dest
                val maxBytes = call.argument<Number>("maxBytes")?.toLong() ?: 0L
                require(maxBytes >= 0)
                if (video) {
                    val input = videoInfo(source)
                    val (rate, longSide) = when (call.argument<String>("videoQuality") ?: "medium") {
                        "high" -> 5_000_000 to 1920
                        "medium" -> 2_000_000 to 1280
                        "low" -> 800_000 to 854
                        else -> throw IllegalArgumentException()
                    }
                    val bitrate = CameraSessionPolicy.videoBitrate(
                        rate, input.durationMs, maxBytes, if (input.audio) 128_000 else 0)
                    exportVideo(job, source, dest, input, longSide, bitrate, maxBytes)
                } else {
                    val quality = call.argument<Int>("imageQuality") ?: 90
                    require(quality in 1..100)
                    val width = call.argument<Number>("maxWidth")?.toInt() ?: Int.MAX_VALUE
                    val height = call.argument<Number>("maxHeight")?.toInt() ?: Int.MAX_VALUE
                    val image = decodeUpright(source, width, height)
                    job.finish(encodeJpeg(image, dest, quality, maxBytes))
                }
            }
        }
    }

    private fun encodeJpeg(image: Bitmap, dest: File, quality: Int, maxBytes: Long): Map<String, Any> {
        var current = image
        try {
            var q = quality
            repeat(12) {
                check(!closed)
                dest.outputStream().use { stream ->
                    check(current.compress(Bitmap.CompressFormat.JPEG, q, stream))
                }
                val length = dest.length()
                check(length > 0)
                // Dart enforces the final byte cap, including impossible budgets.
                if (maxBytes == 0L || length <= maxBytes || it == 11) return mapOf(
                    "width" to current.width, "height" to current.height)
                if (q > 50 && length / 2 < maxBytes) {
                    q = (q - 12).coerceAtLeast(50)
                } else {
                    val scale = (0.9 * sqrt(maxBytes.toDouble() / length)).coerceIn(0.25, 0.85)
                    val next = scaled(current, scale)
                    if (next === current) return mapOf("width" to current.width, "height" to current.height)
                    current = next
                }
            }
            error("JPEG conversion failed")
        } finally {
            current.recycle()
        }
    }

    private data class VideoInfo(
        val width: Int, val height: Int, val rotation: Int, val durationMs: Long,
        val audio: Boolean, val hdr: Boolean, val mime: String
    )

    private fun videoInfo(file: File): VideoInfo {
        val reader = MediaMetadataRetriever()
        val duration: Long
        val rotation: Int
        try {
            reader.setDataSource(file.path)
            duration = reader.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0
            rotation = reader.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
        } finally { reader.release() }
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(file.path)
            val tracks = (0 until extractor.trackCount).map { extractor.getTrackFormat(it) }
            val video = tracks.first { it.getString(MediaFormat.KEY_MIME)?.startsWith("video/") == true }
            val width = video.getInteger(MediaFormat.KEY_WIDTH)
            val height = video.getInteger(MediaFormat.KEY_HEIGHT)
            require(width > 0 && height > 0 && duration > 0)
            val hdr = Build.VERSION.SDK_INT >= 24 && video.containsKey(MediaFormat.KEY_COLOR_TRANSFER) &&
                video.getInteger(MediaFormat.KEY_COLOR_TRANSFER) in setOf(
                    MediaFormat.COLOR_TRANSFER_ST2084, MediaFormat.COLOR_TRANSFER_HLG)
            val audio = tracks.any { it.getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true }
            return VideoInfo(width, height, rotation, duration, audio, hdr, video.getString(MediaFormat.KEY_MIME)!!)
        } finally { extractor.release() }
    }

    private fun exportVideo(job: Job, source: File, dest: File, input: VideoInfo, longSide: Int,
                            bitrate: Int, maxBytes: Long, retry: Boolean = false) {
        val rotated = input.rotation % 180 != 0
        val w = if (rotated) input.height else input.width
        val h = if (rotated) input.width else input.height
        val limit = min(longSide, when {
            bitrate < 350000 -> 480
            bitrate < 700000 -> 640
            bitrate < 1300000 -> 960
            else -> longSide
        })
        val scale = min(1.0, limit.toDouble() / maxOf(w, h))
        fun even(size: Int) = ((size * scale / 2).toInt() * 2).coerceAtLeast(2)
        val resize = Presentation.createForWidthAndHeight(even(w), even(h), Presentation.LAYOUT_SCALE_TO_FIT)
        val item = EditedMediaItem.Builder(MediaItem.fromUri(Uri.fromFile(source)))
            .setEffects(Effects(emptyList(), listOf(resize))).build()
        val composition = Composition.Builder(EditedMediaItemSequence(item)).apply {
            if (input.hdr) setHdrMode(Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL)
        }.build()
        val encoder = DefaultEncoderFactory.Builder(context)
            .setRequestedVideoEncoderSettings(VideoEncoderSettings.Builder().setBitrate(bitrate).build()).build()
        val transformer = Transformer.Builder(context).setLooper(thread.looper)
            .setVideoMimeType(MimeTypes.VIDEO_H264)
            .setAudioMimeType(MimeTypes.AUDIO_AAC)
            .setEncoderFactory(encoder)
            .addListener(object : Transformer.Listener {
                override fun onError(composition: Composition, result: ExportResult, error: ExportException) {
                    job.finish(null)
                }

                override fun onCompleted(composition: Composition, result: ExportResult) {
                    job.transformer = null
                    job.attempt {
                        val length = dest.length()
                        check(length > 0)
                        if (!retry && maxBytes in 1 until length && bitrate > 96000) {
                            val lower = (bitrate * 0.8 * maxBytes / length).toInt().coerceAtLeast(96000)
                            // Reuse only the job's private reservation. Clear the first export first.
                            dest.outputStream().close()
                            exportVideo(job, source, dest, input, limit * 3 / 4, lower, maxBytes, true)
                        } else {
                            val out = videoInfo(dest)
                            check(out.mime == MimeTypes.VIDEO_H264 && out.audio == input.audio)
                            job.finish(mapOf("width" to out.width, "height" to out.height,
                                "durationMs" to out.durationMs, "hasAudio" to out.audio,
                                "rotationDegrees" to out.rotation))
                        }
                    }
                }
            }).build()
        job.transformer = transformer
        transformer.start(composition, dest.path)
    }

    companion object {
        fun privateMedia(context: Context, path: String?): File {
            val data = File(context.applicationInfo.dataDir)
            val roots = LocalPairSource.allowedRoots(data, context.filesDir, context.cacheDir)
            val resolved = LocalPairSource.resolveDataAlias(requireNotNull(path), data)
            return LocalPairSource.prepare(resolved, roots, Long.MAX_VALUE,
                LocalPairSource.Expected(null, null), AndroidLocalPairAccess()).file
        }

        fun requireDraft(context: Context, file: File) {
            val root = File(context.filesDir.canonicalFile, "exports/.photo_kit_drafts")
            val actual = file.canonicalFile
            require(actual == file && actual.path.startsWith(root.path + File.separator))
            val session = File(root, actual.relativeTo(root).path.substringBefore(File.separator))
            val owner = File(session, ".owner.json")
            require(session.name.startsWith("session_") && owner.canonicalFile == owner &&
                owner.isFile && owner.length() in 1..4096)
        }

        private fun scaled(bitmap: Bitmap, scale: Double): Bitmap {
            val out = Bitmap.createScaledBitmap(bitmap, (bitmap.width * scale).toInt().coerceAtLeast(1),
                (bitmap.height * scale).toInt().coerceAtLeast(1), true)
            if (out !== bitmap) bitmap.recycle()
            return out
        }

        /** Bound the decode before allocating pixels, and rotate exactly once on all API levels. */
        fun decodeUpright(file: File, maxWidth: Int, maxHeight: Int): Bitmap {
            require(maxWidth > 0 && maxHeight > 0)
            fun factor(w: Int, h: Int): Double {
                require(w > 0 && h > 0)
                return minOf(1.0, maxWidth.toDouble() / w, maxHeight.toDouble() / h,
                    sqrt(16_000_000.0 / w / h))
            }
            if (Build.VERSION.SDK_INT >= 28) {
                return ImageDecoder.decodeBitmap(ImageDecoder.createSource(file)) { decoder, info, _ ->
                    val size = info.size
                    val f = factor(size.width, size.height)
                    decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                    decoder.setTargetSize((size.width * f).toInt().coerceAtLeast(1),
                        (size.height * f).toInt().coerceAtLeast(1))
                    decoder.setPostProcessor { canvas ->
                        canvas.drawColor(Color.WHITE, PorterDuff.Mode.DST_OVER)
                        PixelFormat.OPAQUE
                    }
                }
            }
            val exif = runCatching { ExifInterface(file) }.getOrNull()
            val angle = exif?.rotationDegrees ?: 0
            val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(file.path, opts)
            val f = if (angle % 180 == 0) factor(opts.outWidth, opts.outHeight)
                else factor(opts.outHeight, opts.outWidth)
            opts.inJustDecodeBounds = false
            opts.inMutable = true
            opts.inSampleSize = Integer.highestOneBit((1.0 / f).toInt())
            val bitmap = BitmapFactory.decodeFile(file.path, opts) ?: throw IOException()
            if (bitmap.hasAlpha()) Canvas(bitmap).drawColor(Color.WHITE, PorterDuff.Mode.DST_OVER)
            val transform = Matrix().apply {
                if (exif?.isFlipped == true) postScale(-1f, 1f)
                postRotate(angle.toFloat())
            }
            val upright = Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, transform, true)
            if (bitmap !== upright) bitmap.recycle()
            return scaled(upright, factor(upright.width, upright.height))
        }
    }
}
