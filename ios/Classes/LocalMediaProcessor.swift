import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Local delivery is independent of ESS. Each output belongs to the calling draft.
struct LocalMediaProcessor {
    enum Failure: Error { case invalidArguments, invalidMedia, encodingFailed, cancelled }

    let source: URL
    let output: String
    let video: Bool
    let maxBytes: Int?
    let maxWidth: Int?
    let maxHeight: Int?
    let imageQuality: Int
    let videoQuality: String

    init(_ args: [String: Any]) throws {
        guard let path = args["sourcePath"] as? String, path.hasPrefix("/"),
              let destination = args["outputPath"] as? String,
              let video = args["isVideo"] as? Bool else { throw Failure.invalidArguments }
        func positive(_ name: String) throws -> Int? {
            guard let raw = args[name], !(raw is NSNull) else { return nil }
            guard let value = raw as? Int, value > 0 else { throw Failure.invalidArguments }
            return value
        }
        source = URL(fileURLWithPath: path)
        output = destination
        self.video = video
        maxBytes = try positive("maxBytes")
        maxWidth = try positive("maxWidth")
        maxHeight = try positive("maxHeight")
        imageQuality = try positive("imageQuality") ?? 90
        videoQuality = args["videoQuality"] as? String ?? "medium"
        guard imageQuality <= 100, ["low", "medium", "high"].contains(videoQuality)
        else { throw Failure.invalidArguments }
    }

    /// Run on a background queue. Validate both ends independently and publish
    /// only a new regular file, never an in-place replacement of the source.
    func prepare(home: URL = URL(fileURLWithPath: NSHomeDirectory()),
                 cancelled: @escaping () -> Bool = { false }) throws -> [String: Any] {
        let input = try LocalImportSource(path: source.path, home: home)
        let destination = try CapturePhotoFile(path: output, isMovie: video, appRoot: home)
        do {
            let info = try video ? movie(to: destination, cancelled: cancelled)
                                 : image(to: destination, cancelled: cancelled)
            try input.validate()
            guard !cancelled() else { throw Failure.cancelled }
            guard try destination.receipt().matches(output) else { throw Failure.encodingFailed }
            return info
        } catch {
            destination.discard()
            throw error
        }
    }

    private func encode(_ image: CGImage, quality: Int) throws -> Data {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw Failure.encodingFailed }
        let settings: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: Double(quality) / 100,
            kCGImageDestinationBackgroundColor: CGColor(gray: 1, alpha: 1)
        ]
        CGImageDestinationAddImage(writer, image, settings as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw Failure.encodingFailed }
        return data as Data
    }

    private func image(to output: CapturePhotoFile, cancelled: () -> Bool) throws -> [String: Any] {
        guard let input = CGImageSourceCreateWithURL(source as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              min(width, height) > 0 else { throw Failure.invalidMedia }
        let rotated = (5...8).contains(info[kCGImagePropertyOrientation] as? Int ?? 1)
        let (w, h) = rotated ? (height, width) : (width, height)
        let scale = min(1, Double(maxWidth ?? w) / Double(w), Double(maxHeight ?? h) / Double(h))
        var side = max(1, Int((Double(max(w, h)) * scale).rounded(.down)))
        let budget = maxBytes ?? Int.max
        // Re-read the original at each size to avoid cumulative JPEG artifacts.
        while true {
            guard !cancelled() else { throw Failure.cancelled }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side
            ]
            guard let pixels = CGImageSourceCreateThumbnailAtIndex(input, 0, options as CFDictionary)
            else { throw Failure.invalidMedia }
            if pixels.width > (maxWidth ?? w) || pixels.height > (maxHeight ?? h) {
                guard side > 1 else { throw Failure.encodingFailed }
                side -= 1
                continue
            }
            var quality = imageQuality
            let floorQuality = min(quality, 40)
            var bytes = try encode(pixels, quality: quality)
            while bytes.count > budget && quality > floorQuality {
                guard !cancelled() else { throw Failure.cancelled }
                quality = max(floorQuality, quality - 15)
                bytes = try encode(pixels, quality: quality)
            }
            if bytes.count <= budget || side == 1 {
                // Dart applies its final hard byte check, even for an impossible budget.
                try output.write(bytes)
                return ["width": pixels.width, "height": pixels.height]
            }
            let factor = min(0.8, sqrt(Double(budget) / Double(bytes.count)) * 0.9)
            side = max(1, Int(Double(side) * factor))
        }
    }

    private func movie(to output: CapturePhotoFile, cancelled: () -> Bool) throws -> [String: Any] {
        let input = AVURLAsset(url: source)
        guard let track = input.tracks(withMediaType: .video).first, input.duration.isNumeric,
              input.duration.seconds > 0, input.duration.seconds.isFinite,
              track.naturalSize.width > 0, track.naturalSize.height > 0 else { throw Failure.invalidMedia }
        let audio = input.tracks(withMediaType: .audio).first
        let profile: (edge: Double, videoRate: Double, audioRate: Int)
        switch videoQuality {
        case "low": profile = (640, 800_000, 64_000)
        case "high": profile = (1920, 5_000_000, 128_000)
        default: profile = (1280, 2_500_000, 96_000)
        }
        let budgetRate = Double(maxBytes ?? Int.max) * 8 / input.duration.seconds * 0.90
        // Keep a hardware-encodable baseline even when the requested cap is
        // smaller than the container overhead. Dart rejects oversize output.
        let audioRate = audio == nil ? 0 : (budgetRate < 500_000 ? 64_000 : profile.audioRate)
        let minimumRate = 128_000.0
        var rate = min(profile.videoRate, max(minimumRate, budgetRate - Double(audioRate)))
        for attempt in 0...2 {
            guard !cancelled() else { throw Failure.cancelled }
            let edge = max(320, profile.edge * sqrt(rate / profile.videoRate))
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("camera-encode-" + UUID().uuidString + ".mp4")
            defer { try? FileManager.default.removeItem(at: file) }
            try Self.encodeVideo(input, video: track, audio: audio, output: file,
                                 videoRate: Int(rate), audioRate: audioRate, edge: edge, cancelled: cancelled)
            let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            if let budget = maxBytes, bytes > budget, attempt < 2, rate > minimumRate {
                rate = max(minimumRate, rate * (Double(budget) / Double(bytes)) * 0.82)
                continue
            }
            let asset = AVURLAsset(url: file)
            let info = StandaloneVideo.metadata(asset)
            guard bytes > 0, asset.isPlayable, let duration = info["durationMs"] as? Int, duration > 0,
                  abs(input.duration.seconds - asset.duration.seconds) < 0.15,
                  info["hasAudio"] as? Bool == (audio != nil) else { throw Failure.encodingFailed }
            _ = try output.copyMovie(from: file)
            return info
        }
        throw Failure.encodingFailed
    }

    private static func encodeVideo(_ source: AVAsset, video: AVAssetTrack, audio: AVAssetTrack?,
                                    output: URL, videoRate: Int, audioRate: Int, edge: Double,
                                    cancelled: () -> Bool) throws {
        let reader = try AVAssetReader(asset: source)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        let size = video.naturalSize
        let scale = min(1, edge / max(size.width, size.height))
        let width = max(2, Int(size.width * scale / 2) * 2)
        let height = max(2, Int(size.height * scale / 2) * 2)
        let picture = AVAssetReaderTrackOutput(track: video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        let compression = [AVVideoAverageBitRateKey: videoRate]
        let encoder = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression, AVVideoScalingModeKey: AVVideoScalingModeResizeAspect
        ])
        // Keep rotation and mirroring in the track transform. Scale translations
        // as well, so rotated output stays inside its new presentation bounds.
        var transform = video.preferredTransform
        transform.tx *= scale
        transform.ty *= scale
        encoder.transform = transform
        var streams = [(picture, encoder)]
        if let audio {
            let samples = AVAssetReaderTrackOutput(track: audio, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            let aac = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: audioRate
            ])
            streams.append((samples, aac))
        }
        for (input, output) in streams {
            guard reader.canAdd(input), writer.canAdd(output) else { throw Failure.encodingFailed }
            input.alwaysCopiesSampleData = false
            reader.add(input)
            writer.add(output)
        }
        guard reader.startReading(), writer.startWriting() else { throw Failure.encodingFailed }
        var completed = false
        defer {
            if !completed {
                reader.cancelReading()
                if writer.status == .writing { writer.cancelWriting() }
            }
        }
        writer.startSession(atSourceTime: .zero)
        // Feed both tracks as they become ready. Never wait for one track while
        // the muxer needs data from the other, including a shorter audio track.
        let group = DispatchGroup()
        for (input, output) in streams {
            group.enter()
            let queue = DispatchQueue(label: "live_photo_kit.media." + input.mediaType.rawValue, qos: .userInitiated)
            output.requestMediaDataWhenReady(on: queue) {
                while output.isReadyForMoreMediaData {
                    guard let sample = input.copyNextSampleBuffer() else {
                        output.markAsFinished()
                        group.leave()
                        return
                    }
                    guard output.append(sample) else {
                        reader.cancelReading()
                        output.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }
        }
        let deadline = DispatchTime.now() + max(60, source.duration.seconds * 5)
        while group.wait(timeout: .now() + 0.25) == .timedOut {
            guard !cancelled() else { throw Failure.cancelled }
            guard writer.status == .writing, reader.status != .failed, reader.status != .cancelled,
                  DispatchTime.now() < deadline else { throw Failure.encodingFailed }
        }
        guard reader.status == .completed, writer.status == .writing else { throw Failure.encodingFailed }
        writer.endSession(atSourceTime: source.duration)
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw Failure.encodingFailed }
        completed = true
    }
}
