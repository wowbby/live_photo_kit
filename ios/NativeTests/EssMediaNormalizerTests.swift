import AVFoundation
import ImageIO
import UniformTypeIdentifiers

@main struct EssMediaNormalizerTests {
    @MainActor static func main() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ess_media_" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let codec = EssMediaNormalizer()
        func normalize(_ source: URL, _ output: URL, _ role: String) async throws -> String {
            try await withCheckedThrowingContinuation { continuation in
                codec.normalize(id: UUID().uuidString, source: source, output: output, role: role) {
                    continuation.resume(with: $0)
                }
            }
        }
        let heic = folder.appendingPathComponent("portrait.heic")
        let pixels = CGContext(data: nil, width: 80, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let writer = CGImageDestinationCreateWithURL(heic as CFURL, UTType.heic.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(writer, pixels.makeImage()!, [kCGImagePropertyOrientation: 6] as CFDictionary)
        precondition(CGImageDestinationFinalize(writer))
        let jpeg = folder.appendingPathComponent("portrait.jpg")
        let imageStatus = try await normalize(heic, jpeg, "image")
        let source = CGImageSourceCreateWithURL(jpeg as CFURL, nil)!
        let size = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
        precondition(imageStatus == "converted" && CGImageSourceGetType(source) == UTType.jpeg.identifier as CFString)
        precondition(size[kCGImagePropertyPixelWidth] as? Int == 64 && size[kCGImagePropertyPixelHeight] as? Int == 80)
        let unused = folder.appendingPathComponent("unused.jpg")
        let unchanged = try await normalize(jpeg, unused, "image")
        precondition(unchanged == "original" && !FileManager.default.fileExists(atPath: unused.path))
        for sourceCodec in [AVVideoCodecType.h264, .hevc] {
            let input = folder.appendingPathComponent(sourceCodec.rawValue + ".mov")
            try await createMovie(input, codec: sourceCodec)
            let mp4 = folder.appendingPathComponent(sourceCodec.rawValue + ".mp4")
            let status = try await normalize(input, mp4, "video")
            let track = AVURLAsset(url: mp4).tracks(withMediaType: .video)[0]
            let description = (track.formatDescriptions as! [CMFormatDescription])[0]
            let size = track.naturalSize.applying(track.preferredTransform)
            precondition(status == "converted" && CMFormatDescriptionGetMediaSubType(description) == kCMVideoCodecType_H264)
            precondition(abs(size.height) > abs(size.width))
            let reuse = try await normalize(mp4, folder.appendingPathComponent("unused.mp4"), "video")
            precondition(reuse == "original")
        }
        // A playable H.264 track with PCM audio still needs transcoding for WebView.
        let audioURL = folder.appendingPathComponent("audio.caf")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        do {
            let file = try AVAudioFile(forWriting: audioURL, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4410)!
            buffer.frameLength = buffer.frameCapacity
            try file.write(from: buffer)
        }
        let mixed = AVMutableComposition()
        for (url, type) in [(folder.appendingPathComponent("avc1.mov"), AVMediaType.video), (audioURL, .audio)] {
            let source = AVURLAsset(url: url)
            let track = source.tracks(withMediaType: type)[0]
            let dest = mixed.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)!
            try dest.insertTimeRange(track.timeRange, of: track, at: .zero)
        }
        let pcmMovie = folder.appendingPathComponent("pcm.mov")
        let mux = AVAssetExportSession(asset: mixed, presetName: AVAssetExportPresetPassthrough)!
        mux.outputFileType = .mov; mux.outputURL = pcmMovie
        await mux.export()
        precondition(mux.status == .completed)
        let webMovie = folder.appendingPathComponent("web-audio.mp4")
        let mixedStatus = try await normalize(pcmMovie, webMovie, "video")
        let sound = AVURLAsset(url: webMovie).tracks(withMediaType: .audio)[0]
        let audioFormat = (sound.formatDescriptions as! [CMFormatDescription])[0]
        precondition(mixedStatus == "converted" && CMFormatDescriptionGetMediaSubType(audioFormat) == kAudioFormatMPEG4AAC)
        let cancelled = folder.appendingPathComponent("cancelled.jpg")
        let id = UUID().uuidString
        let result: Result<String, Error> = await withCheckedContinuation { continuation in
            codec.normalize(id: id, source: heic, output: cancelled, role: "image") { continuation.resume(returning: $0) }
            codec.cancel(id)
        }
        guard case .failure(EssMediaNormalizer.Failure.cancelled) = result else { fatalError("cancel response") }
        precondition(!FileManager.default.fileExists(atPath: cancelled.path))
        print("ESS native normalization: EXIF-rotated HEIC to JPEG, JPEG reuse, rotated AVC/HEVC MOV to AVC MP4, MP4 reuse, PCM to AAC, cancellation passed")
    }

    private static func createMovie(_ url: URL, codec: AVVideoCodecType) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: 96, AVVideoHeightKey: 64])
        input.transform = CGAffineTransform(rotationAngle: .pi / 2)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        precondition(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var generated: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, 96, 64, kCVPixelFormatType_32BGRA, nil, &generated) == kCVReturnSuccess)
        for index in 0..<4 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            precondition(adaptor.append(generated!, withPresentationTime: CMTime(value: Int64(index), timescale: 10)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        precondition(writer.status == .completed)
    }
}
