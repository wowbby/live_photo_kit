import AVFoundation
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Exports the current Photos rendition into a picker-owned draft. All request,
/// writer and cancellation state lives on the same serial queue.
final class CurrentAlbumMediaExport: NSObject, PHPhotoLibraryChangeObserver {
    private typealias Resource = [String: Any]
    private enum Failure: Error { case unavailable }

    private final class Job {
        let key = UUID()
        let id: String
        let folder: URL
        let asset: PHAsset
        let version: String?
        let completion: ([String: Any]?) -> Void
        var files: [URL] = []
        var photoRequest: PHImageRequestID?
        var writer: MediaResourceFileWrite?
        var export: AVAssetExportSession?
        var copying: URL?
        var copySize = 0
        var watchdog: DispatchSourceTimer?
        var lastActivity = ProcessInfo.processInfo.systemUptime
        var progress: Float = 0

        init(_ asset: PHAsset, _ folder: URL, _ completion: @escaping ([String: Any]?) -> Void) {
            self.asset = asset; self.id = asset.localIdentifier; self.folder = folder
            self.version = CurrentAlbumMediaExport.version(asset); self.completion = completion
        }

        func output(_ ext: String) throws -> URL {
            guard CurrentAlbumImageExport.draft(folder.path) == folder else { throw Failure.unavailable }
            let url = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
            files.append(url)
            return url
        }
    }

    private let queue = DispatchQueue(label: "live_photo_kit.current_media", qos: .userInitiated)
    private let copyQueue = DispatchQueue(label: "live_photo_kit.current_video_copy", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Bool>()
    private var jobs: [UUID: Job] = [:]
    private var disposed = false
    private var observing = false

    override init() { super.init(); queue.setSpecific(key: queueKey, value: true) }

    func photoLibraryDidChange(_ change: PHChange) {
        queue.async {
            for job in Array(self.jobs.values) {
                guard let details = change.changeDetails(for: job.asset) else { continue }
                if details.objectWasDeleted || details.assetContentChanged { self.finish(job) }
            }
        }
    }

    private static func asset(_ id: String) throws -> PHAsset {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
              asset.mediaType == .image || asset.mediaType == .video else { throw Failure.unavailable }
        return asset
    }

    private static func version(_ asset: PHAsset) -> String? {
        CurrentAlbumImageExport.sourceVersion(modificationDate: asset.modificationDate, width: asset.pixelWidth, height: asset.pixelHeight)
    }

    static func currentVersion(id: String) throws -> String? { version(try asset(id)) }

    func read(id: String, directory: String, allowLivePhoto: Bool = true, completion: @escaping ([String: Any]?) -> Void) {
        queue.async {
            guard !self.disposed, let asset = try? Self.asset(id),
                  let folder = CurrentAlbumImageExport.draft(directory) else {
                DispatchQueue.main.async { completion(nil) }; return
            }
            if !self.observing { PHPhotoLibrary.shared().register(self); self.observing = true }
            let job = Job(asset, folder, completion)
            self.jobs[job.key] = job
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 120, repeating: 15)
            timer.setEventHandler { [weak self, weak job] in
                guard let job = job, let self = self else { return }
                if let copy = job.copying, let bytes = try? copy.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > job.copySize {
                    job.copySize = bytes; job.lastActivity = ProcessInfo.processInfo.systemUptime
                } else if let export = job.export, export.progress > job.progress {
                    job.progress = export.progress; job.lastActivity = ProcessInfo.processInfo.systemUptime
                } else if ProcessInfo.processInfo.systemUptime - job.lastActivity >= 120 { self.finish(job) }
            }
            job.watchdog = timer; timer.resume()
            if asset.mediaType == .video { self.video(asset, job) }
            else if allowLivePhoto && (asset.mediaSubtypes.contains(.photoLive) || asset.playbackStyle == .livePhoto) { self.live(asset, job) }
            else { self.still(asset, job) }
        }
    }

    private func finish(_ job: Job, value: Resource? = nil) {
        guard jobs.removeValue(forKey: job.key) != nil else { return }
        job.watchdog?.cancel(); job.watchdog = nil
        if let request = job.photoRequest { PHImageManager.default().cancelImageRequest(request) }
        job.writer?.cancel(); job.writer = nil
        job.export?.cancelExport(); job.export = nil
        let result = value.flatMap { candidate -> Resource? in
            guard let latest = try? Self.asset(job.id), Self.version(latest) == job.version,
                  latest.pixelWidth == job.asset.pixelWidth, latest.pixelHeight == job.asset.pixelHeight,
                  latest.duration == job.asset.duration, latest.mediaSubtypes == job.asset.mediaSubtypes,
                  latest.playbackStyle == job.asset.playbackStyle else { return nil }
            return candidate
        }
        if result == nil { for file in job.files { try? FileManager.default.removeItem(at: file) } }
        DispatchQueue.main.async { job.completion(result) }
    }

    func dispose() {
        queue.async {
            self.disposed = true
            if self.observing { PHPhotoLibrary.shared().unregisterChangeObserver(self); self.observing = false }
            for job in Array(self.jobs.values) { self.finish(job) }
        }
    }

    private func advance(_ fraction: Double, _ job: Job) {
        queue.async {
            guard self.jobs[job.key] != nil, Float(fraction) > job.progress else { return }
            job.progress = Float(fraction); job.lastActivity = ProcessInfo.processInfo.systemUptime
        }
    }

    private func resource(_ url: URL, _ type: UTType, _ role: String, original: Bool = true) throws -> Resource {
        let size = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard size.isRegularFile == true, let bytes = size.fileSize, bytes > 0,
              let mime = type.preferredMIMEType else { throw Failure.unavailable }
        return ["path": url.path, "name": url.lastPathComponent, "role": role,
                "mimeType": mime, "bytes": Int64(bytes), "isOriginal": original]
    }

    private func deliver(_ job: Job, format: String, still: Resource, movie: Resource? = nil, metadata: Resource = [:]) {
        var info = metadata
        info["source"] = "currentAlbumMedia"; info["sourceVersion"] = job.version
        var result: Resource = ["assetId": job.id, "platform": "ios", "format": format,
                                "status": movie == nil ? "still" : "verified", "exportReady": true, "canPreview": true,
                                "stillPath": still["path"]!, "displayName": still["name"]!, "metadata": info, "warnings": [],
                                "resources": [still] + (movie.map { [$0] } ?? [])]
        if let movie = movie { result["videoPath"] = movie["path"] }
        finish(job, value: result)
    }

    private static func failed(_ info: [AnyHashable: Any]?) -> Bool {
        info?[PHImageCancelledKey] as? Bool == true || info?[PHImageErrorKey] != nil
    }

    private func still(_ asset: PHAsset, _ job: Job) {
        let options = CurrentAlbumImageExport.options()
        options.progressHandler = { fraction, _, _, _ in self.advance(fraction, job) }
        job.photoRequest = PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { source, identifier, orientation, info in
            self.queue.async {
                guard self.jobs[job.key] != nil else { return }
                if Self.failed(info) { self.finish(job); return }
                if info?[PHImageResultIsDegradedKey] as? Bool == true { return }
                job.photoRequest = nil
                do {
                    guard let source = source, let identifier = identifier, let type = UTType(identifier),
                          type.conforms(to: .image), let ext = type.preferredFilenameExtension,
                          let data = CurrentAlbumImageExport.orientedData(source, orientation: orientation) else { throw Failure.unavailable }
                    let url = try job.output(ext)
                    try data.write(to: url, options: .withoutOverwriting)
                    self.deliver(job, format: "still", still: try self.resource(url, type, "originalPhoto"))
                } catch { self.finish(job) }
            }
        }
    }

    static func liveOptions() -> PHLivePhotoRequestOptions {
        let options = PHLivePhotoRequestOptions()
        options.version = .current; options.deliveryMode = .highQualityFormat; options.isNetworkAccessAllowed = true
        return options
    }

    /// Input belongs to a single, fully delivered current PHLivePhoto, never the
    /// asset's historical resource list. Never combine two different representations.
    static func pairIndices(_ types: [PHAssetResourceType]) -> (Int, Int)? {
        let adjusted = types.contains(.fullSizePhoto) || types.contains(.fullSizePairedVideo)
        let image = types.indices.filter { types[$0] == (adjusted ? .fullSizePhoto : .photo) }
        let movie = types.indices.filter { types[$0] == (adjusted ? .fullSizePairedVideo : .pairedVideo) }
        guard image.count == 1, movie.count == 1 else { return nil }
        return (image[0], movie[0])
    }

    private func live(_ asset: PHAsset, _ job: Job) {
        let options = Self.liveOptions()
        options.progressHandler = { fraction, _, _, _ in self.advance(fraction, job) }
        job.photoRequest = PHImageManager.default().requestLivePhoto(for: asset, targetSize: PHImageManagerMaximumSize,
            contentMode: .aspectFit, options: options) { live, info in
            self.queue.async {
                guard self.jobs[job.key] != nil else { return }
                if Self.failed(info) { self.finish(job); return }
                if info?[PHImageResultIsDegradedKey] as? Bool == true { return }
                job.photoRequest = nil
                guard let live = live else { self.finish(job); return }
                let resources = PHAssetResource.assetResources(for: live)
                guard let (image, movie) = Self.pairIndices(resources.map(\.type)) else { self.finish(job); return }
                self.writeResource(resources[image], job, typeFamily: .image, role: "originalPhoto") { still in
                    self.writeResource(resources[movie], job, typeFamily: .movie, role: "pairedVideo") { video in
                        let url = URL(fileURLWithPath: video["path"] as! String)
                        let clip = AVURLAsset(url: url)
                        guard clip.isPlayable, !clip.tracks(withMediaType: .video).isEmpty else { self.finish(job); return }
                        self.deliver(job, format: "livePhoto", still: still, movie: video, metadata: StandaloneVideo.metadata(clip))
                    }
                }
            }
        }
    }

    private func writeResource(_ source: PHAssetResource, _ job: Job, typeFamily: UTType, role: String, completion: @escaping (Resource) -> Void) {
        do {
            guard let type = UTType(source.uniformTypeIdentifier), type.conforms(to: typeFamily),
                  let ext = type.preferredFilenameExtension else { throw Failure.unavailable }
            let url = try job.output(ext)
            let writer = try MediaResourceFileWrite(file: url)
            job.writer = writer
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            let manager = PHAssetResourceManager.default()
            let request = manager.requestData(for: source, options: options, dataReceivedHandler: { chunk in
                let write = {
                    guard job.writer === writer else { return }
                    writer.append(chunk); job.lastActivity = ProcessInfo.processInfo.systemUptime
                }
                if DispatchQueue.getSpecific(key: self.queueKey) == true { write() } else { self.queue.sync(execute: write) }
            }, completionHandler: { error in
                self.queue.async {
                    guard job.writer === writer else { return }
                    job.writer = nil
                    do {
                        if let failure = writer.finish(error: error) { throw failure }
                        if typeFamily == .image, CGImageSourceCreateWithURL(url as CFURL, nil) == nil { throw Failure.unavailable }
                        completion(try self.resource(url, type, role))
                    } catch { self.finish(job) }
                }
            })
            writer.setCancellation { manager.cancelDataRequest(request) }
        } catch { finish(job) }
    }

    static func videoOptions() -> PHVideoRequestOptions {
        let options = PHVideoRequestOptions()
        options.version = .current; options.deliveryMode = .highQualityFormat; options.isNetworkAccessAllowed = true
        return options
    }

    static func mayCopyCurrentVideo(_ resources: [PHAssetResourceType], subtypes: PHAssetMediaSubtype,
                                    playbackStyle: PHAsset.PlaybackStyle) -> Bool {
        resources == [.video] && subtypes.isEmpty && playbackStyle == .video
    }

    private func video(_ asset: PHAsset, _ job: Job) {
        let resources = PHAssetResource.assetResources(for: asset)
        guard Self.mayCopyCurrentVideo(resources.map(\.type), subtypes: asset.mediaSubtypes,
                                       playbackStyle: asset.playbackStyle) else { renderVideo(asset, job); return }
        let options = Self.videoOptions()
        options.progressHandler = { fraction, _, _, _ in self.advance(fraction, job) }
        job.photoRequest = PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { current, mix, info in
            self.queue.async {
                guard self.jobs[job.key] != nil else { return }
                job.photoRequest = nil
                guard !Self.failed(info), let current = current as? AVURLAsset, current.url.isFileURL, mix == nil,
                      let handle = try? FileHandle(forReadingFrom: current.url) else { self.renderVideo(asset, job); return }
                let kind = try? LocalImportVideoType(header: handle.readData(ofLength: 16))
                try? handle.close()
                guard let kind = kind, let path = try? job.output(kind.fileExtension) else { self.renderVideo(asset, job); return }
                // Photos supplied this local URL for .current. A composition, an audio
                // mix or any adjustment instead goes through Photos' render session.
                job.copying = path; job.copySize = 0
                self.copyQueue.async {
                    do {
                        try FileManager.default.copyItem(at: current.url, to: path)
                        self.queue.async {
                            guard self.jobs[job.key] != nil else { try? FileManager.default.removeItem(at: path); return }
                            job.copying = nil
                            do { try self.deliverVideo(job, url: path, type: kind.fileExtension == "mov" ? .quickTimeMovie : .mpeg4Movie) }
                            catch {
                                try? FileManager.default.removeItem(at: path)
                                self.renderVideo(asset, job)
                            }
                        }
                    } catch {
                        self.queue.async {
                            job.copying = nil
                            try? FileManager.default.removeItem(at: path)
                            if self.jobs[job.key] != nil { self.renderVideo(asset, job) }
                        }
                    }
                }
            }
        }
    }

    private func deliverVideo(_ job: Job, url: URL, type: UTType) throws {
        let video = AVURLAsset(url: url)
        let poster = try job.output("jpg")
        do {
            try StandaloneVideo.poster(for: video).write(to: poster, options: .withoutOverwriting)
            deliver(job, format: "video", still: try resource(poster, .jpeg, "poster", original: false),
                    movie: try resource(url, type, "originalVideo"), metadata: StandaloneVideo.metadata(video))
        } catch { try? FileManager.default.removeItem(at: poster); throw error }
    }

    private func renderVideo(_ asset: PHAsset, _ job: Job) {
        let options = Self.videoOptions()
        options.progressHandler = { fraction, _, _, _ in self.advance(fraction, job) }
        job.photoRequest = PHImageManager.default().requestExportSession(forVideo: asset, options: options,
            exportPreset: AVAssetExportPresetHighestQuality) { session, info in
            self.queue.async {
                guard self.jobs[job.key] != nil else { return }
                job.photoRequest = nil
                do {
                    guard !Self.failed(info), let session = session else { throw Failure.unavailable }
                    let movieType: AVFileType = session.supportedFileTypes.contains(.mp4) ? .mp4 : .mov
                    guard session.supportedFileTypes.contains(movieType) else { throw Failure.unavailable }
                    let type: UTType = movieType == .mp4 ? .mpeg4Movie : .quickTimeMovie
                    let url = try job.output(movieType == .mp4 ? "mp4" : "mov")
                    session.outputURL = url; session.outputFileType = movieType
                    job.export = session; job.progress = 0; job.lastActivity = ProcessInfo.processInfo.systemUptime
                    session.exportAsynchronously {
                        self.queue.async {
                            guard self.jobs[job.key] != nil else { try? FileManager.default.removeItem(at: url); return }
                            job.export = nil
                            do {
                                guard session.status == .completed else { throw Failure.unavailable }
                                try self.deliverVideo(job, url: url, type: type)
                            } catch { self.finish(job) }
                        }
                    }
                } catch { self.finish(job) }
            }
        }
    }
}
