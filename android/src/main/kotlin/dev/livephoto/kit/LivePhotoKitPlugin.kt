package dev.livephoto.kit

import android.Manifest
import android.app.Activity
import android.content.ClipData
import android.content.ContentUris
import android.content.Intent
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.BitmapFactory
import android.media.MediaCodecList
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.result.ActivityResultLauncher
import androidx.activity.result.ActivityResultRegistryOwner
import androidx.core.content.FileProvider
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.PluginRegistry
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong
import java.util.UUID

/** Media adapter with no dependency on a particular Flutter Activity subclass. */
class LivePhotoKitPlugin : FlutterPlugin, ActivityAware, PluginRegistry.ActivityResultListener {
    private lateinit var context: Context
    private var channel: MethodChannel? = null
    private var essMedia: EssMediaNormalizer? = null
    private var localMedia: LocalMediaProcessor? = null
    private var captureCoordinator: CaptureCoordinator? = null
    private val importedPairs = mutableMapOf<String, String>()
    private val importedSizes = mutableMapOf<String, Long>()
    private val importBytes = AtomicLong(0)
    private var importGeneration = 0
    private var importingPairs = 0
    private var inlineViews: InlineMotionViewFactory? = null
    private var activityBinding: ActivityPluginBinding? = null
    private var previewLauncher: ActivityResultLauncher<Intent>? = null
    private val previewRegistryKey = "dev.livephoto.kit.preview.${UUID.randomUUID()}"
    private val mainHandler = Handler(Looper.getMainLooper())
    private val worker get() = mediaWorker
    private val cacheDir get() = context.cacheDir
    private val filesDir get() = context.filesDir
    private val contentResolver get() = context.contentResolver
    private val prepared get() = ResourceCache.forProcess(ProcessWorkspace.get(cacheDir).media)
    private val previewResult = PreviewResultState()
    private val pendingReplies = mutableSetOf<OwnedResult>()
    private val resourceLeases = mutableSetOf<String>()
    private val exportRoot get() = File(filesDir, "exports").also { check(it.exists() || it.mkdirs()) }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        worker.execute { runCatching { ProcessWorkspace.get(cacheDir) } }
        captureCoordinator = CaptureCoordinator(context)
        inlineViews = InlineMotionViewFactory(binding.binaryMessenger) { params ->
            captureCoordinator?.openRecordedDraft(params)
        }.also {
            binding.platformViewRegistry.registerViewFactory("live_photo_kit/inline_motion", it)
        }
        channel = MethodChannel(binding.binaryMessenger, "live_photo_kit/media").also {
            it.setMethodCallHandler { call, reply ->
                val result = OwnedResult(reply)
                pendingReplies.add(result)
                when (call.method) {
                    "prepareLocalMedia" -> {
                        val processor = localMedia ?: LocalMediaProcessor(context).also { localMedia = it }
                        processor.prepare(call, result)
                    }
                    "saveConfirmedMedia" -> captureCoordinator?.saveConfirmed(call, result)
                        ?: result.error("activity_unavailable", "相机未初始化", null)
                    "releaseCameraCover" -> {
                        call.argument<String>("sourcePath")?.let { captureCoordinator?.releaseCover(it) }
                        result.success(null)
                    }
                    "normalizeEssMedia" -> {
                        val normalizer = essMedia ?: EssMediaNormalizer(context).also { essMedia = it }
                        normalizer.normalize(call, result)
                    }
                    "cancelEssMedia" -> {
                        call.argument<String>("jobId")?.let { essMedia?.cancel(it) }
                        result.success(null)
                    }
                    "exportCurrentAlbumImage" -> worker.execute {
                        try {
                            val image = exportCurrentAlbumImage(context, call.argument("assetId"), call.argument("destinationDirectory"))
                            runOnUiThread { result.success(image) }
                        } catch (error: Exception) {
                            runOnUiThread { result.error(if (error is SecurityException) "permission_denied" else "resource_unavailable", error.message, null) }
                        }
                    }
                    "capturePhoto" -> captureCoordinator?.capture(call, result)
                        ?: result.error("activity_unavailable", "相机未初始化", null)
                    "importLocalPair" -> importLocalPair(call, result)
                    "releaseImportedPair" -> {
                        val id = call.argument<String>("assetId")
                        importedPairs.remove(id)?.let { token -> prepared.invalidate(id); prepared.releasePreview(token) }
                        importedSizes.remove(id)?.let { importBytes.addAndGet(-it) }
                        result.success(null)
                    }
                    "hasMotionBadge" -> {
                        val id = call.argument<String>("assetId")?.toLongOrNull()
                        if (id == null) result.success(false) else badgeWorker.execute {
                            val marked = try {
                                val uri = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, id)
                                contentResolver.openFileDescriptor(uri, "r")?.use { descriptor ->
                                    MotionPhotoParser.hasMotionBadge(File("/proc/self/fd/${descriptor.fd}"))
                                } == true
                            } catch (_: Exception) {
                                false
                            }
                            runOnUiThread { result.success(marked) }
                        }
                    }
                    "inspect" -> {
                        val id = call.argument<String>("assetId")
                        if (id == null || !id.matches(Regex("[0-9]+")) || id.toLongOrNull() == null) {
                            result.error("invalid_asset", "Android assetId 必须是 MediaStore 媒体 ID", null)
                        } else inspectAsync(id, call.argument<Boolean>("refresh") == true,
                            call.argument<Boolean>("allowLivePhoto") != false, result)
                    }
                    "retainResources" -> {
                        val token = prepared.retainResources(call.argument<String>("assetId"), call.argument<String>("stillPath"), call.argument<String>("videoPath"))
                        if (token == null && prepared.atLeaseLimit()) result.error("busy", "保留的资源过多，请释放已有照片结果后重试", null)
                        else if (token == null) result.error("resource_unavailable", "原始资源快照已失效，请重新读取后导出", null)
                        else { resourceLeases.add(token); result.success(token) }
                    }
                    "releaseResources" -> { call.argument<String>("token")?.let { if (resourceLeases.remove(it)) prepared.releasePreview(it) }; result.success(null) }
                    "preview", "playVideo" -> openPreview(call, result)
                    "getExportDirectory" -> try { result.success(exportRoot.absolutePath) } catch (e: Exception) { result.error("export_directory", e.message, null) }
                    "shareExport" -> shareExport(call, result)
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        localMedia?.close()
        localMedia = null
        essMedia?.close()
        essMedia = null
        captureCoordinator?.close()
        captureCoordinator = null
        importGeneration++
        importedPairs.forEach { (id, token) -> prepared.invalidate(id); prepared.releasePreview(token) }
        importedPairs.clear()
        importedSizes.values.forEach { importBytes.addAndGet(-it) }
        importedSizes.clear()
        inlineViews?.disposeAll()
        inlineViews = null
        channel?.setMethodCallHandler(null)
        channel = null
        detachActivity(closePreview = true)
        pendingReplies.toList().forEach { it.error("engine_detached", "媒体插件已从引擎移除", null) }
        resourceLeases.forEach { prepared.releasePreview(it) }
        resourceLeases.clear()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        captureCoordinator?.attach(binding)
        val registryOwner = binding.activity as? ActivityResultRegistryOwner
        if (registryOwner != null) {
            // No lifecycle owner: plugins can attach after STARTED. Always unregister below.
            previewLauncher = registryOwner.activityResultRegistry.register(
                previewRegistryKey, ActivityResultContracts.StartActivityForResult()
            ) { response -> deliverPreview(response.resultCode, response.data) }
        } else {
            binding.addActivityResultListener(this)
        }
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)
    override fun onDetachedFromActivityForConfigChanges() = detachActivity(closePreview = false)
    override fun onDetachedFromActivity() = detachActivity(closePreview = true)

    private fun detachActivity(closePreview: Boolean) {
        captureCoordinator?.detach(configurationChange = !closePreview)
        inlineViews?.stopAll()
        previewLauncher?.unregister()
        previewLauncher = null
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
        // Configuration changes keep the pending reply; the new registry receives its result.
        if (closePreview) previewResult.activityClosed()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != PREVIEW_REQUEST) return false
        deliverPreview(resultCode, data)
        return true
    }

    private fun deliverPreview(resultCode: Int, data: Intent?) {
        previewResult.complete(resultCode == Activity.RESULT_OK,
            data?.getBooleanExtra("played", false) ?: false, data?.getStringExtra("error"))
    }

    /** Engine detachment completes each outstanding reply and suppresses late worker callbacks. */
    private inner class OwnedResult(private val delegate: MethodChannel.Result) : MethodChannel.Result {
        private var completed = false
        private fun deliver(action: () -> Unit) {
            if (completed) return
            completed = true
            pendingReplies.remove(this)
            action()
        }
        override fun success(result: Any?) = deliver { delegate.success(result) }
        override fun error(code: String, message: String?, details: Any?) = deliver { delegate.error(code, message, details) }
        override fun notImplemented() = deliver { delegate.notImplemented() }
    }

    private fun runOnUiThread(action: () -> Unit) { mainHandler.post(action) }

    private class ImportBudgetException : IOException("本地预览缓存超过 256 MiB，请关闭其他预览后重试")

    private fun importLocalPair(call: MethodCall, result: MethodChannel.Result) {
        if (importingPairs >= 2 || importedPairs.size >= 16) { result.error("busy", "媒体准备繁忙", null); return }
        val imageExpected: LocalPairSource.Expected
        val videoExpected: LocalPairSource.Expected
        try {
            imageExpected = LocalPairSource.Expected(call.argument<Any>("expectedStillBytes"), call.argument<Any>("expectedStillSha256"))
            videoExpected = LocalPairSource.Expected(call.argument<Any>("expectedVideoBytes"), call.argument<Any>("expectedVideoSha256"))
        } catch (error: IllegalArgumentException) {
            result.error("invalid_argument", error.message, null); return
        }
        importingPairs++
        val imagePath = call.argument<String>("stillPath")
        val videoPath = call.argument<String>("videoPath")
        val generation = importGeneration
        worker.execute {
            val id = "import-" + UUID.randomUUID()
            var root: File? = null
            var token: String? = null
            var reservedBytes = 0L
            try {
                // Canonicalize the OS data root alias (/data/data -> /data/user/0),
                // but never grant the entire data directory or follow an app_flutter link.
                val dataRoot = File(context.applicationInfo.dataDir)
                val roots = LocalPairSource.allowedRoots(dataRoot, context.filesDir, context.cacheDir,
                    context.noBackupFilesDir, File(dataRoot, "app_flutter"))
                val access = AndroidLocalPairAccess()
                val inputImage = LocalPairSource.prepare(LocalPairSource.resolveDataAlias(imagePath, dataRoot), roots, MAX_CONTAINER_BYTES, imageExpected, access)
                val inputVideo = LocalPairSource.prepare(LocalPairSource.resolveDataAlias(videoPath, dataRoot), roots, MAX_CONTAINER_BYTES, videoExpected, access)
                require(!inputImage.identity.sameNode(inputVideo.identity)) { "图片与视频不能相同" }
                val size = inputImage.bytes() + inputVideo.bytes()
                val reserved = importBytes.addAndGet(size)
                reservedBytes = size
                if (reserved > 256L * 1024 * 1024) throw ImportBudgetException()
                root = prepared.createDirectory()
                val image = File(root, "image.bin"); val video = File(root, "video.bin")
                inputImage.copyTo(image); inputVideo.copyTo(video)
                check(canDecodeImage(image)) { "图片不能解码" }
                val info = inspectTracks(video)
                val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                BitmapFactory.decodeFile(image.path, options)
                val header = ByteArray(16)
                FileInputStream(video).use { check(it.read(header) == header.size) }
                val mime = if (String(header, 4, 4, Charsets.US_ASCII) == "ftyp") {
                    if (String(header, 8, 4, Charsets.US_ASCII) == "qt  ") "video/quicktime" else "video/mp4"
                } else throw IOException("仅支持 MP4/MOV 本地视频")
                val response = linkedMapOf<String, Any?>("assetId" to id, "platform" to "android",
                    "format" to "portableMotion", "status" to "verified", "canPreview" to true, "exportReady" to true,
                    "stillPath" to image.path, "videoPath" to video.path, "metadata" to info,
                    "resources" to listOf(resource(image, "image", "image", options.outMimeType ?: "application/octet-stream", false),
                        resource(video, "video", "video", mime, false)))
                prepared.put(id, id, root, response)
                token = prepared.retainResources(id, image.path, video.path)
                check(token != null) { "导入资源无法保留" }
                val held = token
                runOnUiThread {
                    if (generation != importGeneration || channel == null) {
                        prepared.invalidate(id); prepared.releasePreview(held); importBytes.addAndGet(-reservedBytes)
                    } else { importedPairs[id] = held; importedSizes[id] = reservedBytes; result.success(response) }
                }
            } catch (error: Exception) {
                prepared.invalidate(id); token?.let { prepared.releasePreview(it) }; root?.let { prepared.discard(it) }
                importBytes.addAndGet(-reservedBytes)
                runOnUiThread { result.error(when (error) {
                    is ImportBudgetException, is LocalPairSource.Capacity, is ResourceCache.CapacityException -> "cache_full"
                    is LocalPairSource.Changed -> "source_changed"
                    is IllegalArgumentException, is LocalPairSource.Invalid -> "invalid_argument"
                    else -> "resource_unavailable"
                }, error.message, null) }
            } finally { runOnUiThread { importingPairs-- } }
        }
    }

    private class MissingOriginalPermission : SecurityException()

    private fun inspectAsync(id: String, refresh: Boolean, allowLivePhoto: Boolean, result: MethodChannel.Result) {
        worker.execute {
            try {
                val response = inspect(id, refresh, allowLivePhoto)
                runOnUiThread { result.success(response) }
            } catch (e: SecurityException) {
                if (e !is MissingOriginalPermission) prepared.invalidate(id)
                runOnUiThread {
                    if (e is MissingOriginalPermission) result.error("original_permission_denied", "读取未删改原件需要照片位置信息权限。请返回相册入口申请权限后重试。", null)
                    else result.error("permission_denied", "该媒体未获授权或已被移除", null)
                }
            } catch (e: ResourceCache.CapacityException) {
                runOnUiThread { result.error("cache_full", e.message, null) }
            } catch (e: Exception) {
                // A transient read failure does not revoke previously delivered snapshots.
                runOnUiThread { result.error("resource_unavailable", "读取原始媒体失败（云端资源可能尚未下载）：${e.message}", null) }
            }
        }
    }

    private fun inspect(id: String, refresh: Boolean, allowLivePhoto: Boolean): Map<String, *> {
        val row = ContentUris.withAppendedId(MediaStore.Files.getContentUri("external"), id.toLong())
        var name = "image-$id.jpg"
        var mime = "image/jpeg"
        var size = -1L
        var modified = 0L
        var generation = -1L
        val columns = mutableListOf(MediaStore.Images.Media.DISPLAY_NAME, MediaStore.Images.Media.MIME_TYPE,
            MediaStore.Images.Media.SIZE, MediaStore.Images.Media.DATE_MODIFIED)
        if (Build.VERSION.SDK_INT >= 30) columns.add(MediaStore.MediaColumns.GENERATION_MODIFIED)
        contentResolver.query(row, columns.toTypedArray(), null, null, null)?.use { c ->
            check(c.moveToFirst()) { "照片不存在或不在授权范围" }
            name = c.getString(0) ?: name
            mime = c.getString(1) ?: mime
            size = c.getLong(2)
            modified = c.getLong(3)
            if (Build.VERSION.SDK_INT >= 30 && !c.isNull(4)) generation = c.getLong(4)
        } ?: throw IOException("无法查询照片")
        val standalone = mime.startsWith("video/")
        require(standalone || mime.startsWith("image/")) { "请选择图片或视频" }
        if (!standalone && Build.VERSION.SDK_INT >= 29 && context.checkSelfPermission(Manifest.permission.ACCESS_MEDIA_LOCATION) != PackageManager.PERMISSION_GRANTED) {
            throw MissingOriginalPermission()
        }
        val collection = if (standalone) MediaStore.Video.Media.EXTERNAL_CONTENT_URI else MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val uri = ContentUris.withAppendedId(collection, id.toLong())
        val key = ResourceCache.albumVersion(id, size, modified, generation)?.let {
            if (allowLivePhoto || standalone) it else "$it:still"
        }
        prepared.get(id, key, refresh)?.let { return it }
        if (standalone && size >= ResourceCache.PROCESS_MAX_BYTES) throw ResourceCache.CapacityException()
        val root = prepared.createDirectory()
        try {
            val suffix = when (mime) { "video/mp4" -> "mp4"; "video/quicktime" -> "mov"; "video/webm" -> "webm"; "video/3gpp" -> "3gp"; "image/jpeg" -> "jpg"; "image/heic", "image/heif" -> "heic"; "image/avif" -> "avif"; "image/png" -> "png"; "image/webp" -> "webp"; "image/gif" -> "gif"; else -> "bin" }
            val original = File(root, "original.$suffix")
            val originalUri = if (!standalone && Build.VERSION.SDK_INT >= 29) MediaStore.setRequireOriginal(uri) else uri
            contentResolver.openInputStream(originalUri)?.use { input -> original.outputStream().use { out ->
                val buffer = ByteArray(64 * 1024)
                var copied = 0L
                while (true) {
                    val n = input.read(buffer)
                    if (n < 0) break
                    copied += n
                    if (standalone && copied >= ResourceCache.PROCESS_MAX_BYTES) throw ResourceCache.CapacityException()
                    if (!standalone && copied > MAX_CONTAINER_BYTES) throw IOException("单个动态照片容器超过 1 GiB")
                    out.write(buffer, 0, n)
                }
            } } ?: throw IOException("原始媒体流不可用")
            check(original.length() > 0 && (size <= 0 || original.length() == size)) { "原始文件为空或复制长度不符" }
            if (standalone) {
                val cover = File(root, "cover.jpg")
                val metadata = inspectTracks(original, cover).toMutableMap()
                metadata["sourceMimeType"] = mime
                val response = mapOf("assetId" to id, "platform" to "android", "format" to "video",
                    "status" to "verified", "displayName" to name, "stillPath" to cover.path, "videoPath" to original.path,
                    "resources" to listOf(resource(cover, cover.name, "videoCover", "image/jpeg", false),
                        resource(original, safeName(name, original.name), "originalVideo", mime, true)),
                    "metadata" to metadata, "warnings" to emptyList<String>(), "canPreview" to true, "exportReady" to true)
                prepared.put(id, key, root, response)
                return response
            }
            val parsed = MotionPhotoParser.inspect(original)
            var status = parsed.status
            var format = if (status == "still") "still" else "motionPhoto"
            val warnings = mutableListOf<String>()
            val metadata = linkedMapOf<String, Any?>("sourceMimeType" to mime, "mediaStoreId" to id, "dateModifiedSeconds" to modified,
                "containerBytes" to original.length(), "parser" to parsed.source, "originalRequested" to true,
                "videoOffset" to parsed.videoOffset, "videoLength" to parsed.videoLength, "presentationTimestampUs" to parsed.presentationTimestampUs)
            val resources = mutableListOf<Map<String, Any?>>()
            var still = original
            var video: File? = null
            var canPreview = false
            if (!allowLivePhoto && (status == "candidate" || parsed.disabledMotionTail)) {
                // A Motion Photo container includes the movie. Deliver only the
                // primary JPEG/HEIF extent with its motion flags cleared.
                still = File(root, "image.$suffix")
                MotionPhotoParser.extractStill(original, still, parsed)
                check(canDecodeImage(still)) { "独立主图无法解码" }
                resources.add(resource(still, still.name, "deliveryImage", mime, false))
                format = "still"
                status = "still"
            } else if (status == "candidate") {
                if (!canDecodeImage(original)) {
                    status = "incomplete"
                    warnings.add("主图片不能解码，不能确认完整实况资源")
                } else {
                    val preview = File(root, "preview.${if (parsed.videoMime == "video/quicktime") "mov" else "mp4"}")
                    video = preview
                    FileInputStream(original).channel.use { input -> preview.outputStream().channel.use { output ->
                        var copied = 0L
                        while (copied < parsed.videoLength) {
                            val count = input.transferTo(parsed.videoOffset + copied, parsed.videoLength - copied, output)
                            check(count > 0) { "提取视频未完成" }
                            copied += count
                        }
                    } }
                    try {
                        val tracks = inspectTracks(preview)
                        metadata.putAll(tracks)
                        status = "verified"
                        canPreview = tracks["decoderAvailable"] == true
                        if (!canPreview) warnings.add("视频轨道与采样有效，但当前系统没有可用解码器")
                        warnings.add("资源结构已验证；实际画面、声音和方向需在动态预览及真机中确认")
                        resources.add(resource(preview, preview.name, "previewVideo", parsed.videoMime, false))
                    } catch (e: Exception) {
                        status = if (e is UnsupportedOperationException) "unsupported" else "incomplete"
                        warnings.add("视频轨道或采样不可用：${e.message}")
                        preview.delete()
                        video = null
                    }
                    if (status == "verified") {
                        val delivery = StandaloneStill.prepare(original, File(root, "image.$suffix")) { destination ->
                            MotionPhotoParser.extractStill(original, destination, parsed)
                            check(canDecodeImage(destination)) { "独立图片不能解码" }
                        }
                        still = delivery.file
                        metadata["deliveryReady"] = delivery.deliveryReady
                        if (delivery.deliveryReady) resources.add(resource(still, still.name, "deliveryImage", mime, false))
                        else warnings.add(delivery.warning)
                    }
                }
            } else if (status == "unsupported" && mime in listOf("image/png", "image/webp", "image/gif")) {
                if (canDecodeImage(original)) { status = "still"; format = "still" }
            }
            if (status == "still") {
                if (!canDecodeImage(still)) {
                    status = "incomplete"
                    warnings.add("静态图片无法解码，不能确认原始资源完整性")
                }
            }
            if (status == "unsupported") format = "unsupported"
            if (parsed.status != "candidate" && (status == "incomplete" || status == "unsupported")) warnings.add(parsed.reason)
            resources.add(0, resource(original, safeName(name, "original.$suffix"), if (status == "still" && still == original) "stillImage" else "originalContainer", mime, true))
            val response = linkedMapOf<String, Any?>("assetId" to id, "platform" to "android", "format" to format, "status" to status,
                "displayName" to name, "stillPath" to still.path, "videoPath" to video?.path, "resources" to resources,
                "metadata" to metadata, "warnings" to warnings.filter { it.isNotBlank() }, "canPreview" to canPreview,
                "exportReady" to (status == "verified" || status == "still"))
            prepared.put(id, key, root, response)
            return response
        } catch (e: Exception) { prepared.discard(root); throw e }
    }

    private fun inspectTracks(video: File, cover: File? = null): Map<String, Any?> {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(video.path)
            var firstVideo: MediaFormat? = null
            var videoIndex = -1
            val trackTypes = mutableListOf<String>()
            for (i in 0 until extractor.trackCount) {
                val format = extractor.getTrackFormat(i)
                val mime = format.getString(MediaFormat.KEY_MIME) ?: "unknown"
                trackTypes.add(mime)
                if (mime.startsWith("video/") && firstVideo == null) { firstVideo = format; videoIndex = i }
            }
            val format = firstVideo ?: throw IOException("没有真实视频轨道")
            check(format.getInteger(MediaFormat.KEY_WIDTH) > 0 && format.getInteger(MediaFormat.KEY_HEIGHT) > 0) { "视频尺寸无效" }
            val duration = if (format.containsKey(MediaFormat.KEY_DURATION)) format.getLong(MediaFormat.KEY_DURATION) else 0L
            check(duration > 0) { "视频时长无效" }
            extractor.selectTrack(videoIndex)
            val capacity = if (Build.VERSION.SDK_INT >= 28) extractor.sampleSize else if (format.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) format.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE).toLong() else 4L * 1024 * 1024
            check(capacity in 1..(32L * 1024 * 1024)) { "视频采样为空或超过 Demo 校验上限" }
            check(extractor.readSampleData(ByteBuffer.allocate(capacity.toInt()), 0) > 0 && extractor.sampleTime >= 0) { "无法读取真实视频采样" }
            val decoder = MediaCodecList(MediaCodecList.ALL_CODECS).findDecoderForFormat(format)
                ?: throw UnsupportedOperationException("当前设备无可用解码器，不能验证视频内容")
            val retriever = MediaMetadataRetriever()
            var containerDurationMs: Long? = null
            val rotation = try {
                retriever.setDataSource(video.path)
                containerDurationMs = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
                val frame = if (Build.VERSION.SDK_INT >= 27) retriever.getScaledFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, 512, 512)
                    else retriever.getFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                check(frame != null) { "首视频帧不能解码" }
                try {
                    cover?.outputStream()?.use { check(frame.compress(android.graphics.Bitmap.CompressFormat.JPEG, 88, it)) { "生成视频封面失败" } }
                } finally { frame.recycle() }
                retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
            } finally { retriever.release() }
            return mapOf("tracks" to trackTypes, "durationUs" to duration, "videoDurationMs" to maxOf(containerDurationMs ?: 0L, (duration + 999) / 1000), "width" to format.getInteger(MediaFormat.KEY_WIDTH), "height" to format.getInteger(MediaFormat.KEY_HEIGHT),
                "videoCodec" to format.getString(MediaFormat.KEY_MIME),
                "frameRate" to (if (format.containsKey(MediaFormat.KEY_FRAME_RATE)) try { format.getInteger(MediaFormat.KEY_FRAME_RATE).toDouble() } catch (_: Exception) { format.getFloat(MediaFormat.KEY_FRAME_RATE).toDouble() } else null),
                "rotationDegrees" to rotation, "hasAudio" to trackTypes.any { it.startsWith("audio/") }, "decoderAvailable" to true, "decoder" to decoder, "validation" to "container+image-decode+video-track+sample+decoded-frame")
        } finally { extractor.release() }
    }

    private fun canDecodeImage(file: File): Boolean {
        val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.path, options)
        if (options.outWidth <= 0 || options.outHeight <= 0) return false
        var sample = 1
        while (options.outWidth / sample > 512 || options.outHeight / sample > 512) sample *= 2
        options.inJustDecodeBounds = false
        options.inSampleSize = sample
        val bitmap = BitmapFactory.decodeFile(file.path, options) ?: return false
        bitmap.recycle()
        return true
    }

    private fun resource(file: File, name: String, role: String, mime: String, original: Boolean): Map<String, Any?> =
        mapOf("path" to file.path, "name" to name, "role" to role, "mimeType" to mime, "bytes" to file.length(), "isOriginal" to original)

    private fun openPreview(call: MethodCall, result: MethodChannel.Result) {
        if (activityBinding == null) { result.error("activity_unavailable", "动态预览需要前台 Activity", null); return }
        if (previewResult.isPending) { result.error("busy", "动态预览已打开", null); return }
        val path = call.argument<String>("videoPath")
        val id = call.argument<String>("assetId")
        val standalone = call.method == "playVideo"
        val playOnce = standalone || call.argument<Boolean>("playOnce") == true
        val lease = if (id != null && path != null) prepared.pinPreview(id, path) else null
        if (path == null || (!standalone && lease == null)) {
            result.error("preview_unavailable", "请先重新识别并验证可预览的视频资源", null)
            return
        }
        var closed = false
        var ticket: File? = null
        previewResult.begin { outcome ->
            closed = true
            ticket?.delete()
            if (outcome.errorCode != null) result.error(outcome.errorCode, outcome.errorMessage, outcome.details)
            else result.success(if (standalone) null else outcome.details)
        }
        worker.execute {
            try {
                val data = File(context.applicationInfo.dataDir)
                val workspace = ProcessWorkspace.get(cacheDir)
                val roots = if (standalone) LocalPairSource.allowedRoots(data, filesDir, cacheDir, context.noBackupFilesDir, File(data, "app_flutter"))
                            else arrayOf(workspace.media)
                val snapshot = LocalPairSource.prepare(LocalPairSource.resolveDataAlias(path, data), roots, Long.MAX_VALUE,
                    LocalPairSource.Expected(null, null), AndroidLocalPairAccess())
                val published = workspace.pinVideo(snapshot) { source, destination ->
                    try { android.system.Os.link(source.path, destination.path) }
                    catch (e: android.system.ErrnoException) { throw IOException(e) }
                }
                runOnUiThread {
                    if (closed) { published.delete(); return@runOnUiThread }
                    ticket = published
                    val host = activityBinding?.activity
                    if (host == null) { previewResult.activityClosed(); return@runOnUiThread }
                    val intent = Intent(host, MotionPreviewActivity::class.java)
                        .putExtra("standalone", standalone)
                        .putExtra("playbackTicket", published.path)
                        .putExtra("playOnce", playOnce)
                    try {
                        val launcher = previewLauncher
                        if (launcher != null) launcher.launch(intent)
                        else launchLegacyPreview(host, intent)
                    } catch (e: Exception) { previewResult.launchFailed(e.message) }
                }
            } catch (e: Exception) {
                runOnUiThread { if (!closed) previewResult.launchFailed(e.message) }
            } finally { lease?.let { prepared.releasePreview(it) } }
        }
    }

    @Suppress("DEPRECATION")
    private fun launchLegacyPreview(host: Activity, intent: Intent) {
        host.startActivityForResult(intent, PREVIEW_REQUEST)
    }

    private fun shareExport(call: MethodCall, result: MethodChannel.Result) {
        val host = activityBinding?.activity
        if (host == null) { result.error("activity_unavailable", "分享需要前台 Activity", null); return }
        try {
            val directory = File(requireNotNull(call.argument<String>("directory")))
            check(isWithin(directory, exportRoot) && directory.isDirectory) { "分享目录必须位于应用持久 exports 目录" }
            val paths = requireNotNull(call.argument<List<String>>("files"))
            check(paths.isNotEmpty() && paths.size <= 32) { "分享文件数无效" }
            paths.forEach { path ->
                val file = File(path)
                check(isWithin(file, directory) && file.isFile && file.length() > 0) { "分享文件不存在、为空或越界" }
            }
            val bundle = File(requireNotNull(call.argument<String>("bundlePath")))
            check(isWithin(bundle, directory) && bundle.isFile && bundle.length() > 0 && bundle.extension == "zip") { "分享压缩包无效或不在导出目录" }
            val uri = FileProvider.getUriForFile(context, "${context.packageName}.live_photo_kit.exports", bundle)
            val intent = Intent(Intent.ACTION_SEND).apply {
                type = "application/zip"
                putExtra(Intent.EXTRA_STREAM, uri)
                clipData = ClipData.newUri(contentResolver, "Live Photo export", uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            host.startActivity(Intent.createChooser(intent, "分享完整原始资源与 manifest"))
            result.success(null)
        } catch (e: Exception) { result.error("share_failed", e.message, null) }
    }

    private fun isWithin(file: File, root: File): Boolean = file.canonicalPath.startsWith(root.canonicalPath + File.separator)
    private fun safeName(name: String, fallback: String): String = name.replace(Regex("[\\p{Cntrl}/\\\\:*?\"<>|]"), "_").trim().trim('.').take(180).ifBlank { fallback }

    companion object {
        // Serial ownership survives Activity recreation together with ResourceCache.
        private val mediaWorker = Executors.newSingleThreadExecutor()
        private val badgeWorker = Executors.newSingleThreadExecutor()
        private const val PREVIEW_REQUEST = 0x4C50
        private const val MAX_CONTAINER_BYTES = 1024L * 1024 * 1024
    }
}
