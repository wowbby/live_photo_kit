import AVFoundation
import Flutter
import Photos
import PhotosUI
import UIKit

final class InlineMotionViewFactory: NSObject, FlutterPlatformViewFactory {
    private let messenger: FlutterBinaryMessenger
    private weak var adapter: LivePhotoMediaAdapter?
    private let views = NSHashTable<InlineMotionPlatformView>.weakObjects()
    private var disposed = false

    init(messenger: FlutterBinaryMessenger, adapter: LivePhotoMediaAdapter) {
        self.messenger = messenger
        self.adapter = adapter
    }

    func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
        FlutterStandardMessageCodec.sharedInstance()
    }

    func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
        let view = InlineMotionPlatformView(frame: frame, viewId: viewId,
            arguments: args as? [String: Any] ?? [:], messenger: messenger,
            adapter: disposed ? nil : adapter)
        views.add(view)
        return view
    }

    func dispose() {
        disposed = true
        views.allObjects.forEach { $0.dispose() }
        adapter = nil
    }
}

private final class InlineMotionContainer: UIView {
    var windowChanged: ((Bool) -> Void)?
    override func didMoveToWindow() {
        super.didMoveToWindow()
        windowChanged?(window != nil)
    }
}

private final class PortableVideoSurface: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

/// An inert platform view until Dart explicitly calls play. Flutter owns all
/// gestures; this view only renders validated cached Photos resources.
final class InlineMotionPlatformView: NSObject, FlutterPlatformView, PHLivePhotoViewDelegate {
    private let container: InlineMotionContainer
    private let channel: FlutterMethodChannel
    private weak var adapter: LivePhotoMediaAdapter?
    private let arguments: [String: Any]
    private let session = InlineMotionPlaybackSession()
    private var nativeView: PHLivePhotoView?
    private var portablePlayer: AVPlayer?
    private var portableSurface: PortableVideoSurface?
    private var portableStatus: NSKeyValueObservation?
    private var portableFrame: NSKeyValueObservation?
    private var portableTime: Any?
    private var portableEnd: NSObjectProtocol?
    private var portableFailure: NSObjectProtocol?
    private var snapshot: MediaPreviewSnapshot?
    private var recording: RecordedPlaybackFile?
    private var albumVideo: AlbumVideoPreviewSource?
    private var token: UUID?
    private var requestID = PHLivePhotoRequestIDInvalid
    private var timeout: DispatchWorkItem?
    private var pendingError: FlutterError?
    private var started = false
    private var disposed = false
    private var attached = false

    init(frame: CGRect, viewId: Int64, arguments: [String: Any],
         messenger: FlutterBinaryMessenger, adapter: LivePhotoMediaAdapter?) {
        container = InlineMotionContainer(frame: frame)
        channel = FlutterMethodChannel(name: "live_photo_kit/inline_motion/\(viewId)", binaryMessenger: messenger)
        self.arguments = arguments
        self.adapter = adapter
        super.init()
        container.backgroundColor = .clear
        container.isUserInteractionEnabled = false
        container.windowChanged = { [weak self] visible in
            guard let self = self else { return }
            if visible {
                self.attached = true
                self.startIfReady()
            } else if self.attached { self.stop() }
        }
        channel.setMethodCallHandler { [weak self] call, result in
            guard let self = self, !self.disposed else {
                result(FlutterError(code: "unavailable", message: "实况预览已释放。", details: nil)); return
            }
            switch call.method {
            case "play": self.play(result: result)
            case "setPaused":
                if self.albumVideo != nil, let paused = call.arguments as? Bool {
                    if paused { self.portablePlayer?.pause() } else { self.portablePlayer?.play() }
                }
                result(nil)
            case "stop": self.stop(); result(nil)
            case "dispose": self.dispose(); result(nil)
            default: result(FlutterMethodNotImplemented)
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(suspend), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(suspend), name: UIScene.willDeactivateNotification, object: nil)
    }

    func view() -> UIView { container }

    private func play(result: @escaping FlutterResult) {
        stop()
        guard let adapter = adapter, UIApplication.shared.applicationState == .active else {
            result(FlutterError(code: "unavailable", message: "实况预览当前不可用。", details: nil)); return
        }
        let id = session.begin { [weak self] played in
            if let failure = self?.pendingError { result(failure) }
            else { result(["played": played]) }
        }
        token = id
        scheduleTimeout(seconds: 120, id: id, message: "实况资源加载超时。")
        if let identifier = arguments["albumVideoId"] as? String {
            guard let source = AlbumVideoPreviewSource(identifier: identifier) else {
                fail(FlutterError(code: "resource_unavailable", message: "视频已移除或无法访问。", details: nil))
                return
            }
            albumVideo = source
            source.read { [weak self] url in
                guard let self = self, self.session.isCurrent(id) else { return }
                guard let url = url else {
                    self.fail(FlutterError(code: "resource_unavailable", message: "无法读取视频，请重试或返回相册。", details: nil))
                    return
                }
                self.loadVideo(url: url, id: id)
            }
            return
        }
        if arguments["recordedReview"] as? Bool == true {
            adapter.recordedPlaybackFile(arguments: arguments) { [weak self] file, failure in
                guard let self = self, self.session.isCurrent(id) else { return }
                guard let file = file else {
                    self.fail(failure ?? FlutterError(code: "resource_unavailable", message: "录像草稿已失效。", details: nil))
                    return
                }
                self.recording = file
                self.loadVideo(url: file.url, id: id)
            }
            return
        }
        adapter.inlinePreviewSnapshot(arguments: arguments) { [weak self] snapshot, failure in
            guard let self = self, self.session.isCurrent(id), !self.disposed else { return }
            if let failure = failure { self.fail(failure); return }
            guard let snapshot = snapshot else {
                self.fail(FlutterError(code: "resource_unavailable", message: "实况缓存不可用。", details: nil)); return
            }
            self.load(snapshot: snapshot, id: id)
        }
    }

    private func load(snapshot: MediaPreviewSnapshot, id: UUID) {
        self.snapshot = snapshot
        if arguments["format"] as? String == "portableMotion" { loadVideo(url: snapshot.resourceURLs[1], id: id); return }
        let liveView = PHLivePhotoView(frame: container.bounds)
        liveView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        liveView.contentMode = .scaleAspectFit
        liveView.isMuted = true
        liveView.isUserInteractionEnabled = false
        liveView.delegate = self
        nativeView = liveView
        container.addSubview(liveView)
        let scale = container.window?.screen.scale ?? UIScreen.main.scale
        let size = CGSize(width: max(1, container.bounds.width * scale), height: max(1, container.bounds.height * scale))
        requestID = PHLivePhoto.request(withResourceFileURLs: snapshot.resourceURLs,
            placeholderImage: nil, targetSize: size, contentMode: .aspectFit) { [weak self, snapshot] photo, info in
                DispatchQueue.main.async {
                    // Cancellation can still deliver a late callback. Its Photos
                    // request owns these bytes until this block is finished.
                    withExtendedLifetime(snapshot) {
                        guard let self = self, self.session.isCurrent(id), !self.disposed,
                              self.nativeView?.livePhoto == nil else { return }
                        if (info[PHLivePhotoInfoCancelledKey] as? Bool) == true {
                            self.fail(FlutterError(code: "playback_failed", message: "实况加载已取消。", details: nil)); return
                        }
                        if let error = info[PHLivePhotoInfoErrorKey] as? Error {
                            self.fail(FlutterError(code: "playback_failed", message: error.localizedDescription, details: nil)); return
                        }
                        if (info[PHLivePhotoInfoIsDegradedKey] as? Bool) == true { return }
                        guard let photo = photo else {
                            self.fail(FlutterError(code: "playback_failed", message: "系统无法从原始资源构建完整实况。", details: nil)); return
                        }
                        self.nativeView?.livePhoto = photo
                        self.startIfReady()
                    }
                }
            }
    }

    private func loadVideo(url: URL, id: UUID) {
        let surface = PortableVideoSurface(frame: container.bounds)
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        surface.playerLayer.videoGravity = .resizeAspect
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = recording == nil && albumVideo == nil
        portablePlayer = player; portableSurface = surface
        surface.playerLayer.player = player
        container.addSubview(surface)
        portableStatus = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self = self, self.session.isCurrent(id) else { return }
                if item.status == .failed { self.fail(FlutterError(code: "playback_failed", message: item.error?.localizedDescription ?? "视频无法解码。", details: nil)) }
                else { self.startIfReady() }
            }
        }
        portableFrame = surface.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            DispatchQueue.main.async {
                guard let self = self, self.session.isCurrent(id), layer.isReadyForDisplay else { return }
                if self.session.didBecomeReady(id) {
                    if self.recording != nil || self.albumVideo != nil { self.timeout?.cancel(); self.timeout = nil }
                    self.channel.invokeMethod("ready", arguments: nil)
                }
            }
        }
        portableTime = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            guard let self = self, self.started, self.session.isCurrent(id) else { return }
            self.session.didAdvance(id, seconds: CMTimeGetSeconds(time))
        }
        portableEnd = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            guard let self = self, self.session.isCurrent(id) else { return }
            if self.recording != nil {
                self.portablePlayer?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                    DispatchQueue.main.async {
                        guard let self = self, self.session.isCurrent(id) else { return }
                        guard finished else {
                            self.fail(FlutterError(code: "playback_failed", message: "无法重新播放录像。", details: nil)); return
                        }
                        self.portablePlayer?.play()
                    }
                }
                return
            }
            self.timeout?.cancel(); self.timeout = nil
            if self.started { self.session.didAdvance(id, seconds: CMTimeGetSeconds(item.currentTime())) }
            self.session.finish(id) // Keep final frame and snapshot until Flutter restores the cover.
        }
        portableFailure = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            guard let self = self, self.session.isCurrent(id) else { return }
            self.fail(FlutterError(code: "playback_failed", message: "视频播放失败。", details: nil))
        }
    }

    private func startIfReady() {
        if let player = portablePlayer, let id = token {
            guard !disposed, !started, session.isCurrent(id), player.currentItem?.status == .readyToPlay,
                  container.window != nil, UIApplication.shared.applicationState == .active else { return }
            started = true
            let duration = player.currentItem.map { CMTimeGetSeconds($0.duration) } ?? 0
            if recording == nil && albumVideo == nil {
                scheduleTimeout(seconds: duration.isFinite ? max(30, duration + 10) : 30, id: id, message: "视频播放超时。")
            }
            session.didAdvance(id, seconds: CMTimeGetSeconds(player.currentTime()))
            player.play()
            return
        }
        guard !disposed, !started, let id = token, session.isCurrent(id),
              let nativeView = nativeView, nativeView.livePhoto != nil,
              container.window != nil, UIApplication.shared.applicationState == .active else { return }
        started = true
        scheduleTimeout(seconds: 30, id: id, message: "系统未完成实况播放。")
        nativeView.startPlayback(with: .full)
    }

    func livePhotoView(_ livePhotoView: PHLivePhotoView, canBeginPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) -> Bool {
        livePhotoView === nativeView && playbackStyle == .full && session.isPending && !disposed
            && container.window != nil && UIApplication.shared.applicationState == .active
    }

    func livePhotoView(_ livePhotoView: PHLivePhotoView, willBeginPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
        guard livePhotoView === nativeView, playbackStyle == .full, let id = token else { return }
        // Photos has supplied the full PHLivePhoto, including its cover. There
        // is no public first-video-frame delegate; this is the ready boundary.
        session.didStart(id)
        if session.didBecomeReady(id) { channel.invokeMethod("ready", arguments: nil) }
    }

    func livePhotoView(_ livePhotoView: PHLivePhotoView, didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
        guard livePhotoView === nativeView, playbackStyle == .full, let id = token else { return }
        timeout?.cancel()
        timeout = nil
        // Keep Photos' returned still frame and the exact resource snapshot
        // until Dart has restored its cover and sends stop/disposes this view.
        session.finish(id)
    }

    private func scheduleTimeout(seconds: Double, id: UUID, message: String) {
        timeout?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self = self, self.session.isCurrent(id) else { return }
            self.fail(FlutterError(code: "playback_failed", message: message, details: nil))
        }
        timeout = task
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: task)
    }

    private func fail(_ error: FlutterError) {
        pendingError = error
        stop()
    }

    @objc private func suspend() { stop() }

    private func stop() {
        portableStatus = nil; portableFrame = nil
        if let observer = portableEnd { NotificationCenter.default.removeObserver(observer) }; portableEnd = nil
        if let observer = portableFailure { NotificationCenter.default.removeObserver(observer) }; portableFailure = nil
        if let observer = portableTime { portablePlayer?.removeTimeObserver(observer) }; portableTime = nil
        portablePlayer?.pause(); portableSurface?.playerLayer.player = nil
        portablePlayer?.replaceCurrentItem(with: nil); portablePlayer = nil
        portableSurface?.removeFromSuperview(); portableSurface = nil
        // Clear delegate identity before stopping so synchronous/late end
        // callbacks cannot finish a newer request on the same platform view.
        let oldView = nativeView
        nativeView = nil
        oldView?.delegate = nil
        oldView?.stopPlayback()
        oldView?.livePhoto = nil
        oldView?.removeFromSuperview()
        timeout?.cancel()
        timeout = nil
        if requestID != PHLivePhotoRequestIDInvalid {
            let oldRequest = requestID
            requestID = PHLivePhotoRequestIDInvalid
            PHLivePhoto.cancelRequest(withRequestID: oldRequest)
        }
        token = nil
        started = false
        snapshot = nil
        recording = nil
        albumVideo?.dispose(); albumVideo = nil
        session.stop()
        pendingError = nil
    }

    func dispose() {
        guard !disposed else { return }
        disposed = true
        stop()
        channel.setMethodCallHandler(nil)
        container.windowChanged = nil
        NotificationCenter.default.removeObserver(self)
    }

    deinit {
        stop()
        channel.setMethodCallHandler(nil)
        NotificationCenter.default.removeObserver(self)
    }
}
