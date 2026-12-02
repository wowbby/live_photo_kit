import Foundation
import AVFoundation
import CoreVideo

/// Generated local fixtures exercise AVFoundation's extension-sensitive loader.
/// These tests verify parsing only, not visible playback or Live Photo pairing.
@main struct LocalPairContainerTests {
    static func main() async throws {
        precondition(!StandaloneVideo.meetsMinimum(.invalid, minimumMs: 1000))
        precondition(!StandaloneVideo.meetsMinimum(CMTime(value: 999, timescale: 1000), minimumMs: 1000))
        precondition(StandaloneVideo.meetsMinimum(CMTime(value: 1, timescale: 1), minimumMs: 1000))
        precondition(StandaloneVideo.meetsMinimum(CMTime(value: 1001, timescale: 1000), minimumMs: 1000))
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let documents = home.appendingPathComponent("Documents")
        let cache = home.appendingPathComponent("tmp")
        try fm.createDirectory(at: documents, withIntermediateDirectories: true)
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        for (fileType, ext) in [(AVFileType.mp4, "mp4"), (.mov, "mov")] {
            let fixture = documents.appendingPathComponent("fixture." + ext)
            let writer = try AVAssetWriter(outputURL: fixture, fileType: fileType)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: 32, AVVideoHeightKey: 32])
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
                sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                    kCVPixelBufferWidthKey as String: 32, kCVPixelBufferHeightKey as String: 32])
            writer.add(input)
            precondition(writer.startWriting())
            writer.startSession(atSourceTime: .zero)
            var pixelBuffer: CVPixelBuffer?
            precondition(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32ARGB, nil, &pixelBuffer) == kCVReturnSuccess)
            let buffer = pixelBuffer!
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), 0, CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            for index in 0..<3 {
                while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
                precondition(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: 10)))
            }
            input.markAsFinished()
            await writer.finishWriting()
            precondition(writer.status == .completed)
            let recorded = cache.appendingPathComponent("remuxed-\(ext).mp4")
            let export = try StandaloneVideo.mp4Export(source: fixture, target: recorded, limitMs: 175)
            await export.export()
            precondition(export.status == .completed)
            let finalized = AVURLAsset(url: recorded)
            let duration = try await finalized.load(.duration)
            precondition(duration.seconds > 0 && duration.seconds <= 0.175)
            let info = StandaloneVideo.metadata(finalized)
            precondition(info["width"] as? Int == 32 && info["height"] as? Int == 32)
            precondition(info["hasAudio"] as? Bool == false && info["rotationDegrees"] as? Int == 0)
            precondition(info["videoCodec"] as? String == "avc1")
            let poster = try StandaloneVideo.poster(for: finalized)
            precondition(poster.prefix(3) == Data([0xff, 0xd8, 0xff]))
            for (index, name) in ["video.bin", "video", "video.wrong"].enumerated() {
                let sourceURL = documents.appendingPathComponent(name)
                try fm.copyItem(at: fixture, to: sourceURL)
                let source = try LocalImportSource(path: sourceURL.path, home: home)
                let pending = cache.appendingPathComponent("pending")
                let copied = try source.copy(to: pending, expected: .none, maxBytes: 256 * 1024 * 1024)
                let type = try LocalImportVideoType(header: copied.header)
                precondition(type.fileExtension == ext)
                let movie = cache.appendingPathComponent("video-\(index)." + type.fileExtension)
                try fm.moveItem(at: pending, to: movie)
                let asset = AVURLAsset(url: movie)
                let playable = try await asset.load(.isPlayable)
                let tracks = try await asset.loadTracks(withMediaType: .video)
                precondition(playable && !tracks.isEmpty)
                try fm.removeItem(at: sourceURL)
            }
        }
        print("PASS: MP4/MOV clips remux to MP4 within the caller limit and produce real JPEG posters")
        print("PASS: six generated MP4/MOV imports with bin/missing/wrong source extensions parse in AVFoundation")
    }
}
