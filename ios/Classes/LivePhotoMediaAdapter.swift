import AVFoundation
import AVKit
import Flutter
import ImageIO
import UniformTypeIdentifiers
import Photos
import UIKit

/// Photos owns the pairing; every exported file is the exact PHAssetResource data.
final class LivePhotoMediaAdapter {
    private let presenter: () -> UIViewController?
    private lazy var captureCoordinator = PhotoCaptureCoordinator(presenter: presenter)
    private let channel: FlutterMethodChannel
    private let worker = DispatchQueue(label: "live_photo_demo.ios.resources", qos: .userInitiated)
    private let workerKey = DispatchSpecificKey<Bool>()
    private struct CacheEntry {
        let modificationDate: Date?
        let directory: URL
        let value: [String: Any]

        func previewSnapshot() throws -> MediaPreviewSnapshot {
            guard let still = value["stillPath"] as? String, let movie = value["videoPath"] as? String else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return try MediaPreviewSnapshot(value: value, stillPath: still, videoPath: movie)
        }
    }
    private struct ResourceReadResult {
        let written: [String: Any]?
        let diagnostic: [String: Any]
        let warning: String?
    }
    private final class Inspection {
        let token: UUID
        let allowNetwork: Bool
        let maxVideoBytes: Int64?
        var standaloneVideo = false
        var videoBytesRead: Int64 = 0
        var cutoff = false
        var callbacks: [FlutterResult]
        var timeout: DispatchWorkItem?
        var readBatch: MediaResourceReadBatch<ResourceReadResult>?
        var writers: [Int: MediaResourceFileWrite] = [:]
        let preparationStartedAt = DispatchTime.now().uptimeNanoseconds
        var resourceReadStartedAt: UInt64 = 0
        var resourceReadMillis: Int64 = 0
        var resourceReadMode = "serial"
        var validationStartedAt: UInt64 = 0
        var directory: URL?
        var videoAsset: AVURLAsset?
        init(token: UUID, allowNetwork: Bool, maxVideoBytes: Int64?, result: @escaping FlutterResult) {
            self.token = token
            self.maxVideoBytes = maxVideoBytes
            self.allowNetwork = allowNetwork
            callbacks = [result]
        }
    }
    private final class PairImport {
        let directory: URL
        let asset: AVURLAsset
        let result: FlutterResult
        var timeout: DispatchWorkItem?
        init(directory: URL, asset: AVURLAsset, result: @escaping FlutterResult) {
            self.directory = directory; self.asset = asset; self.result = result
        }
    }
    private var pairImports: [String: PairImport] = [:]
    private var importedPairs: [String: String] = [:]
    private var importedSizes: [String: Int64] = [:]
    private var cache: [String: CacheEntry] = [:]
    private var retainedVersions: [URL: CacheEntry] = [:]
    private let albumBudget = AlbumCacheBudget()
    private var albumSession: AlbumCacheSession?
    private let gate = MediaInspectionGate()
    private let leases = MediaResourceLeases()
    private var pending: [String: Inspection] = [:]
    private var previewPresented = false
    private weak var presentedController: UIViewController?
    // UIKit and replies are main-thread-owned; resource state is worker-owned.
    private let currentImages = CurrentAlbumImageExport()
    private let currentMedia = CurrentAlbumMediaExport()
    private let essMedia = EssMediaNormalizer()
    private let localJobs: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "live_photo_kit.local_media"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    // The Flutter draft owns these files. Cache their identities only so both
    // preview routes can authenticate the exact pair returned by this adapter.
    private var draftPairs: [String: CacheEntry] = [:]
    private let gridThumbnails = LocalAlbumGridThumbnails()
    private var disposed = false
    private var workerDisposed = false
    private var activeResults: [UUID: FlutterResult] = [:]

    init(messenger: FlutterBinaryMessenger, presenter: @escaping () -> UIViewController?) {
        self.presenter = presenter
        worker.setSpecific(key: workerKey, value: true)
        channel = FlutterMethodChannel(name: "live_photo_kit/media", binaryMessenger: messenger)
        channel.setMethodCallHandler { [weak self] call, result in
            guard let self = self, !self.disposed else {
                result(FlutterError(code: "unavailable", message: "媒体插件已关闭。", details: nil)); return
            }
            let token = UUID()
            self.activeResults[token] = result
            self.handle(call) { [weak self] value in
                // Every operation, including permission prompts and modal UI,
                // completes at most once and cannot reply after engine detach.
                self?.activeResults.removeValue(forKey: token)?(value)
            }
        }
    }

    func dispose() {
        guard !disposed else { return }
        disposed = true
        channel.setMethodCallHandler(nil)
        captureCoordinator.dispose()
        currentImages.dispose()
        currentMedia.dispose()
        essMedia.cancelAll()
        localJobs.cancelAllOperations()
        gridThumbnails.dispose()
        let callbacks = Array(activeResults.values)
        activeResults.removeAll()
        callbacks.forEach { $0(error("unavailable", "媒体插件已关闭，请重新打开。")) }
        if let preview = presentedController as? LivePhotoPreviewController {
            preview.cancelForPluginDetach()
        } else if let player = presentedController as? StandaloneVideoPlayer {
            player.player?.pause()
            player.dismiss(animated: false)
        } else if let activity = presentedController as? UIActivityViewController {
            activity.completionWithItemsHandler = nil
            activity.dismiss(animated: false)
        }
        presentedController = nil
        worker.async {
            self.workerDisposed = true
            self.draftPairs.removeAll()
            for (id, pending) in Array(self.pairImports) {
                pending.asset.cancelLoading()
                self.finishPairImport(id, value: self.error("unavailable", "媒体插件已关闭。"), keep: false)
            }
            self.importedPairs.removeAll()
            self.importedSizes.removeAll()
            for (id, inspection) in Array(self.pending) {
                self.finish(id, inspection: inspection,
                    value: self.error("unavailable", "媒体插件已关闭。"), discardFiles: true)
            }
            for id in Array(self.cache.keys) { self.invalidateCache(id) }
            self.leases.releaseAll()
        }
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "normalizeEssMedia":
            guard let id = args["jobId"] as? String, let role = args["role"] as? String,
                  let source = args["sourcePath"] as? String, let output = args["outputPath"] as? String else {
                result(error("invalid_arguments", "缺少 ESS 媒体处理参数。")); return
            }
            essMedia.normalize(id: id, source: URL(fileURLWithPath: source), output: URL(fileURLWithPath: output), role: role) { value in
                switch value {
                case .success(let disposition): result(disposition)
                case .failure(EssMediaNormalizer.Failure.cancelled): result(self.error("cancelled", "已取消媒体处理。"))
                case .failure: result(self.error("conversion_failed", "无法转换所选媒体格式。"))
                }
            }
        case "cancelEssMedia":
            if let id = args["jobId"] as? String { essMedia.cancel(id) }
            result(nil)
        case "readLocalAlbumGridThumbnail":
            guard let id = args["assetId"] as? String, let pixels = args["pixelSize"] as? Int else {
                result(nil); return
            }
            gridThumbnails.read(assetID: id, pixels: pixels, fitPixels: args["fitPixelSize"] as? Int,
                                clientID: args["requestId"] as? Int) { data in
                result(data.map { FlutterStandardTypedData(bytes: $0) })
            }
        case "cancelLocalAlbumGridThumbnail":
            if let id = args["requestId"] as? Int { gridThumbnails.cancel(clientID: id) }
            result(nil)
        case "prepareLocalMedia":
            guard let request = try? LocalMediaProcessor(args) else {
                result(error("invalid_arguments", "本地媒体处理参数无效。")); return
            }
            let job = BlockOperation()
            job.addExecutionBlock { [weak job] in
                let outcome = Result { try request.prepare { job?.isCancelled != false } }
                DispatchQueue.main.async {
                    switch outcome {
                    case .success(let info): result(info)
                    case .failure: result(self.error("conversion_failed", "无法处理所选文件，请重试。"))
                    }
                }
            }
            localJobs.addOperation(job)
        case "saveConfirmedMedia":
            guard let source = args["sourcePath"] as? String, let video = args["isVideo"] as? Bool else {
                result(error("invalid_arguments", "缺少待保存文件。")); return
            }
            saveConfirmedMedia(source: source, video: video, result: result)
        case "releaseCameraCover":
            if let path = args["sourcePath"] as? String { captureCoordinator.releaseCameraCover(path: path) }
            result(nil)
        case "capturePhoto":
            guard !previewPresented else {
                result(error("busy", "请先关闭当前媒体预览。")); return
            }
            captureCoordinator.capture(arguments: args, result: result)
        case "currentAlbumImageVersion", "currentAlbumMediaVersion":
            guard let id = args["assetId"] as? String, !id.isEmpty else {
                result(error("invalid_arguments", "缺少照片标识。")); return
            }
            withPhotoAccess(result: result) { [self] in
                worker.async {
                    do {
                        let version = try call.method == "currentAlbumMediaVersion"
                            ? CurrentAlbumMediaExport.currentVersion(id: id)
                            : CurrentAlbumImageExport.currentVersion(id: id)
                        DispatchQueue.main.async { result(version) }
                    } catch {
                        DispatchQueue.main.async { result(self.error("source_unavailable", "无法读取所选照片，请重新选择。")) }
                    }
                }
            }
        case "exportCurrentAlbumMedia":
            guard let id = args["assetId"] as? String, !id.isEmpty,
                  let folder = args["destinationDirectory"] as? String else {
                result(error("invalid_arguments", "缺少媒体标识或草稿目录。")); return
            }
            withPhotoAccess(result: result) { [self] in
                currentMedia.read(id: id, directory: folder, allowLivePhoto: args["allowLivePhoto"] as? Bool ?? true) { [self] value in
                    guard !disposed else { return }
                    guard let value = value else {
                        result(error("source_unavailable", "无法读取所选媒体的当前版本，请重新选择。")); return
                    }
                    guard value["format"] as? String == "livePhoto", let still = value["stillPath"] as? String else {
                        result(value); return
                    }
                    worker.async {
                        guard !self.workerDisposed else { return }
                        self.draftPairs = self.draftPairs.filter { FileManager.default.fileExists(atPath: $0.key) }
                        self.draftPairs[still] = CacheEntry(modificationDate: nil,
                            directory: URL(fileURLWithPath: folder, isDirectory: true), value: value)
                        DispatchQueue.main.async { if !self.disposed { result(value) } }
                    }
                }
            }
        case "exportCurrentAlbumImage":
            guard let id = args["assetId"] as? String, !id.isEmpty,
                  let folder = args["destinationDirectory"] as? String else {
                result(error("invalid_arguments", "缺少照片或草稿目录。")); return
            }
            withPhotoAccess(result: result) { [weak self] in
                self?.currentImages.read(id: id, directory: folder) { value in
                    if let value = value { result(value) }
                    else { result(self?.error("source_unavailable", "无法读取所选照片，请重新选择。")) }
                }
            }
        case "playVideo":
            playVideo(args["videoPath"] as? String, result: result)
        case "importLocalPair":
            importLocalPair(arguments: args, result: result)
        case "releaseImportedPair":
            worker.async {
                if let id = args["assetId"] as? String, let token = self.importedPairs.removeValue(forKey: id) {
                    self.importedSizes.removeValue(forKey: id)
                    self.invalidateCache(id); self.leases.release(token); self.discardReleasedVersions()
                }
                DispatchQueue.main.async { result(nil) }
            }
        case "inspect":
            guard let id = args["assetId"] as? String, !id.isEmpty else {
                result(error("invalid_arguments", "缺少照片标识。")); return
            }
            let refresh = args["refresh"] as? Bool ?? false
            let allowNetwork = args["allowNetwork"] as? Bool ?? true
            let maxVideoBytes = (args["maxVideoBytes"] as? NSNumber)?.int64Value
            if let limit = maxVideoBytes, limit <= 0 { result(error("invalid_argument", "视频大小限制必须大于零。")); return }
            withPhotoAccess(result: result) { [weak self] in self?.inspect(id, refresh: refresh, allowNetwork: allowNetwork, maxVideoBytes: maxVideoBytes, result: result) }
        case "preview":
            guard let id = args["assetId"] as? String, args["format"] as? String == "livePhoto" else {
                result(error("unsupported", "只有已识别的系统实况照片支持动态预览。")); return
            }
            guard let stillPath = args["stillPath"] as? String, let videoPath = args["videoPath"] as? String else {
                result(error("invalid_arguments", "缺少已读取的实况原始资源路径。")); return
            }
            let playOnce = args["playOnce"] as? Bool ?? false
            preview(id, stillPath: stillPath, videoPath: videoPath, playOnce: playOnce, result: result)
        case "retainResources":
            guard let id = args["assetId"] as? String, let stillPath = args["stillPath"] as? String else {
                result(error("invalid_arguments", "缺少原始资源标识或路径。")); return
            }
            worker.async {
                do {
                    guard let cached = self.snapshot(id, stillPath: stillPath, videoPath: args["videoPath"] as? String) else {
                        self.reply(result, error: nil, code: "resource_unavailable", message: "原始缓存已失效，请重新读取后导出。"); return
                    }
                    let token = try self.leases.retain(value: cached.value, directory: cached.directory,
                        stillPath: stillPath, videoPath: args["videoPath"] as? String)
                    DispatchQueue.main.async { result(token) }
                } catch { self.reply(result, error: error, code: "resource_unavailable") }
            }
        case "releaseResources":
            guard let token = args["token"] as? String else {
                result(error("invalid_arguments", "缺少原始资源租约。")); return
            }
            worker.async {
                self.leases.release(token)
                self.discardReleasedVersions()
                DispatchQueue.main.async { result(nil) }
            }
        case "getExportDirectory":
            worker.async {
                do {
                    let url = try Self.exportDirectory()
                    DispatchQueue.main.async { result(url.path) }
                } catch {
                    self.reply(result, error: error, code: "export_directory_failed")
                }
            }
        case "shareExport": share(args, result: result)
        default: result(FlutterMethodNotImplemented)
        }
    }

    private func withPhotoAccess(result: @escaping FlutterResult, action: @escaping () -> Void) {
        let status: PHAuthorizationStatus
        if #available(iOS 14, *) { status = PHPhotoLibrary.authorizationStatus(for: .readWrite) }
        else { status = PHPhotoLibrary.authorizationStatus() }
        func accept(_ status: PHAuthorizationStatus) {
            DispatchQueue.main.async {
                guard !self.disposed else { return }
                if status == .authorized { action(); return }
                if #available(iOS 14, *), status == .limited { action(); return }
                result(self.error("permission_denied", "无法读取照片。请在系统设置中允许照片访问；有限访问只能读取已选择的照片。"))
            }
        }
        if status == .notDetermined {
            if #available(iOS 14, *) { PHPhotoLibrary.requestAuthorization(for: .readWrite, handler: accept) }
            else { PHPhotoLibrary.requestAuthorization(accept) }
        } else { accept(status) }
    }

    private func inspect(_ id: String, refresh: Bool, allowNetwork: Bool, maxVideoBytes: Int64?, result: @escaping FlutterResult) {
        worker.async { [self] in
            guard !self.workerDisposed else { return }
            if let pending = self.pending[id] {
                if refresh || allowNetwork != pending.allowNetwork || maxVideoBytes != pending.maxVideoBytes {
                    // A foreground request must not inherit an offline preload failure.
                    pending.callbacks.append { _ in self.inspect(id, refresh: refresh, allowNetwork: allowNetwork, maxVideoBytes: maxVideoBytes, result: result) }
                } else { pending.callbacks.append(result) }
                return
            }
            if refresh { self.invalidateCache(id) }
            let inspection = Inspection(token: self.gate.begin(id), allowNetwork: allowNetwork, maxVideoBytes: maxVideoBytes, result: result)
            self.pending[id] = inspection
            let timeout = DispatchWorkItem { [weak self, weak inspection] in
                guard let self = self, let inspection = inspection else { return }
                self.finish(id, inspection: inspection,
                    value: self.error("resource_timeout", "原始资源读取超过 180 秒，已取消请求。请检查网络和 iCloud 原件状态后重试。"),
                    discardFiles: true)
            }
            inspection.timeout = timeout
            self.worker.asyncAfter(deadline: .now() + 180, execute: timeout)
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
                self.invalidateCache(id)
                self.finish(id, inspection: inspection, value: self.error("asset_unavailable", "照片已删除、权限受限或当前相册中不可访问。")); return
            }
            inspection.standaloneVideo = asset.mediaType == .video
            guard asset.mediaType == .image || asset.mediaType == .video else {
                self.invalidateCache(id)
                self.finish(id, inspection: inspection, value: self.error("unsupported", "仅支持照片与视频。")); return
            }
            if let cached = self.cache[id], MediaResourceCache.canReuse(cached.value,
                cachedDate: cached.modificationDate, assetDate: asset.modificationDate, refresh: refresh) {
                if let limit = maxVideoBytes, asset.mediaType == .video, let path = cached.value["videoPath"] as? String,
                   Self.fileSize(URL(fileURLWithPath: path)) > limit {
                    self.finish(id, inspection: inspection, value: self.videoTooLarge(limit))
                    return
                }
                self.albumBudget.touch(cached.directory)
                self.finish(id, inspection: inspection, value: cached.value); return
            }
            self.invalidateCache(id)
            do {
                let root = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                if albumSession == nil {
                    albumSession = try AlbumCacheSession(root: root.appendingPathComponent("LivePhotoDemo", isDirectory: true))
                }
                guard let albumSession = albumSession else { throw POSIXError(.EIO) }
                let directory = albumSession.directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                let originals = directory.appendingPathComponent("originals", isDirectory: true)
                inspection.directory = directory
                guard self.reserve(0, in: directory) else {
                    self.finish(id, inspection: inspection, value: self.error("cache_full", "相册缓存空间不足。"), discardFiles: true)
                    return
                }
                try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
                let resources = PHAssetResource.assetResources(for: asset).filter { asset.mediaType != .video || $0.type == .video }
                guard !resources.isEmpty else { throw POSIXError(.ENOENT) }
                self.writeResources(resources, id: id, inspection: inspection, into: originals) { [weak self, weak inspection] written, diagnostics, warnings in
                    guard let self = self, let inspection = inspection else { return }
                    if asset.mediaType == .video {
                        self.describeVideo(asset, directory: directory, written: written, warnings: warnings, inspection: inspection)
                        return
                    }
                    self.describe(asset: asset, directory: directory, resources: resources, written: written,
                                  diagnostics: diagnostics, warnings: warnings, inspection: inspection)
                }
            } catch { self.finish(id, inspection: inspection, value: self.error("resource_failed", error.localizedDescription), discardFiles: true) }
        }
    }

    private func writeResources(_ resources: [PHAssetResource], id: String, inspection: Inspection,
                                into directory: URL,
                                completion: @escaping ([[String: Any]], [[String: Any]], [String]) -> Void) {
        guard gate.isCurrent(id, token: inspection.token) else { return }
        inspection.resourceReadStartedAt = DispatchTime.now().uptimeNanoseconds
        inspection.resourceReadMode = resources.count > 1 ? "parallel" : "serial"
        let batch = MediaResourceReadBatch<ResourceReadResult>(count: resources.count, limit: 2,
            start: { [weak self, weak inspection] index in
                guard let self = self, let inspection = inspection else { return }
                self.readResource(resources, index: index, id: id, inspection: inspection, into: directory)
            }, cancel: { [weak inspection] index in
                inspection?.writers.removeValue(forKey: index)?.cancel()
            }, completion: { [weak self, weak inspection] results in
                guard let self = self, let inspection = inspection,
                      self.gate.isCurrent(id, token: inspection.token) else { return }
                inspection.resourceReadMillis = Self.elapsedMillis(since: inspection.resourceReadStartedAt)
                inspection.readBatch = nil
                completion(results.compactMap { $0.written }, results.map { $0.diagnostic },
                           results.compactMap { $0.warning })
            })
        inspection.readBatch = batch
        batch.start()
    }

    private func readResource(_ resources: [PHAssetResource], index: Int, id: String,
                              inspection: Inspection, into directory: URL) {
        guard gate.isCurrent(id, token: inspection.token), inspection.readBatch?.isActive(index) == true else { return }
        let resource = resources[index]
        let originalName = (resource.originalFilename as NSString).lastPathComponent
        let name = String(format: "%02d-", index + 1) + (originalName.isEmpty ? "resource" : originalName)
        let file = directory.appendingPathComponent(name)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = inspection.allowNetwork
        let writer: MediaResourceFileWrite
        do {
            writer = try MediaResourceFileWrite(file: file)
            inspection.writers[index] = writer
        } catch {
            finish(id, inspection: inspection, value: self.error("resource_write_failed", error.localizedDescription), discardFiles: true)
            return
        }
        let manager = PHAssetResourceManager.default()
        let requestID = manager.requestData(for: resource, options: options, dataReceivedHandler: { [weak inspection] data in
            // A large video can arrive faster than disk IO. Finish each write
            // before Photos recycles its chunk or submits more data.
            let append = {
                guard let inspection = inspection, !inspection.cutoff, self.gate.isCurrent(id, token: inspection.token),
                      inspection.readBatch?.isActive(index) == true, inspection.writers[index] === writer else { return }
                guard let folder = inspection.directory else { return }
                let chunk = Int64(data.count)
                // A Live Photo's paired movie is a photo resource, not a standalone video.
                var rejection: FlutterError?
                if inspection.standaloneVideo && index == 0, let limit = inspection.maxVideoBytes,
                   chunk > limit - inspection.videoBytesRead {
                    rejection = self.videoTooLarge(limit)
                } else if !self.reserve(chunk, in: folder) {
                    rejection = self.error("cache_full", "相册缓存空间不足，请减少选择或释放先前的结果。")
                }
                if let rejection = rejection {
                    inspection.cutoff = true
                    // Let Photos return from its data callback before cancelling the underlying request.
                    self.worker.async { self.finish(id, inspection: inspection, value: rejection, discardFiles: true) }
                    return
                }
                if inspection.standaloneVideo && index == 0 { inspection.videoBytesRead += chunk }
                writer.append(data)
            }
            if DispatchQueue.getSpecific(key: self.workerKey) == true { append() }
            else { self.worker.sync(execute: append) }
        }, completionHandler: { [weak inspection] error in
            self.worker.async {
                guard let inspection = inspection, !inspection.cutoff, self.gate.isCurrent(id, token: inspection.token),
                      inspection.readBatch?.isActive(index) == true, inspection.writers[index] === writer else { return }
                inspection.writers.removeValue(forKey: index)
                let failure = writer.finish(error: error)
                var written: [String: Any]?
                var warning: String?
                var descriptor: [String: Any] = ["resourceType": resource.type.rawValue,
                    "resourceTypeName": Self.role(resource.type), "originalFilename": resource.originalFilename,
                    "uniformTypeIdentifier": resource.uniformTypeIdentifier, "exportName": name]
                let bytes = Self.fileSize(file)
                if failure == nil, bytes > 0 {
                    written = ["path": file.path, "name": name, "role": Self.role(resource.type),
                        "mimeType": Self.mimeType(resource.uniformTypeIdentifier), "bytes": bytes, "isOriginal": true]
                    descriptor["bytes"] = bytes
                    descriptor["readSucceeded"] = true
                } else {
                    try? FileManager.default.removeItem(at: file)
                    let message = failure?.localizedDescription ?? "资源为空文件"
                    descriptor["readSucceeded"] = false
                    descriptor["error"] = message
                    warning = "\(resource.originalFilename)：\(message)。如资源在 iCloud 中，请联网后重试。"
                }
                inspection.readBatch?.complete(index, value: ResourceReadResult(
                    written: written, diagnostic: descriptor, warning: warning))
            }
        })
        writer.setCancellation { manager.cancelDataRequest(requestID) }
    }

    private func describe(asset: PHAsset, directory: URL, resources: [PHAssetResource], written: [[String: Any]],
                          diagnostics: [[String: Any]], warnings: [String], inspection: Inspection) {
        guard gate.isCurrent(asset.localIdentifier, token: inspection.token) else { return }
        inspection.validationStartedAt = DispatchTime.now().uptimeNanoseconds
        let photoPath = written.first { $0["role"] as? String == "originalPhoto" }?["path"] as? String
        let videoPath = written.first { $0["role"] as? String == "pairedVideo" }?["path"] as? String
        var metadata: [String: Any] = ["source": "PHAssetResourceManager", "resourceCount": resources.count,
            "resources": diagnostics, "mediaSubtypes": asset.mediaSubtypes.rawValue,
            "pixelWidth": asset.pixelWidth, "pixelHeight": asset.pixelHeight,
            "durationSeconds": asset.duration, "pairingAuthority": "Photos asset resource association",
            "previewVersion": "original", "originalBytesPreserved": true]
        let formatter = ISO8601DateFormatter()
        if let date = asset.creationDate { metadata["creationDate"] = formatter.string(from: date) }
        if let date = asset.modificationDate { metadata["modificationDate"] = formatter.string(from: date) }
        var readableImage = false
        var imageIdentifier: String?
        if let path = photoPath, let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
           CGImageSourceGetCount(source) > 0 {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
            metadata["imageWidth"] = properties[kCGImagePropertyPixelWidth as String]
            metadata["imageHeight"] = properties[kCGImagePropertyPixelHeight as String]
            metadata["imageOrientation"] = properties[kCGImagePropertyOrientation as String]
            // MakerApple 17 is preserved as best-effort evidence, never fabricated.
            if let maker = properties[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any] {
                imageIdentifier = maker["17"] as? String
                metadata["imageContentIdentifier"] = imageIdentifier
                if imageIdentifier != nil { metadata["imageIdentifierSource"] = "ImageIO MakerApple[17]" }
            }
            let thumbnailOptions: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 64, kCGImageSourceCreateThumbnailWithTransform: true]
            readableImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) != nil
        }
        guard let videoPath = videoPath else {
            completeDescription(asset: asset, directory: directory, written: written, diagnostics: diagnostics,
                                metadata: metadata, warnings: warnings, readableImage: readableImage,
                                playableVideo: false, pairingMatches: nil, inspection: inspection)
            return
        }
        let video = AVURLAsset(url: URL(fileURLWithPath: videoPath))
        inspection.videoAsset = video
        let keys = ["playable", "tracks", "duration", "metadata"]
        video.loadValuesAsynchronously(forKeys: keys) {
            self.worker.async {
                guard self.gate.isCurrent(asset.localIdentifier, token: inspection.token) else { return }
                var videoMetadata = metadata
                videoMetadata.merge(StandaloneVideo.metadata(video)) { _, new in new }
                var videoWarnings = warnings
                let loaded = keys.allSatisfy { video.statusOfValue(forKey: $0, error: nil) == .loaded }
                let duration = CMTimeGetSeconds(video.duration)
                let playable = loaded && video.isPlayable && !video.tracks(withMediaType: .video).isEmpty
                    && duration.isFinite && duration > 0
                videoMetadata["videoHasPlayableTrack"] = playable
                if duration.isFinite { videoMetadata["videoDurationSeconds"] = duration }
                videoMetadata["videoHasAudioTrack"] = !video.tracks(withMediaType: .audio).isEmpty
                let identifiers = AVMetadataItem.metadataItems(from: video.metadata,
                    filteredByIdentifier: .quickTimeMetadataContentIdentifier)
                let videoIdentifier = identifiers.first?.stringValue
                videoMetadata["videoContentIdentifier"] = videoIdentifier
                var pairingMatches: Bool?
                if let photoIdentifier = imageIdentifier, let videoIdentifier = videoIdentifier {
                    pairingMatches = photoIdentifier == videoIdentifier
                    videoMetadata["pairingIdentifiersMatch"] = pairingMatches
                    if pairingMatches == false { videoWarnings.append("图片与视频的配对标识不一致，不能作为完整实况照片导出。") }
                } else {
                    videoWarnings.append("未能同时读取图片与视频内嵌的配对标识；配对依据为 Photos 的原始资源关联，内嵌元数据随原文件保留。")
                }
                if !playable { videoWarnings.append("配对视频未通过 AVFoundation 可播放视频轨道检查。") }
                self.completeDescription(asset: asset, directory: directory, written: written, diagnostics: diagnostics,
                    metadata: videoMetadata, warnings: videoWarnings, readableImage: readableImage,
                    playableVideo: playable, pairingMatches: pairingMatches, inspection: inspection)
            }
        }
    }

    private func completeDescription(asset: PHAsset, directory: URL, written: [[String: Any]],
                                     diagnostics: [[String: Any]], metadata: [String: Any], warnings: [String],
                                     readableImage: Bool, playableVideo: Bool, pairingMatches: Bool?, inspection: Inspection) {
        guard gate.isCurrent(asset.localIdentifier, token: inspection.token) else { return }
        let isLive = asset.mediaSubtypes.contains(.photoLive)
        let evidence = diagnostics.compactMap { item -> MediaResourceEvidence? in
            guard item["readSucceeded"] as? Bool == true, let type = item["resourceType"] as? Int,
                  let bytes = item["bytes"] as? Int64 else { return nil }
            return MediaResourceEvidence(type: type, bytes: bytes)
        }
        let assessment = MediaResourceValidation.assess(isLive: isLive, resources: evidence, expectedCount: diagnostics.count,
            readableImage: readableImage, playableVideo: playableVideo, pairingMatches: pairingMatches)
        var metadata = metadata
        metadata["resourceReadMillis"] = inspection.resourceReadMillis
        metadata["resourceReadMode"] = inspection.resourceReadMode
        metadata["validationMillis"] = Self.elapsedMillis(since: inspection.validationStartedAt)
        metadata["totalPreparationMillis"] = Self.elapsedMillis(since: inspection.preparationStartedAt)
        var warnings = warnings
        if !readableImage { warnings.append("无法解码原始静态图片；不声明完整导出可用。") }
        if isLive && !assessment.exportReady { warnings.append("实况照片资源不完整或校验失败，完整导出已禁用。") }
        var value: [String: Any] = ["assetId": asset.localIdentifier, "platform": "ios",
            "format": isLive ? "livePhoto" : "still", "status": assessment.status,
            "displayName": diagnostics.first?["originalFilename"] as? String ?? "照片",
            "resources": written, "metadata": metadata, "warnings": warnings,
            "canPreview": assessment.canPreview, "exportReady": assessment.exportReady]
        value["stillPath"] = written.first { $0["role"] as? String == "originalPhoto" }?["path"]
        value["videoPath"] = written.first { $0["role"] as? String == "pairedVideo" }?["path"]
        publish(asset, directory: directory, value: value, written: written, inspection: inspection)
    }

    private func describeVideo(_ asset: PHAsset, directory: URL, written: [[String: Any]],
                               warnings: [String], inspection: Inspection) {
        do {
            guard warnings.isEmpty, let video = written.first, let path = video["path"] as? String else {
                throw NSError(domain: "live_photo_kit", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: warnings.first ?? "相册中缺少视频原件。"])
            }
            let movie = AVURLAsset(url: URL(fileURLWithPath: path))
            let poster = try StandaloneVideo.poster(for: movie)
            let image = directory.appendingPathComponent("poster.jpg")
            guard reserve(Int64(poster.count), in: directory) else {
                finish(asset.localIdentifier, inspection: inspection, value: error("cache_full", "相册缓存空间不足。"), discardFiles: true)
                return
            }
            try poster.write(to: image, options: .atomic)
            let cover: [String: Any] = ["path": image.path, "name": image.lastPathComponent, "role": "videoCover",
                "mimeType": "image/jpeg", "bytes": Int64(poster.count), "isOriginal": false]
            let resources = [cover] + written
            var metadata = StandaloneVideo.metadata(movie)
            metadata["videoDurationMs"] = metadata["durationMs"]
            let value: [String: Any] = ["assetId": asset.localIdentifier, "platform": "ios", "format": "video",
                "status": "verified", "displayName": PHAssetResource.assetResources(for: asset).first { $0.type == .video }?.originalFilename ?? "视频",
                "resources": resources, "metadata": metadata, "warnings": warnings, "canPreview": true,
                "exportReady": true, "stillPath": image.path, "videoPath": path]
            publish(asset, directory: directory, value: value, written: resources, inspection: inspection)
        } catch {
            finish(asset.localIdentifier, inspection: inspection,
                   value: self.error("resource_unavailable", error.localizedDescription), discardFiles: true)
        }
    }

    private func videoTooLarge(_ limit: Int64) -> FlutterError {
        let mib: Int64 = 1024 * 1024
        let label = limit % mib == 0 ? "\(limit / mib) MiB" : "\(limit) 字节"
        return error("video_too_large", "视频大小超过 \(label)，请选择其他视频。")
    }

    private func reserve(_ bytes: Int64, in directory: URL) -> Bool {
        guard let victims = albumBudget.reserve(directory, additionalBytes: bytes, pinned: { self.leases.matchesRetained(directory: $0) }) else { return false }
        for folder in victims {
            if let id = cache.first(where: { $0.value.directory == folder })?.key { invalidateCache(id) }
        }
        return true
    }

    private func publish(_ asset: PHAsset, directory: URL, value: [String: Any],
                         written: [[String: Any]], inspection: Inspection) {
        let bytes = written.reduce(Int64(0)) { $0 + ($1["bytes"] as? Int64 ?? 0) }
        albumBudget.insert(directory, bytes: bytes)
        cache[asset.localIdentifier] = CacheEntry(modificationDate: asset.modificationDate, directory: directory, value: value)
        finish(asset.localIdentifier, inspection: inspection, value: value)
    }

    private func importLocalPair(arguments: [String: Any], result: @escaping FlutterResult) {
        worker.async { [self] in
            var directory: URL?
            let id = "import-" + UUID().uuidString
            do {
                guard !self.workerDisposed else {
                    throw LocalPairImportError(code: "unavailable", message: "媒体插件已关闭。")
                }
                guard self.pairImports.count < 2, self.importedPairs.count < 16 else {
                    throw LocalPairImportError(code: "busy", message: "媒体准备繁忙，请稍后重试。")
                }
                guard let imagePath = arguments["stillPath"] as? String,
                      let videoPath = arguments["videoPath"] as? String, imagePath != videoPath else {
                    throw LocalPairImportError.invalid
                }
                let expectations = try [
                    LocalImportExpectation(sha256: arguments["expectedStillSha256"], bytes: arguments["expectedStillBytes"]),
                    LocalImportExpectation(sha256: arguments["expectedVideoSha256"], bytes: arguments["expectedVideoBytes"])]
                let sources = try [LocalImportSource(path: imagePath), LocalImportSource(path: videoPath)]
                guard !sources[0].isSameFile(as: sources[1]) else { throw LocalPairImportError.invalid }
                let budget: Int64 = 256 * 1024 * 1024
                let remaining = budget - self.importedSizes.values.reduce(0, +)
                guard sources[0].bytes <= remaining, sources[1].bytes <= remaining - sources[0].bytes else {
                    throw LocalPairImportError.full
                }
                self.importedSizes[id] = sources[0].bytes + sources[1].bytes
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoPair-" + UUID().uuidString)
                directory = folder
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let image = folder.appendingPathComponent("image")
                let pendingMovie = folder.appendingPathComponent("video.pending")
                let imageReceipt = try sources[0].copy(to: image, expected: expectations[0], maxBytes: remaining)
                let movieReceipt = try sources[1].copy(to: pendingMovie, expected: expectations[1], maxBytes: remaining - imageReceipt.bytes)
                try sources.forEach { try $0.validate() }
                let videoType = try LocalImportVideoType(header: movieReceipt.header)
                // AVFoundation uses the extension as well as the bytes. Never
                // retain a caller's .bin, missing, or misleading extension.
                let movie = folder.appendingPathComponent("video." + videoType.fileExtension)
                try FileManager.default.moveItem(at: pendingMovie, to: movie)
                guard let imageSource = CGImageSourceCreateWithURL(image as CFURL, nil),
                      let imageType = CGImageSourceGetType(imageSource),
                      CGImageSourceCreateThumbnailAtIndex(imageSource, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 64] as CFDictionary) != nil else {
                    throw NSError(domain: "live_photo_kit", code: 5, userInfo: [NSLocalizedDescriptionKey: "图片不能解码。"])
                }
                let videoMime = videoType.mimeType
                let asset = AVURLAsset(url: movie)
                let pending = PairImport(directory: folder, asset: asset, result: result)
                self.pairImports[id] = pending
                let timeout = DispatchWorkItem { [weak self] in
                    guard let owner = self, owner.pairImports[id] === pending else { return }
                    asset.cancelLoading()
                    owner.finishPairImport(id, value: owner.error("resource_unavailable", "本地视频准备超时。"), keep: false)
                }
                pending.timeout = timeout
                self.worker.asyncAfter(deadline: .now() + 30, execute: timeout)
                let keys = ["playable", "tracks", "duration"]
                asset.loadValuesAsynchronously(forKeys: keys) {
                    self.worker.async {
                        guard !self.workerDisposed, self.pairImports[id] === pending else { return }
                        do {
                            guard keys.allSatisfy({ asset.statusOfValue(forKey: $0, error: nil) == .loaded }), asset.isPlayable,
                                  !asset.tracks(withMediaType: .video).isEmpty,
                                  CMTimeGetSeconds(asset.duration).isFinite, CMTimeGetSeconds(asset.duration) > 0 else {
                                throw NSError(domain: "live_photo_kit", code: 6, userInfo: [NSLocalizedDescriptionKey: "视频无法播放。"])
                            }
                            try sources.forEach { try $0.validate() }
                            let resources: [[String: Any]] = [
                                ["path": image.path, "name": image.lastPathComponent, "role": "image", "mimeType": Self.mimeType(imageType as String), "bytes": imageReceipt.bytes, "sha256": imageReceipt.sha256, "isOriginal": false],
                                ["path": movie.path, "name": movie.lastPathComponent, "role": "video", "mimeType": videoMime, "bytes": movieReceipt.bytes, "sha256": movieReceipt.sha256, "isOriginal": false]]
                            let value: [String: Any] = ["assetId": id, "platform": "ios", "format": "portableMotion", "status": "verified",
                                "canPreview": true, "exportReady": true, "stillPath": image.path, "videoPath": movie.path,
                                "resources": resources, "metadata": StandaloneVideo.metadata(asset)]
                            self.cache[id] = CacheEntry(modificationDate: nil, directory: folder, value: value)
                            self.importedPairs[id] = try self.leases.retain(value: value, directory: folder, stillPath: image.path, videoPath: movie.path)
                            self.finishPairImport(id, value: value, keep: true)
                        } catch {
                            self.invalidateCache(id)
                            self.finishPairImport(id, value: self.error((error as? LocalPairImportError)?.code ?? "resource_unavailable", error.localizedDescription), keep: false)
                        }
                    }
                }
            } catch {
                self.importedSizes.removeValue(forKey: id)
                if let directory = directory { try? FileManager.default.removeItem(at: directory) }
                let code = (error as? LocalPairImportError)?.code ?? "resource_unavailable"
                DispatchQueue.main.async { result(self.error(code, error.localizedDescription)) }
            }
        }
    }

    private func finishPairImport(_ id: String, value: Any, keep: Bool) {
        guard let pending = pairImports.removeValue(forKey: id) else { return }
        pending.timeout?.cancel(); pending.timeout = nil
        if !keep { importedSizes.removeValue(forKey: id); try? FileManager.default.removeItem(at: pending.directory) }
        DispatchQueue.main.async { pending.result(value) }
    }

    private func invalidateCache(_ id: String) {
        guard let old = cache.removeValue(forKey: id) else { return }
        if leases.matchesRetained(directory: old.directory) {
            retainedVersions[old.directory] = old
        } else {
            albumBudget.remove(old.directory)
        }
        leases.retire(old.directory)
    }

    private func discardReleasedVersions() {
        for directory in Array(retainedVersions.keys) where !leases.matchesRetained(directory: directory) {
            retainedVersions.removeValue(forKey: directory)
            albumBudget.remove(directory)
        }
    }

    private func snapshot(_ id: String, stillPath: String, videoPath: String?) -> CacheEntry? {
        func matches(_ entry: CacheEntry) -> Bool {
            entry.value["assetId"] as? String == id && entry.value["stillPath"] as? String == stillPath &&
                entry.value["videoPath"] as? String == videoPath
        }
        // Flutter preserves its draft path spelling; the OS home may use the
        // /var alias for /private/var. Compare the two exact registered files.
        if !draftPairs.isEmpty, let movie = videoPath {
            let still = URL(fileURLWithPath: stillPath).standardizedFileURL.resolvingSymlinksInPath().path
            if let draft = draftPairs[still], draft.value["assetId"] as? String == id,
               draft.value["videoPath"] as? String == URL(fileURLWithPath: movie).standardizedFileURL.resolvingSymlinksInPath().path {
                return draft
            }
        }
        if let current = cache[id], matches(current) { return current }
        return retainedVersions.values.first(where: matches)
    }

    func recordedPlaybackFile(arguments: [String: Any],
                              completion: @escaping (RecordedPlaybackFile?, FlutterError?) -> Void) {
        guard !disposed, let receipt = captureCoordinator.lastRecording,
              arguments["format"] as? String == "video" else {
            completion(nil, error("resource_unavailable", "没有可回放的录像草稿。")); return
        }
        worker.async {
            let file = try? RecordedPlaybackFile(cover: receipt.cover, movie: receipt.movie, arguments: arguments)
            DispatchQueue.main.async {
                guard let file = file, !self.disposed else {
                    completion(nil, self.error("resource_unavailable", "录像草稿不可读取。")); return
                }
                completion(file, nil)
            }
        }
    }

    /// Share the worker-owned cache validation with inline views. Never refetch
    /// Photos or trust caller paths: snapshot creation and invalidation serialize.
    func inlinePreviewSnapshot(arguments: [String: Any],
                               completion: @escaping (MediaPreviewSnapshot?, FlutterError?) -> Void) {
        guard !disposed else {
            completion(nil, error("unavailable", "媒体插件已关闭。")); return
        }
        guard ["livePhoto", "portableMotion"].contains(arguments["format"] as? String ?? "") else {
            completion(nil, error("unsupported", "仅支持已识别的系统实况照片。")); return
        }
        guard let id = arguments["assetId"] as? String, !id.isEmpty,
              let stillPath = arguments["stillPath"] as? String, !stillPath.isEmpty,
              let videoPath = arguments["videoPath"] as? String, !videoPath.isEmpty else {
            completion(nil, error("invalid_arguments", "缺少实况标识或已读取的原始资源路径。")); return
        }
        worker.async {
            var snapshot: MediaPreviewSnapshot?
            var failure: FlutterError?
            do {
                guard !self.workerDisposed, let cached = self.snapshot(id, stillPath: stillPath, videoPath: videoPath) else {
                    throw NSError(domain: "live_photo_kit", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "原始实况缓存已失效，请重新读取后预览。"])
                }
                guard cached.value["format"] as? String == arguments["format"] as? String else {
                    throw NSError(domain: "live_photo_kit", code: 2)
                }
                snapshot = try cached.previewSnapshot()
            } catch {
                failure = self.error("resource_unavailable", error.localizedDescription)
            }
            DispatchQueue.main.async {
                guard !self.disposed else {
                    completion(nil, self.error("unavailable", "媒体插件已关闭。")); return
                }
                completion(snapshot, failure)
            }
        }
    }

    private func preview(_ id: String, stillPath: String, videoPath: String,
                         playOnce: Bool, result: @escaping FlutterResult) {
        guard !captureCoordinator.isCapturing, !previewPresented, let host = presenter(), host.presentedViewController == nil else {
            result(error("busy", "请先关闭当前页面后重试。")); return
        }
        worker.async {
            do {
                guard let cached = self.snapshot(id, stillPath: stillPath, videoPath: videoPath) else {
                    self.reply(result, error: nil, code: "resource_unavailable", message: "原始实况缓存已失效，请重新读取后预览。"); return
                }
                // This queue also owns cache invalidation, so refresh cannot
                // delete the originals between validation and snapshot creation.
                let snapshot = try cached.previewSnapshot()
                DispatchQueue.main.async {
                    guard !self.disposed else { return }
                    guard !self.captureCoordinator.isCapturing, self.presenter() === host, host.presentedViewController == nil, !self.previewPresented else {
                        result(self.error("busy", "请先关闭当前页面后重试。")); return
                    }
                    self.previewPresented = true
                    let controller = LivePhotoPreviewController(snapshot: snapshot, playOnce: playOnce) { played, failure in
                        self.previewPresented = false
                        self.presentedController = nil
                        if let failure = failure { result(self.error("playback_failed", failure)) }
                        else { result(["opened": true, "played": played]) }
                    }
                    controller.modalPresentationStyle = .fullScreen
                    self.presentedController = controller
                    host.present(controller, animated: true)
                }
            } catch { self.reply(result, error: error, code: "resource_unavailable") }
        }
    }

    private func playVideo(_ path: String?, result: @escaping FlutterResult) {
        guard let path = path else { result(error("invalid_arguments", "缺少视频路径。")); return }
        guard !captureCoordinator.isCapturing, !previewPresented,
              let host = presenter(), host.viewIfLoaded?.window != nil, host.presentedViewController == nil else {
            result(error("busy", "请先关闭当前页面。")); return
        }
        do {
            let source = try LocalImportSource(path: path)
            try source.validate()
            let controller = StandaloneVideoPlayer()
            controller.player = AVPlayer(url: URL(fileURLWithPath: path))
            controller.modalPresentationStyle = .fullScreen
            controller.completion = { [weak self] failed in
                self?.previewPresented = false
                self?.presentedController = nil
                if failed { result(FlutterError(code: "playback_failed", message: "视频播放失败。", details: nil)) }
                else { result(nil) }
            }
            previewPresented = true
            presentedController = controller
            host.present(controller, animated: true) { controller.startPlayback() }
        } catch { result(self.error("resource_unavailable", error.localizedDescription)) }
    }

    private func share(_ args: [String: Any], result: @escaping FlutterResult) {
        guard let paths = args["files"] as? [String], !paths.isEmpty,
              let directory = args["directory"] as? String,
              let bundlePath = args["bundlePath"] as? String else {
            result(error("invalid_arguments", "没有可分享的导出文件。")); return
        }
        worker.async {
            do {
                let root = try Self.exportDirectory().resolvingSymlinksInPath().standardizedFileURL
                let folder = URL(fileURLWithPath: directory).resolvingSymlinksInPath().standardizedFileURL
                guard folder.path.hasPrefix(root.path + "/") else { throw MediaShareError.outsideExports }
                let files = paths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL }
                guard files.allSatisfy({ $0.path.hasPrefix(folder.path + "/") && Self.fileSize($0) > 0 }),
                      files.contains(where: { $0.lastPathComponent == "manifest.json" }) else {
                    throw MediaShareError.invalidFiles
                }
                let bundle = URL(fileURLWithPath: bundlePath).resolvingSymlinksInPath().standardizedFileURL
                guard bundle.path.hasPrefix(folder.path + "/"), bundle.pathExtension.lowercased() == "zip",
                      Self.fileSize(bundle) > 0 else { throw MediaShareError.invalidFiles }
                DispatchQueue.main.async {
                    guard !self.disposed else { return }
                    guard !self.captureCoordinator.isCapturing, let host = self.presenter(), host.presentedViewController == nil else {
                        result(self.error("busy", "请先关闭当前页面后分享。")); return
                    }
                    let activity = UIActivityViewController(activityItems: [bundle], applicationActivities: nil)
                    activity.completionWithItemsHandler = { _, _, _, failure in
                        self.presentedController = nil
                        if let failure = failure { result(self.error("share_failed", failure.localizedDescription)) }
                        else { result(nil) }
                    }
                    if let popover = activity.popoverPresentationController {
                        popover.sourceView = host.view
                        popover.sourceRect = CGRect(x: host.view.bounds.midX, y: host.view.bounds.midY, width: 1, height: 1)
                        popover.permittedArrowDirections = []
                    }
                    self.presentedController = activity
                    host.present(activity, animated: true)
                }
            } catch { self.reply(result, error: error, code: "share_failed") }
        }
    }

    private func finish(_ id: String, inspection: Inspection, value: Any, discardFiles: Bool = false) {
        // Invalidating first protects a retry from late data/completion callbacks.
        guard gate.finish(id, token: inspection.token) else { return }
        pending.removeValue(forKey: id)
        inspection.timeout?.cancel()
        inspection.readBatch?.cancel()
        inspection.readBatch = nil
        for writer in inspection.writers.values { writer.cancel() }
        inspection.writers.removeAll()
        inspection.videoAsset?.cancelLoading()
        if discardFiles, let directory = inspection.directory {
            albumBudget.remove(directory)
            try? FileManager.default.removeItem(at: directory)
        }
        let callbacks = inspection.callbacks
        DispatchQueue.main.async { callbacks.forEach { $0(value) } }
    }

    private func reply(_ result: @escaping FlutterResult, error: Error?, code: String, message: String? = nil) {
        DispatchQueue.main.async { result(self.error(code, message ?? error?.localizedDescription ?? "操作失败。")) }
    }

    /// The new camera flow writes to Photos only after the user has accepted
    /// the final (possibly edited or compressed) draft and size checks passed.
    private func saveConfirmedMedia(source: String, video: Bool, result: @escaping FlutterResult) {
        let url = URL(fileURLWithPath: source)
        guard url.pathComponents.contains(".photo_kit_drafts"),
              (video ? ["mp4"] : ["jpg", "jpeg", "png"]).contains(url.pathExtension.lowercased()) else {
            result(error("invalid_arguments", "文件不是可保存的拍摄草稿。")); return
        }
        guard let input = try? LocalImportSource(path: source) else {
            result(error("source_unavailable", "拍摄草稿无法读取。")); return
        }
        guard let usage = Bundle.main.object(forInfoDictionaryKey: "NSPhotoLibraryAddUsageDescription") as? String,
              !usage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            result(error("permission_denied", "宿主未配置相册写入权限。")); return
        }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            DispatchQueue.main.async {
                guard !self.disposed else { return }
                guard status == .authorized || status == .limited else {
                    result(self.error("permission_denied", "未授权添加到相册。")); return
                }
                guard (try? input.validate()) != nil else {
                    result(self.error("source_unavailable", "拍摄草稿无法读取。")); return
                }
                PHPhotoLibrary.shared().performChanges {
                    // The caller retains the source until completion. Do not let Photos move it.
                    let request = PHAssetCreationRequest.forAsset()
                    let options = PHAssetResourceCreationOptions()
                    options.shouldMoveFile = false
                    request.addResource(with: video ? .video : .photo, fileURL: url, options: options)
                } completionHandler: { success, _ in
                    DispatchQueue.main.async {
                        if success, (try? input.validate()) != nil { result(true) }
                        else { result(self.error("storage_failed", "未能将文件保存到相册。")) }
                    }
                }
            }
        }
    }

    private func error(_ code: String, _ message: String) -> FlutterError {
        FlutterError(code: code, message: message, details: nil)
    }

    private static func exportDirectory() throws -> URL {
        let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let directory = documents.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        return url
    }

    private static func fileSize(_ file: URL) -> Int64 {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize else { return 0 }
        return Int64(size)
    }

    private static func elapsedMillis(since start: UInt64) -> Int64 {
        Int64((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    }

    private static func mimeType(_ uti: String) -> String {
        UTType(uti)?.preferredMIMEType ?? "application/octet-stream"
    }

    private static func role(_ type: PHAssetResourceType) -> String {
        switch type {
        case .photo: return "originalPhoto"
        case .pairedVideo: return "pairedVideo"
        case .video: return "originalVideo"
        case .audio: return "audio"
        case .alternatePhoto: return "alternatePhoto"
        case .fullSizePhoto: return "fullSizePhoto"
        case .fullSizeVideo: return "fullSizeVideo"
        case .adjustmentData: return "adjustmentData"
        case .adjustmentBasePhoto: return "adjustmentBasePhoto"
        case .fullSizePairedVideo: return "fullSizePairedVideo"
        case .adjustmentBasePairedVideo: return "adjustmentBasePairedVideo"
        default: return "resourceType\(type.rawValue)"
        }
    }
}

private enum MediaShareError: LocalizedError {
    case outsideExports, invalidFiles
    var errorDescription: String? {
        switch self {
        case .outsideExports: return "分享目录必须位于应用 Documents/exports 内。"
        case .invalidFiles: return "导出文件缺失、为空或缺少 manifest.json，请重新导出。"
        }
    }
}
