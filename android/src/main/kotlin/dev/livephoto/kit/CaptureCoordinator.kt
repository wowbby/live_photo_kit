package dev.livephoto.kit

import android.Manifest
import android.app.Activity
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.ImageView
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.ExifInterface
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.system.Os
import android.system.OsConstants
import androidx.activity.result.ActivityResultLauncher
import androidx.activity.result.ActivityResultRegistryOwner
import androidx.activity.result.contract.ActivityResultContracts
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/** Owns one camera request. File work stays off the platform thread. */
internal class CaptureCoordinator(private val context: Context) : PluginRegistry.ActivityResultListener {
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val registryKey = "dev.livephoto.kit.capture.${UUID.randomUUID()}"
    private var binding: ActivityPluginBinding? = null
    private var launcher: ActivityResultLauncher<Intent>? = null
    private var pending: Capture? = null
    @Volatile private var closed = false
    private data class RecordedDraft(val cover: String, val movie: String, val source: LocalPairSource.Snapshot)
    private var lastRecordedDraft: RecordedDraft? = null

    fun openRecordedDraft(params: Map<*, *>): LocalPairSource.Opened? {
        val draft = lastRecordedDraft ?: return null
        if (closed || params["format"] != "video" || params["assetId"] != File(draft.movie).nameWithoutExtension ||
            params["stillPath"] != draft.cover || params["videoPath"] != draft.movie) return null
        return try { draft.source.openVerified() } catch (_: IOException) { null }
    }

    private class Capture(val path: String, val videoPath: String?, val mode: String, val limitMs: Long, val save: Boolean, val reply: MethodChannel.Result) {
        val id = UUID.randomUUID().toString()
        val requestCode = 0x5100 + (requestSequence.getAndIncrement() and 0x1fff)
        val state = CaptureRequestState()
        var staged: File? = null
        var stagedVideo: File? = null
        var videoDestination: File? = null
        var destination: File? = null
        var intent: Intent? = null
    }

    private var cover: FrameLayout? = null

    fun releaseCover(sourcePath: String? = null) {
        val shown = cover ?: return
        if (sourcePath != null && shown.tag != sourcePath) return
        (shown.parent as? ViewGroup)?.removeView(shown)
        cover = null
    }

    // The capture activity is separate from Flutter. Keep a downsampled still over
    // the receiving activity until Flutter paints the first editable image.
    private fun holdCover(job: Capture, image: Bitmap, height: Int) {
        val host = binding?.activity ?: return
        releaseCover()
        val shown = FrameLayout(host).apply {
            tag = job.path
            setBackgroundColor(Color.BLACK)
            addView(ImageView(host).apply {
                scaleType = if (host.window.decorView.width >= height)
                    ImageView.ScaleType.FIT_CENTER else ImageView.ScaleType.CENTER_CROP
                setImageBitmap(image)
            }, FrameLayout.LayoutParams(-1, height))
        }
        host.addContentView(shown, ViewGroup.LayoutParams(-1, -1))
        cover = shown
        main.postDelayed({ if (cover === shown) releaseCover() }, 2000)
    }

    private fun writePhoto(job: Capture, bytes: ByteArray, height: Int, complete: () -> Unit) {
        if (pending !== job || closed) return
        val width = context.resources.displayMetrics.widthPixels
        worker.execute {
            try {
                checkActive(job)
                val staged = requireNotNull(job.staged)
                staged.writeBytes(bytes)
                val image = runCatching { LocalMediaProcessor.decodeUpright(staged, width, height) }.getOrNull()
                main.post {
                    if (pending === job && !job.state.isCancelled) {
                        if (image != null) holdCover(job, image, height)
                        complete()
                    }
                }
            } catch (_: Exception) {
                main.post { if (pending === job) cancelPending("capture_failed", "无法保存拍摄草稿") }
            }
        }
    }

    fun attach(binding: ActivityPluginBinding) {
        this.binding = binding
        if (binding.activity !is ActivityResultRegistryOwner) binding.addActivityResultListener(this)
        pending?.let { register(it); launchWhenAttached(it) }
    }

    private fun register(job: Capture) {
        val owner = binding?.activity as? ActivityResultRegistryOwner ?: return
        if (job.state.isCancelled || launcher != null) return
        // A distinct key prevents a late cancelled result completing a newer capture.
        launcher = owner.activityResultRegistry.register("$registryKey.${job.id}",
            ActivityResultContracts.StartActivityForResult()) {
                if (pending === job) deliver(it.resultCode, it.data)
            }
    }

    fun detach(configurationChange: Boolean) {
        releaseCover()
        launcher?.unregister()
        launcher = null
        binding?.removeActivityResultListener(this)
        binding = null
        if (!configurationChange) cancelPending("activity_unavailable", "拍摄页面已关闭")
    }

    fun close() {
        closed = true
        lastRecordedDraft = null
        detach(false)
        // Already queued cleanup still runs; no worker remains after engine disposal.
        worker.shutdown()
    }

    fun capture(call: MethodCall, reply: MethodChannel.Result) {
        if (closed || binding == null) { reply.error("activity_unavailable", "拍照需要前台 Activity", null); return }
        if (pending != null) { reply.error("busy", "相机正在使用中", null); return }
        val path = call.argument<String>("destinationPath")
        if (path == null) { reply.error("invalid_argument", "缺少拍摄草稿路径", null); return }
        val mode = call.argument<String>("captureMode") ?: "photoOnly"
        val limit = call.argument<Number>("maxRecordingDurationMs")?.toLong() ?: 60_000L
        val videoPath = call.argument<String>("videoDestinationPath")
        val cameraSession = call.argument<Boolean>("cameraSession") == true
        val minimum = if (cameraSession) call.argument<Number>("minRecordingDurationMs")?.toLong() ?: 0L else 0L
        val highQuality = call.argument<String>("capturePreset") == "androidHigh"
        val maxLimit = if (highQuality) Int.MAX_VALUE.toLong() * 1000 else Int.MAX_VALUE.toLong()
        if (minimum < 0 || minimum > limit || mode !in setOf("photoOnly", "videoOnly", "photoAndVideo") ||
            (mode != "photoOnly" && (videoPath == null || limit !in 1..maxLimit))) {
            reply.error("invalid_argument", "拍摄模式、视频草稿或时长无效", null); return
        }
        val reviewVideo = call.argument<Boolean>("reviewVideo") == true
        val confirmText = call.argument<String>("confirmText")?.takeIf { it.isNotBlank() } ?: "使用"
        val job = Capture(path, videoPath, mode, limit, !cameraSession && call.argument<Boolean>("saveToAlbum") == true, reply)
        pending = job
        releaseCover()
        MediaCaptureActivity.beginVisit(job.id, if (cameraSession) { bytes, height, done ->
            writePhoto(job, bytes, height, done)
        } else null)
        try { register(job) }
        catch (e: Exception) { finishError(job, "capture_unavailable", e.message); return }
        worker.execute {
            try {
                val data = File(context.applicationInfo.dataDir)
                val cover = CaptureDestination.validate(path, data)
                if (mode != "photoOnly") {
                    require(CaptureDestination.validateVideo(videoPath, data).parentFile == cover.parentFile) { "拍摄草稿应位于同一会话" }
                }
                val root = ProcessWorkspace.get(context.cacheDir).camera
                checkActive(job)
                job.staged = File.createTempFile("capture-", ".jpg", root)
                if (mode != "photoOnly") job.stagedVideo = File.createTempFile("capture-", ".mp4", root)
                val intent = Intent(context, MediaCaptureActivity::class.java).apply {
                    putExtra("visit", job.id)
                    putExtra("photo", job.staged!!.path)
                    putExtra("movie", job.stagedVideo?.path)
                    putExtra("mode", job.mode)
                    putExtra("highQuality", highQuality)
                    putExtra("limit", job.limitMs)
                    if (cameraSession) {
                        putExtra("cameraSession", true)
                        putExtra("minimum", minimum)
                        if (call.argument<Boolean>("retake") == true) addFlags(Intent.FLAG_ACTIVITY_NO_ANIMATION)
                    }
                    putExtra("reviewVideo", reviewVideo)
                    putExtra("confirmText", confirmText)
                }
                main.post {
                    if (pending === job && !job.state.isCancelled) {
                        job.intent = intent
                        launchWhenAttached(job)
                    }
                }
            } catch (e: Exception) {
                cleanup(job, removeDestination = true)
                main.post { finishError(job, "capture_failed", e.message) }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun launchWhenAttached(job: Capture) {
        val host = binding?.activity ?: return
        val intent = job.intent ?: return
        if (pending !== job || !job.state.beginLaunch()) return
        try {
            val current = launcher
            if (current != null) current.launch(intent) else host.startActivityForResult(intent, job.requestCode)
        } catch (e: Exception) {
            cancelPending("capture_unavailable", "无法打开系统相机：${e.message}")
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != pending?.requestCode) return false
        deliver(resultCode, data)
        return true
    }

    private fun deliver(resultCode: Int, data: Intent?) {
        val job = pending ?: return
        if (!job.state.beginProcessing()) return
        worker.execute {
            if (resultCode != Activity.RESULT_OK) {
                cleanup(job, removeDestination = true)
                main.post {
                    if (pending === job && !job.state.isCancelled) {
                        clearPending()
                        val error = data?.getStringExtra("error")
                        if (error == null) job.reply.success(null)
                        else job.reply.error(data.getStringExtra("code") ?: "capture_failed", error, null)
                    }
                }
                return@execute
            }
            try {
                checkActive(job)
                val movie = data?.getBooleanExtra("recorded", false) == true
                val (target, result) = if (movie) finishVideo(job) else finishPhoto(job)
                val draft = if (movie) {
                    val source = LocalPairSource.prepare(target.path, arrayOf(File(context.applicationInfo.dataDir).canonicalFile),
                        Long.MAX_VALUE, LocalPairSource.Expected(target.length(), null), AndroidLocalPairAccess())
                    RecordedDraft(job.path, requireNotNull(job.videoPath), source)
                } else null
                var albumSaved = false
                var albumError: String? = null
                if (job.save) {
                    try {
                        saveToAlbum(target, if (movie) "video/mp4" else "image/jpeg") { checkActive(job) }
                        albumSaved = true
                    }
                    catch (e: Exception) { albumError = "拍摄内容已保留在本次草稿，但保存系统相册失败：${e.message}" }
                }
                checkActive(job)
                if (movie && data?.getBooleanExtra("videoReviewed", false) == true) result["videoReviewed"] = true
                result["albumSaved"] = albumSaved
                albumError?.let { result["albumSaveError"] = it }
                cleanup(job, removeDestination = false)
                main.post {
                    if (pending === job && !job.state.isCancelled) {
                        clearPending()
                        lastRecordedDraft = draft
                        // Flutter owns successful output and retains it until its draft is disposed.
                        job.reply.success(result)
                    }
                }
            } catch (e: Exception) {
                cleanup(job, removeDestination = true)
                main.post { finishError(job, "capture_failed", e.message) }
            }
        }
    }

    private fun finishPhoto(job: Capture): Pair<File, MutableMap<String, Any>> {
        val source = requireNotNull(job.staged)
        check(source.length() in 1..MAX_BYTES) { "相机没有返回完整照片或照片过大" }
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(source.path, bounds)
        check(bounds.outMimeType == "image/jpeg" && bounds.outWidth > 0 && bounds.outHeight > 0) { "拍摄结果不是有效 JPEG" }
        var sample = 1
        while (bounds.outWidth / sample > 1024 || bounds.outHeight / sample > 1024) sample *= 2
        val bitmap = BitmapFactory.decodeFile(source.path, BitmapFactory.Options().apply { inSampleSize = sample })
            ?: throw IOException("拍摄图片无法解码")
        bitmap.recycle()
        val orientation = ExifInterface(source.path).getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)
        val swapped = orientation in 5..8
        val target = CaptureDestination.validate(job.path, File(context.applicationInfo.dataDir))
        createDraft(job, target, false) { output -> source.inputStream().use { it.copyTo(output) } }
        check(target.length() == source.length()) { "拍摄草稿复制不完整" }
        return target to mutableMapOf("path" to job.path, "mimeType" to "image/jpeg",
            "width" to if (swapped) bounds.outHeight else bounds.outWidth,
            "height" to if (swapped) bounds.outWidth else bounds.outHeight, "bytes" to target.length())
    }

    private fun finishVideo(job: Capture): Pair<File, MutableMap<String, Any>> {
        val source = requireNotNull(job.stagedVideo)
        val reader = MediaMetadataRetriever()
        try {
            reader.setDataSource(source.path)
            val duration = reader.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
            check(duration in 1..job.limitMs) { "视频时长超过上限或文件不完整，请重新录制" }
            val info = recordedTrackInfo(source)
            reader.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull()?.let {
                info["rotationDegrees"] = it
            }
            val data = File(context.applicationInfo.dataDir)
            val cover = CaptureDestination.validate(job.path, data)
            val target = CaptureDestination.validateVideo(job.videoPath, data)
            val frame = reader.getFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                ?: throw IOException("视频首帧不可用")
            try {
                createDraft(job, cover, false) { output ->
                    check(frame.compress(android.graphics.Bitmap.CompressFormat.JPEG, 85, output)) { "无法保存视频封面" }
                }
            } finally { frame.recycle() }
            createDraft(job, target, true) { output -> source.inputStream().use { it.copyTo(output) } }
            check(target.length() == source.length() && target.length() > 0) { "视频草稿不完整" }
            info["path"] = requireNotNull(job.videoPath)
            info["mimeType"] = "video/mp4"
            info["durationMs"] = duration
            info["bytes"] = target.length()
            return target to info
        } finally { reader.release() }
    }

    private fun recordedTrackInfo(source: File): MutableMap<String, Any> {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(source.path)
            val tracks = (0 until extractor.trackCount).map { extractor.getTrackFormat(it) }
            val video = tracks.firstOrNull { it.getString(MediaFormat.KEY_MIME)?.startsWith("video/") == true }
                ?: throw IOException("录制结果缺少视频轨道")
            val width = video.getInteger(MediaFormat.KEY_WIDTH)
            val height = video.getInteger(MediaFormat.KEY_HEIGHT)
            check(width > 0 && height > 0) { "录制视频尺寸无效" }
            // Width/height describe the encoded track. Display orientation is a separate container attribute.
            return mutableMapOf("width" to width, "height" to height,
                "codec" to requireNotNull(video.getString(MediaFormat.KEY_MIME)),
                "hasAudio" to tracks.any { it.getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true })
        } finally { extractor.release() }
    }

    private fun createDraft(job: Capture, target: File, movie: Boolean, write: (FileOutputStream) -> Unit) {
        checkActive(job)
        val fd = Os.open(target.path, OsConstants.O_WRONLY or OsConstants.O_CREAT or OsConstants.O_EXCL or OsConstants.O_NOFOLLOW, 0x180)
        if (movie) job.videoDestination = target else job.destination = target
        try { FileOutputStream(fd).use { output -> write(output); output.fd.sync() } }
        finally { if (fd.valid()) Os.close(fd) }
    }

    fun saveConfirmed(call: MethodCall, reply: MethodChannel.Result) {
        worker.execute {
            try {
                val source = LocalMediaProcessor.privateMedia(context, call.argument("sourcePath"))
                LocalMediaProcessor.requireDraft(context, source)
                val mime = if (call.argument<Boolean>("isVideo") == true) {
                    require(source.extension == "mp4")
                    recordedTrackInfo(source)
                    "video/mp4"
                } else {
                    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                    BitmapFactory.decodeFile(source.path, bounds)
                    require(bounds.outWidth > 0 && bounds.outHeight > 0 &&
                        bounds.outMimeType in setOf("image/jpeg", "image/png"))
                    bounds.outMimeType
                }
                saveToAlbum(source, mime) { check(!closed) }
                main.post { reply.success(true) }
            } catch (_: Exception) {
                main.post { reply.error("save_failed", "保存系统相册失败", null) }
            }
        }
    }

    private fun saveToAlbum(source: File, mime: String, ensureActive: () -> Unit) {
        val movie = mime == "video/mp4"
        val suffix = if (mime == "image/png") "png" else "jpg"
        if (Build.VERSION.SDK_INT < 29 && androidx.core.content.ContextCompat.checkSelfPermission(context,
                Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED) {
            throw IOException("Android 9 及以下保存相册需要宿主已授予存储写入权限")
        }
        ensureActive()
        val resolver = context.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, if (movie) "Video-${UUID.randomUUID()}.mp4" else "Photo-${UUID.randomUUID()}.$suffix")
            put(MediaStore.Images.Media.MIME_TYPE, mime)
            if (Build.VERSION.SDK_INT >= 29) {
                put(MediaStore.Images.Media.RELATIVE_PATH, if (movie) "Movies/LivePhotoKit" else "Pictures/LivePhotoKit")
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
        }
        val uri = resolver.insert(if (movie) MediaStore.Video.Media.EXTERNAL_CONTENT_URI else MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
            ?: throw IOException("系统相册未创建图片记录")
        try {
            resolver.openOutputStream(uri, "w")?.use { output ->
                source.inputStream().use { input ->
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        ensureActive()
                        val count = input.read(buffer)
                        if (count < 0) break
                        output.write(buffer, 0, count)
                    }
                }
            } ?: throw IOException("系统相册写入流不可用")
            ensureActive()
            if (Build.VERSION.SDK_INT >= 29) {
                check(resolver.update(uri, ContentValues().apply { put(MediaStore.Images.Media.IS_PENDING, 0) }, null, null) == 1) { "系统相册未确认保存" }
            }
        } catch (e: Exception) {
            try { resolver.delete(uri, null, null) } catch (_: Exception) { /* Best effort rollback of this newly inserted row only. */ }
            throw e
        }
    }

    private fun checkActive(job: Capture) { if (job.state.isCancelled) throw IOException("拍摄已结束") }

    private fun cancelPending(code: String, message: String) {
        val job = pending ?: return
        if (!job.state.cancel()) return
        MediaCaptureActivity.closeVisit(job.id)
        worker.execute {
            cleanup(job, removeDestination = true)
            main.post { finishError(job, code, message) }
        }
    }

    private fun finishError(job: Capture, code: String, message: String?) {
        if (pending !== job) return
        clearPending()
        releaseCover(job.path)
        job.reply.error(code, message, null)
    }

    private fun clearPending() {
        pending?.let { MediaCaptureActivity.closeVisit(it.id) }
        pending = null
        launcher?.unregister()
        launcher = null
    }

    private fun cleanup(job: Capture, removeDestination: Boolean) {
        job.staged?.delete()
        job.staged = null
        job.stagedVideo?.delete()
        job.stagedVideo = null
        if (removeDestination) {
            job.destination?.delete()
            job.destination = null
            job.videoDestination?.delete()
            job.videoDestination = null
        }
    }

    companion object {
        private val requestSequence = AtomicInteger(0)
        private const val MAX_BYTES = 128L * 1024 * 1024
    }
}
