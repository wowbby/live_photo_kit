import AVFoundation
import ImageIO
import UniformTypeIdentifiers

@main struct LocalMediaTests {
    static func main() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = home.appendingPathComponent("Documents/.photo_kit_drafts/session")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }

        let original = dir.appendingPathComponent("test.png")
        let compressed = dir.appendingPathComponent("test.jpg")
        let pixels = CGContext(data: nil, width: 1280, height: 960, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        arc4random_buf(pixels.data, pixels.bytesPerRow * pixels.height)
        let writer = CGImageDestinationCreateWithURL(original as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(writer, pixels.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(writer))
        let options: [String: Any] = ["sourcePath": original.path, "outputPath": compressed.path, "isVideo": false,
            "imageQuality": 92, "maxWidth": 900, "maxHeight": 450, "maxBytes": 20_000]
        let photo = try LocalMediaProcessor(options).prepare(home: home)
        let jpeg = CGImageSourceCreateWithURL(compressed as CFURL, nil)!
        let encoded = CGImageSourceCreateImageAtIndex(jpeg, 0, nil)!
        precondition(CGImageSourceGetType(jpeg) == UTType.jpeg.identifier as CFString)
        precondition(encoded.width == photo["width"] as? Int && encoded.height == photo["height"] as? Int)
        precondition(encoded.width <= 900 && encoded.height <= 450 && abs(encoded.width * 3 - encoded.height * 4) <= 4)
        let size = try Data(contentsOf: compressed).count
        precondition(size <= 20_000)
        let rotated = dir.appendingPathComponent("rotated.jpg")
        let orientation = CGImageDestinationCreateWithURL(rotated as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(orientation, encoded, [kCGImagePropertyOrientation: 6] as CFDictionary)
        precondition(CGImageDestinationFinalize(orientation))
        let upright = try LocalMediaProcessor(["sourcePath": rotated.path, "outputPath": dir.appendingPathComponent("upright.jpg").path,
                                               "isVideo": false, "maxWidth": 96]).prepare(home: home)
        precondition((upright["width"] as! Int) <= 96 && upright["height"] as! Int > upright["width"] as! Int)

        func reject(_ overrides: [String: Any], cancelled: Bool = false) {
            do {
                let processor = try LocalMediaProcessor(options.merging(overrides) { _, value in value })
                _ = try processor.prepare(home: home, cancelled: { cancelled })
                fatalError("Unexpected success")
            } catch {}
        }
        reject([:]) // Never overwrite the first conversion.
        reject(["outputPath": home.appendingPathComponent("unsafe.jpg").path])
        let link = dir.appendingPathComponent("symlink.png")
        try fm.createSymbolicLink(at: link, withDestinationURL: original)
        let target = dir.appendingPathComponent("cancelled.jpg")
        reject(["sourcePath": link.path, "outputPath": target.path])
        reject(["outputPath": target.path], cancelled: true)
        precondition(!fm.fileExists(atPath: target.path))

        let movie = dir.appendingPathComponent("movie.mov")
        try await makeMovie(movie)
        let low = dir.appendingPathComponent("low.mp4")
        let metadata = try LocalMediaProcessor(["sourcePath": movie.path, "outputPath": low.path,
                                                "isVideo": true, "videoQuality": "low", "maxBytes": 90_000]).prepare(home: home)
        let produced = AVURLAsset(url: low)
        let length = try Data(contentsOf: low).count
        print("Compressed JPEG: \(encoded.width)x\(encoded.height), \(size) B. Movie: \(length) B, \(metadata)")
        precondition(metadata["hasAudio"] as? Bool == true && metadata["rotationDegrees"] as? Int == 90)
        precondition(metadata["videoCodec"] as? String == "avc1" && (metadata["width"] as! Int) <= 640)
        precondition(length <= 90_000 && produced.isPlayable)
        precondition(abs(produced.duration.seconds - AVURLAsset(url: movie).duration.seconds) < 0.05)
        let oversized = dir.appendingPathComponent("video-cap.mp4")
        _ = try LocalMediaProcessor(["sourcePath": movie.path, "outputPath": oversized.path,
                                     "isVideo": true, "videoQuality": "medium", "maxBytes": 1024]).prepare(home: home)
        let remaining = try oversized.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        precondition(remaining > 1024 && AVURLAsset(url: oversized).isPlayable)
        print("Local delivery: rotated photo, target size, cancellation, no overwrite, symlink rejection, rotated video + audio passed.")
    }

    static func makeMovie(_ url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 960, AVVideoHeightKey: 540])
        video.transform = CGAffineTransform(rotationAngle: .pi / 2)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000])
        writer.add(video)
        writer.add(audio)
        precondition(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let soundURL = url.deletingLastPathComponent().appendingPathComponent("audio.caf")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        do {
            let file = try AVAudioFile(forWriting: soundURL, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100)!
            buffer.frameLength = buffer.frameCapacity
            try file.write(from: buffer)
        }
        let soundAsset = AVURLAsset(url: soundURL)
        let reader = try AVAssetReader(asset: soundAsset)
        let samples = AVAssetReaderTrackOutput(track: soundAsset.tracks(withMediaType: .audio)[0], outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        reader.add(samples)
        precondition(reader.startReading())
        while let sample = samples.copyNextSampleBuffer() {
            while !audio.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            precondition(audio.append(sample))
        }
        audio.markAsFinished()
        for frame in 0..<30 {
            while !video.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var image: CVPixelBuffer?
            precondition(CVPixelBufferCreate(nil, 960, 540, kCVPixelFormatType_32BGRA, nil, &image) == kCVReturnSuccess)
            CVPixelBufferLockBaseAddress(image!, [])
            arc4random_buf(CVPixelBufferGetBaseAddress(image!), CVPixelBufferGetDataSize(image!))
            CVPixelBufferUnlockBaseAddress(image!, [])
            precondition(adaptor.append(image!, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)))
        }
        video.markAsFinished()
        await writer.finishWriting()
        precondition(writer.status == .completed)
    }
}
