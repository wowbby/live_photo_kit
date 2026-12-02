import AVFoundation
import ImageIO
import UniformTypeIdentifiers
#if canImport(UIKit)
import AVKit
import UIKit
#endif

enum StandaloneVideo {
    static func metadata(_ asset: AVAsset) -> [String: Any] {
        guard let track = asset.tracks(withMediaType: .video).first else { return [:] }
        let angle = Int((atan2(track.preferredTransform.b, track.preferredTransform.a) * 180 / .pi).rounded())
        var info: [String: Any] = ["width": Int(abs(track.naturalSize.width)), "height": Int(abs(track.naturalSize.height)),
            "rotationDegrees": (angle + 360) % 360, "hasAudio": !asset.tracks(withMediaType: .audio).isEmpty,
            "frameRate": Double(track.nominalFrameRate)]
        if asset.duration.isNumeric, asset.duration > .zero {
            info["durationMs"] = Int(CMTimeConvertScale(asset.duration, timescale: 1000, method: .roundTowardPositiveInfinity).value)
        }
        if let rawDescription = track.formatDescriptions.first {
            let format = rawDescription as! CMFormatDescription
            let dimensions = CMVideoFormatDescriptionGetDimensions(format)
            if dimensions.width > 0 && dimensions.height > 0 {
                info["width"] = Int(dimensions.width)
                info["height"] = Int(dimensions.height)
            }
            let code = CMFormatDescriptionGetMediaSubType(format)
            let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 255) }
            info["videoCodec"] = String(bytes: bytes, encoding: .ascii)
        }
        return info
    }

    static func poster(for asset: AVAsset) throws -> Data {
        guard asset.isPlayable, !asset.tracks(withMediaType: .video).isEmpty,
              asset.duration.seconds.isFinite, asset.duration.seconds > 0 else {
            throw failure("视频中缺少可播放的画面。")
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        let frame = try generator.copyCGImage(at: .zero, actualTime: nil)
        let data = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw failure("无法创建视频封面。")
        }
        CGImageDestinationAddImage(encoder, frame, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(encoder) else {
            throw failure("无法生成视频封面。")
        }
        return data as Data
    }

    static func meetsMinimum(_ duration: CMTime, minimumMs: Int64) -> Bool {
        duration.isNumeric && duration > .zero && duration >= CMTime(value: minimumMs, timescale: 1000)
    }

    static func mp4Export(source: URL, target: URL, limitMs: Int64) throws -> AVAssetExportSession {
        let asset = AVURLAsset(url: source)
        guard limitMs > 0, asset.duration.isNumeric, asset.duration > .zero,
              let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough),
              exporter.supportedFileTypes.contains(.mp4) else { throw failure("无法封装所录视频。") }
        exporter.outputURL = target
        exporter.outputFileType = .mp4
        exporter.timeRange = CMTimeRange(start: .zero, duration: CMTimeMinimum(asset.duration, CMTime(value: limitMs, timescale: 1000)))
        return exporter
    }

    static func failure(_ message: String) -> NSError {
        NSError(domain: "live_photo_kit.video", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

#if canImport(UIKit)
final class StandaloneVideoPlayer: UIViewController {
    private let playback = AVPlayerViewController()
    var player: AVPlayer? {
        get { playback.player }
        set { playback.player = newValue }
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        playback.allowsPictureInPicturePlayback = false
        let close = UIButton(type: .system)
        close.setImage(UIImage(systemName: "xmark"), for: .normal)
        close.tintColor = .white
        close.accessibilityLabel = "关闭视频"
        close.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchUpInside)
        close.translatesAutoresizingMaskIntoConstraints = false
        addChild(playback)
        playback.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(playback.view)
        playback.didMove(toParent: self)
        view.addSubview(close)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            close.topAnchor.constraint(equalTo: safe.topAnchor),
            close.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            close.widthAnchor.constraint(equalToConstant: 48),
            close.heightAnchor.constraint(equalToConstant: 48),
            playback.view.topAnchor.constraint(equalTo: close.bottomAnchor),
            playback.view.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            playback.view.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            playback.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor)
        ])
    }

    var completion: ((Bool) -> Void)?
    private var observation: NSKeyValueObservation?
    private var failed = false

    func startPlayback() {
        guard let player = player, let item = player.currentItem else { return }
        observation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            if item.status == .failed {
                DispatchQueue.main.async {
                    self?.failed = true
                    self?.dismiss(animated: true)
                }
            }
        }
        player.play()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil {
            player?.pause()
            observation = nil
            completion?(failed)
            completion = nil
        }
    }
}
#endif
