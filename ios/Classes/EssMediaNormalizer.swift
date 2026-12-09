import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Produces web-displayable ESS delivery files without changing the album or its draft.
final class EssMediaNormalizer {
    enum Failure: Error { case invalidInput, conversionFailed, cancelled }

    private final class Job {
        private let lock = NSLock()
        private var cancelled = false
        private var export: AVAssetExportSession?

        func check() throws {
            lock.lock(); defer { lock.unlock() }
            if cancelled { throw Failure.cancelled }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let active = export
            lock.unlock()
            active?.cancelExport()
        }

        func run(_ session: AVAssetExportSession) throws {
            let finished = DispatchSemaphore(value: 0)
            lock.lock()
            if cancelled { lock.unlock(); throw Failure.cancelled }
            export = session
            session.exportAsynchronously { finished.signal() }
            lock.unlock()
            // The worker retains the input and staging file until AVFoundation stops writing.
            finished.wait()
            lock.lock()
            export = nil
            lock.unlock()
            try check()
            guard session.status == .completed else { throw Failure.conversionFailed }
        }
    }

    private let workers: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "live_photo_kit.ess_media"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    // Owned by the Flutter platform (main) thread.
    private var jobs: [String: Job] = [:]

    func normalize(id: String, source: URL, output: URL, role: String,
                   completion: @escaping (Result<String, Error>) -> Void) {
        guard !id.isEmpty, jobs[id] == nil, ["image", "video"].contains(role),
              output.pathExtension == (role == "image" ? "jpg" : "mp4"),
              Self.validOutput(output) else { completion(.failure(Failure.invalidInput)); return }
        let job = Job()
        jobs[id] = job
        workers.addOperation {
            let result = Result<String, Error> {
                try job.check()
                let staging = output.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension(output.pathExtension)
                defer { try? FileManager.default.removeItem(at: staging) }
                let original = try role == "image"
                    ? Self.image(source, staging: staging)
                    : Self.video(source, staging: staging, job: job)
                try job.check()
                if original { return "original" }
                try FileManager.default.moveItem(at: staging, to: output)
                return "converted"
            }
            DispatchQueue.main.async {
                self.jobs.removeValue(forKey: id)
                do { try job.check(); completion(result) } catch {
                    if case .success("converted") = result { try? FileManager.default.removeItem(at: output) }
                    completion(.failure(error))
                }
            }
        }
    }

    func cancel(_ id: String) { jobs[id]?.cancel() }
    func cancelAll() { jobs.values.forEach { $0.cancel() } }

    private static func validOutput(_ url: URL) -> Bool {
        let dir = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        return dir.deletingLastPathComponent().path == tmp.path && dir.lastPathComponent.hasPrefix("ess_media_")
            && !FileManager.default.fileExists(atPath: url.path)
    }

    private static func image(_ url: URL, staging: URL) throws -> Bool {
        let jpeg = UTType.jpeg.identifier as CFString
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int, min(width, height) > 0 else { throw Failure.invalidInput }
        if CGImageSourceGetType(source) == jpeg, CGImageSourceGetCount(source) == 1,
           let file = try? FileHandle(forReadingFrom: url) {
            defer { try? file.close() }
            let length = try file.seekToEnd()
            if length >= 2 {
                try file.seek(toOffset: length - 2)
                if try file.read(upToCount: 2) == Data([0xff, 0xd9]) { return true }
            }
        }

        // Apply EXIF orientation into pixels at source resolution. Encoded JPEG has orientation 1.
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(width, height)]
        guard let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let writer = CGImageDestinationCreateWithURL(staging as CFURL, jpeg, 1, nil) else {
            throw Failure.conversionFailed
        }
        let settings: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.90,
                                         kCGImageDestinationBackgroundColor: CGColor(gray: 1, alpha: 1)]
        CGImageDestinationAddImage(writer, pixels, settings as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw Failure.conversionFailed }
        return false
    }

    private static func standardTracks(_ asset: AVURLAsset) -> Bool {
        let videos = asset.tracks(withMediaType: .video)
        guard !videos.isEmpty else { return false }
        func matches(_ track: AVAssetTrack, _ allowed: [FourCharCode]) -> Bool {
            let formats = track.formatDescriptions as! [CMFormatDescription]
            return !formats.isEmpty && formats.allSatisfy { allowed.contains(CMFormatDescriptionGetMediaSubType($0)) }
        }
        return videos.allSatisfy { matches($0, [kCMVideoCodecType_H264]) }
            && asset.tracks(withMediaType: .audio).allSatisfy { matches($0, [kAudioFormatMPEG4AAC]) }
    }

    private static func isMP4(_ url: URL) throws -> Bool {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let header = file.readData(ofLength: 16)
        guard header.count == 16, String(data: header[4..<8], encoding: .ascii) == "ftyp",
              let brand = String(data: header[8..<12], encoding: .ascii) else { return false }
        return ["isom", "iso2", "mp41", "mp42", "avc1", "M4V "].contains(brand)
    }

    private static func video(_ url: URL, staging: URL, job: Job) throws -> Bool {
        let asset = AVURLAsset(url: url)
        guard asset.isPlayable else { throw Failure.invalidInput }
        let compatible = standardTracks(asset)
        if compatible, try isMP4(url) { return true }
        let presets = compatible
            ? [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
            : [AVAssetExportPresetHighestQuality]
        let hasAudio = !asset.tracks(withMediaType: .audio).isEmpty
        for preset in presets {
            try job.check()
            guard let export = AVAssetExportSession(asset: asset, presetName: preset),
                  export.supportedFileTypes.contains(.mp4) else { continue }
            export.outputFileType = .mp4
            export.outputURL = staging
            export.shouldOptimizeForNetworkUse = true
            do {
                try job.run(export)
                let output = AVURLAsset(url: staging)
                if try isMP4(staging), standardTracks(output),
                   !hasAudio || !output.tracks(withMediaType: .audio).isEmpty { return false }
            } catch Failure.cancelled { throw Failure.cancelled }
              catch { /* A passthrough-incompatible track can still be re-encoded. */ }
            try? FileManager.default.removeItem(at: staging)
        }
        throw Failure.conversionFailed
    }
}
