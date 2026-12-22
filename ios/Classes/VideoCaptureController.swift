import AVFoundation
import UIKit

enum CaptureMode: String { case photoOnly, videoOnly, photoAndVideo }

/// The same live camera session can produce a JPEG or an audio/video movie.
final class VideoCaptureController: UIViewController, AVCapturePhotoCaptureDelegate, AVCaptureFileOutputRecordingDelegate, UIGestureRecognizerDelegate {
    let controls = CaptureCameraControls(frame: .zero)
    var onImage: ((UIImage) -> Void)?
    var onMovie: ((URL) -> Void)?
    var onFailure: ((String) -> Void)?
    var onCancel: (() -> Void)?
    private let mode: CaptureMode
    private let reviewLabel: String?
    private let minimumDurationMs: Int64
    private let captureHD: Bool
    private let cameraSession: Bool
    private var pinchBaseline: CGFloat = 1 // session queue
    private let durationMs: Int64
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "live_photo_kit.capture.session", qos: .userInitiated)
    private var audioInput: AVCaptureDeviceInput? // session queue
    private var requestingAudio = false // main thread
    private let photos = AVCapturePhotoOutput()
    private let movies = AVCaptureMovieFileOutput()
    private lazy var preview = AVCaptureVideoPreviewLayer(session: session)
    private var camera: AVCaptureDeviceInput?
    private var stopRequested = false   // session queue
    private var closed = false         // session queue
    private var recording = false      // main thread
    private var flash = false
    private let zoomButtons = UIStackView()
    private var tempMovie: URL?

    // A take belongs to the camera until the user confirms it. After the
    // handoff the coordinator owns the same file throughout the MP4 export.
    private var review: RecordedTakeView?
    private var pendingTake: URL?

    init(mode: CaptureMode, durationMs: Int64, minimumDurationMs: Int64 = 0, captureHD: Bool = false,
         reviewLabel: String? = nil, cameraSession: Bool = false) {
        self.cameraSession = cameraSession
        self.minimumDurationMs = minimumDurationMs
        self.captureHD = captureHD
        self.reviewLabel = reviewLabel
        self.mode = mode
        self.durationMs = durationMs
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        preview.videoGravity = .resizeAspectFill
        view.layer.addSublayer(preview)
        controls.frame = view.bounds
        controls.configureVideo(mode: mode, cameraSession: cameraSession)
        if cameraSession {
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            // A wide pinch may begin over the cancel button. Consume those
            // touches once zoom starts so lifting the fingers cannot dismiss.
            pinch.delegate = self
            view.addGestureRecognizer(pinch)
        }
        controls.shutterButton.isEnabled = false
        controls.flipButton.isEnabled = false
        controls.flashButton.isEnabled = false
        controls.onCancel = { [weak self] in self?.onCancel?() }
        controls.onShutter = { [weak self] in self?.takePhoto() }
        controls.onRecord = { [weak self] in self?.startMovie() }
        controls.onStop = { [weak self] in self?.stopMovie() }
        controls.onFlip = { [weak self] in self?.flipCamera() }
        controls.onFlash = { [weak self] in self?.toggleFlash() }
        view.addSubview(controls)
        zoomButtons.isHidden = true
        zoomButtons.spacing = 8
        view.addSubview(zoomButtons)
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted),
            name: .AVCaptureSessionWasInterrupted, object: session)
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted),
            name: .AVCaptureSessionRuntimeError, object: session)
        queue.async { self.prepare() }
    }

    @objc private func interrupted() {
        DispatchQueue.main.async {
            if self.review == nil { self.onFailure?("拍摄被中断，请重新打开相机。") }
        }
    }

    private func prepare() {
        guard !closed else { return }
        do {
            session.beginConfiguration()
            do {
                let useHD = captureHD || (cameraSession && session.canSetSessionPreset(.hd1280x720))
                let preset: AVCaptureSession.Preset = mode == .photoOnly ? .photo : (useHD ? .hd1280x720 : .medium)
                guard session.canSetSessionPreset(preset) else { throw StandaloneVideo.failure("当前相机不支持所选录像画质。") }
                session.sessionPreset = preset
                guard let device = Self.device(.back) ?? Self.device(.front) else {
                    throw StandaloneVideo.failure("没有可用的相机。")
                }
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else { throw StandaloneVideo.failure("无法启用相机。") }
                session.addInput(input)
                if mode == .videoOnly { try attachAudioInput() }
                camera = input
                if mode != .photoOnly {
                    guard session.canAddOutput(movies) else { throw StandaloneVideo.failure("当前相机无法录像。") }
                    session.addOutput(movies)
                    movies.maxRecordedDuration = CMTime(value: durationMs, timescale: 1000)
                }
                if mode != .videoOnly {
                    guard session.canAddOutput(photos) else { throw StandaloneVideo.failure("当前相机无法同时启用录像和拍照。") }
                    session.addOutput(photos)
                }
            } catch {
                session.commitConfiguration()
                throw error
            }
            session.commitConfiguration()
            if mode != .videoOnly, let device = camera?.device { configurePhotoResolution(for: device) }
            session.startRunning()
            refreshCapabilities()
        } catch { fail(error.localizedDescription) }
    }

    static var hasMicrophoneUsageDescription: Bool {
        let usage = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String
        return usage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private func attachAudioInput() throws {
        guard audioInput == nil else { return }
        guard let mic = AVCaptureDevice.default(for: .audio) else { throw StandaloneVideo.failure("没有可用的麦克风。") }
        let input = try AVCaptureDeviceInput(device: mic)
        guard session.canAddInput(input) else { throw StandaloneVideo.failure("无法启用麦克风。") }
        session.addInput(input)
        audioInput = input
    }

    private func configurePhotoResolution(for device: AVCaptureDevice) {
        if #available(iOS 16.0, *) {
            let sizes = device.activeFormat.supportedMaxPhotoDimensions
            if let largest = sizes.max(by: { Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height) }) {
                photos.maxPhotoDimensions = largest
            }
        } else {
            photos.isHighResolutionCaptureEnabled = true
        }
    }

    private static func device(_ position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
    }

    private func refreshCapabilities() {
        guard let device = camera?.device else { return }
        let canSwitch = Self.device(.front) != nil && Self.device(.back) != nil
        let hasFlash = mode == .videoOnly ? device.hasTorch : device.hasFlash || device.hasTorch
        let minimum = device.minAvailableVideoZoomFactor
        let maximum = device.maxAvailableVideoZoomFactor
        let zoom = device.videoZoomFactor
        let isFront = device.position == .front
        DispatchQueue.main.async {
            guard !self.recording, self.review == nil else { return }
            self.controls.shutterButton.isEnabled = true
            self.controls.flipButton.isEnabled = true
            self.controls.flashButton.isEnabled = true
            self.controls.updateCapabilities(canSwitch: canSwitch, hasFlash: hasFlash, flashMode: self.flash ? .on : .off)
            if self.cameraSession { self.controls.flipButton.accessibilityValue = isFront ? "前置" : "后置" }
            self.updateZoomControls(minimum: minimum, maximum: maximum, current: zoom)
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Exclude the held shutter so recording can continue while zooming.
        touch.view !== controls.shutterButton
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        review == nil && controls.shutterButton.isEnabled &&
            controls.viewfinderFrame.contains(gestureRecognizer.location(in: view))
    }

    @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard review == nil, controls.shutterButton.isEnabled,
              controls.viewfinderFrame.contains(gesture.location(in: view)),
              gesture.state == .began || gesture.state == .changed else { return }
        let begin = gesture.state == .began
        let scale = gesture.scale
        guard scale.isFinite && scale > 0 else { return }
        queue.async {
            guard !self.closed, let device = self.camera?.device else { return }
            if begin { self.pinchBaseline = device.videoZoomFactor }
            guard (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            device.videoZoomFactor = max(device.minAvailableVideoZoomFactor,
                min(self.pinchBaseline * scale, device.maxAvailableVideoZoomFactor))
        }
    }

    func updateZoomControls(minimum: CGFloat, maximum: CGFloat, current: CGFloat) {
        guard !cameraSession else { return }
        let stops: [CGFloat] = [1, 2, 3].filter { $0 >= minimum && $0 <= maximum }
        zoomButtons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        zoomButtons.isHidden = stops.count < 2
        guard !zoomButtons.isHidden else { return }
        for factor in stops {
            let button = UIButton(type: .system)
            button.setTitle("\(Int(factor))×", for: .normal)
            let selected = abs(factor - current) < 0.1
            button.setTitleColor(.white, for: .normal)
            button.backgroundColor = selected ? MediaControlStyle.accent : MediaControlStyle.surface
            button.layer.cornerRadius = 22
            button.titleLabel?.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(
                for: .systemFont(ofSize: 15, weight: .semibold), maximumPointSize: 21)
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            button.widthAnchor.constraint(equalToConstant: 44).isActive = true
            button.heightAnchor.constraint(equalToConstant: 44).isActive = true
            if selected { button.accessibilityTraits.insert(.selected) }
            button.accessibilityLabel = "\(Int(factor)) 倍变焦"
            button.addAction(UIAction { [weak self] _ in self?.setZoom(factor) }, for: .touchUpInside)
            zoomButtons.addArrangedSubview(button)
        }
        view.setNeedsLayout()
    }

    private func setZoom(_ factor: CGFloat) {
        queue.async {
            guard !self.closed, let device = self.camera?.device, (try? device.lockForConfiguration()) != nil else { return }
            device.videoZoomFactor = max(device.minAvailableVideoZoomFactor, min(factor, device.maxAvailableVideoZoomFactor))
            device.unlockForConfiguration()
            self.refreshCapabilities()
        }
    }

    private func toggleFlash() {
        flash.toggle()
        let enabled = flash
        queue.async {
            if let device = self.camera?.device, device.isTorchModeSupported(enabled ? .on : .off),
               (try? device.lockForConfiguration()) != nil {
                device.torchMode = enabled ? .on : .off
                device.unlockForConfiguration()
            }
            self.refreshCapabilities()
        }
    }

    private func flipCamera() {
        zoomButtons.isHidden = true
        controls.flipButton.isEnabled = false
        controls.shutterButton.isEnabled = false
        flash = false
        queue.async {
            guard !self.closed, let old = self.camera else { return }
            defer { self.refreshCapabilities() }
            guard let device = Self.device(old.device.position == .back ? .front : .back),
                  let next = try? AVCaptureDeviceInput(device: device) else { return }
            self.session.beginConfiguration()
            self.session.removeInput(old)
            if self.session.canAddInput(next) { self.session.addInput(next); self.camera = next }
            else if self.session.canAddInput(old) { self.session.addInput(old) }
            self.session.commitConfiguration()
            if let active = self.camera?.device {
                if self.mode != .videoOnly { self.configurePhotoResolution(for: active) }
                if self.cameraSession, (try? active.lockForConfiguration()) != nil {
                    active.videoZoomFactor = max(active.minAvailableVideoZoomFactor, min(1, active.maxAvailableVideoZoomFactor))
                    active.unlockForConfiguration()
                }
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        controls.frame = view.bounds
        controls.layoutIfNeeded()
        preview.frame = controls.viewfinderFrame
        review?.frame = view.bounds
        review?.layoutMovie(in: controls.viewfinderFrame, buttonY: controls.shutterButton.center.y)
        preview.connection?.videoOrientation = orientation
        let size = zoomButtons.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        zoomButtons.frame = CGRect(x: (view.bounds.width - size.width) / 2,
                                   y: controls.hintTop - size.height - 8, width: size.width, height: size.height)
    }

    private var orientation: AVCaptureVideoOrientation {
        switch view.window?.windowScene?.interfaceOrientation {
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        case .portraitUpsideDown: return .portraitUpsideDown
        default: return .portrait
        }
    }

    private func prepareConnection(_ connection: AVCaptureConnection?, orientation: AVCaptureVideoOrientation) {
        connection?.videoOrientation = orientation
        if cameraSession, let connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = camera?.device.position == .front
        }
    }

    private func takePhoto() {
        zoomButtons.isHidden = true
        let orientation = self.orientation
        let flash = self.flash
        queue.async {
            guard !self.closed else { return }
            self.prepareConnection(self.photos.connection(with: .video), orientation: orientation)
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            if #available(iOS 16.0, *) { settings.maxPhotoDimensions = self.photos.maxPhotoDimensions }
            else { settings.isHighResolutionPhotoEnabled = self.photos.isHighResolutionCaptureEnabled }
            if flash && self.photos.supportedFlashModes.contains(.on) { settings.flashMode = .on }
            self.photos.capturePhoto(with: settings, delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil, let data = photo.fileDataRepresentation(), let image = UIImage(data: data) else {
            fail(error?.localizedDescription ?? "相机未返回有效照片。")
            return
        }
        DispatchQueue.main.async { self.onImage?(image) }
    }

    // A permission sheet interrupts the hold gesture. Never start recording from its completion.
    func checkRecordingPermission(status: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio),
                                  hasUsage: Bool = VideoCaptureController.hasMicrophoneUsageDescription,
                                  request: (@escaping (Bool) -> Void) -> Void = { AVCaptureDevice.requestAccess(for: .audio, completionHandler: $0) }) -> Bool {
        guard mode == .photoAndVideo else { return true }
        guard hasUsage else {
            controls.showRecordingNotice("录像需要宿主配置麦克风权限，仍可轻触拍照。")
            return false
        }
        switch status {
        case .authorized: return true
        case .notDetermined:
            guard !requestingAudio else { return false }
            requestingAudio = true
            request { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.requestingAudio = false
                    self.controls.showRecordingNotice(granted ? "麦克风已授权，请再次长按录像。" : "麦克风未授权，仍可轻触拍照。")
                }
            }
        default: controls.showRecordingNotice("录像需要麦克风权限，可在系统设置开启。")
        }
        return false
    }

    private func startMovie() {
        guard !recording, !requestingAudio else { return }
        guard checkRecordingPermission() else { return }
        recording = true
        controls.recordingStarted(limit: Double(durationMs) / 1000)
        zoomButtons.isHidden = true
        let orientation = self.orientation
        queue.async {
            guard !self.closed else { return }
            if self.audioInput == nil {
                self.session.beginConfiguration()
                do {
                    try self.attachAudioInput()
                    self.session.commitConfiguration()
                } catch {
                    self.session.commitConfiguration()
                    DispatchQueue.main.async {
                        self.recording = false
                        self.controls.resetAfterRetake()
                        self.controls.showRecordingNotice("麦克风不可用，仍可轻触拍照。")
                    }
                    self.refreshCapabilities()
                    return
                }
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("live-photo-record-\(UUID()).mov")
            self.tempMovie = url
            self.stopRequested = false
            self.prepareConnection(self.movies.connection(with: .video), orientation: orientation)
            self.movies.startRecording(to: url, recordingDelegate: self)
        }
    }

    private func stopMovie() {
        guard recording else { return }
        controls.recordingFinished()
        queue.async {
            self.stopRequested = true
            if self.movies.isRecording { self.movies.stopRecording() }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        queue.async {
            if self.stopRequested || self.closed {
                if self.movies.isRecording { self.movies.stopRecording() }
            } else if self.cameraSession {
                DispatchQueue.main.async {
                    guard self.onMovie != nil else { return }
                    self.controls.recordingClockStarted(limit: Double(self.durationMs) / 1000)
                }
            }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from connections: [AVCaptureConnection], error: Error?) {
        queue.async {
            self.tempMovie = nil
            let nsError = error as NSError?
            let usable = nsError == nil || nsError?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool == true
            let noFrames = self.cameraSession && self.stopRequested && nsError?.domain == AVFoundationErrorDomain
                && nsError?.code == AVError.noDataCaptured.rawValue
            if self.closed || (!usable && !noFrames) {
                try? FileManager.default.removeItem(at: url)
                if !self.closed { self.fail(error?.localizedDescription ?? "录像失败。") }
                return
            }
            if noFrames || (self.minimumDurationMs > 0 &&
                !StandaloneVideo.meetsMinimum(AVURLAsset(url: url).duration, minimumMs: self.minimumDurationMs)) {
                try? FileManager.default.removeItem(at: url)
                DispatchQueue.main.async {
                    self.recording = false
                    self.controls.resetAfterRetake()
                    self.controls.showShortRecordingNotice(minimumMs: self.minimumDurationMs)
                }
                self.refreshCapabilities()
                return
            }
            // Keep a real frame in the viewfinder while the decoder starts
            // and the capture session releases its microphone and camera.
            var poster: CGImage?
            if self.reviewLabel != nil {
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 1280, height: 1280)
                poster = try? generator.copyCGImage(at: .zero, actualTime: nil)
            }
            let firstFrame = poster
            DispatchQueue.main.async {
                self.controls.recordingFinished()
                guard let receive = self.onMovie else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                if let label = self.reviewLabel {
                    self.showReview(url, poster: firstFrame, confirmText: label)
                } else {
                    receive(url)
                }
            }
        }
    }

    private func showReview(_ url: URL, poster: CGImage?, confirmText: String) {
        let panel = RecordedTakeView(url: url, poster: poster, confirmText: confirmText, cameraSession: cameraSession)
        pendingTake = url
        review = panel
        controls.isHidden = true
        zoomButtons.isHidden = true
        panel.retake = { [weak self] in self?.retakeMovie() }
        panel.confirm = { [weak self] in self?.confirmMovie() }
        view.addSubview(panel)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        queue.async { [weak panel] in
            if self.session.isRunning { self.session.stopRunning() }
            DispatchQueue.main.async { [weak panel] in
                if self.review === panel { panel?.resume() }
            }
        }
    }

    private func retakeMovie() {
        guard let url = pendingTake else { return }
        pendingTake = nil
        removeReview()
        recording = false
        controls.isHidden = false
        controls.resetAfterRetake()
        queue.async {
            try? FileManager.default.removeItem(at: url)
            guard !self.closed, self.camera != nil else { return }
            if self.mode == .photoAndVideo, let input = self.audioInput {
                self.session.beginConfiguration()
                self.session.removeInput(input)
                self.audioInput = nil
                self.session.commitConfiguration()
            }
            if !self.session.isRunning { self.session.startRunning() }
            self.refreshCapabilities()
        }
    }

    private func confirmMovie() {
        guard let url = pendingTake, let receive = onMovie else { return }
        pendingTake = nil
        review?.beginDelivery()
        receive(url)
    }

    private func removeReview() {
        review?.finish()
        review?.removeFromSuperview()
        review = nil
    }

    override func accessibilityPerformEscape() -> Bool {
        guard pendingTake != nil else { return super.accessibilityPerformEscape() }
        retakeMovie()
        return true
    }

    private func fail(_ message: String) { DispatchQueue.main.async { self.onFailure?(message) } }

    func close() {
        controls.stopHintUpdates()
        NotificationCenter.default.removeObserver(self)
        removeReview()
        if let url = pendingTake {
            pendingTake = nil
            queue.async { try? FileManager.default.removeItem(at: url) }
        }
        onMovie = nil
        onImage = nil
        onCancel = nil
        onFailure = nil
        queue.async {
            self.closed = true
            if self.movies.isRecording { self.movies.stopRecording() }
            if self.session.isRunning { self.session.stopRunning() }
            if let url = self.tempMovie { try? FileManager.default.removeItem(at: url) }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if presentingViewController == nil || isBeingDismissed { onCancel?() }
    }
}

/// Playback and its controls occupy the existing viewfinder and shutter bar.
private final class RecordedTakeView: UIView {
    var retake: (() -> Void)?
    var confirm: (() -> Void)?
    private let url: URL
    private let cameraSession: Bool
    private let posterLayer = CALayer()
    private let movieLayer = AVPlayerLayer()
    private let back = UIButton(type: .system)
    private let use = UIButton(type: .system)
    private let retry = UIButton(type: .system)
    private let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    private var loopStatus: NSKeyValueObservation?
    private var delivering = false

    init(url: URL, poster: CGImage?, confirmText: String, cameraSession: Bool) {
        self.url = url
        self.cameraSession = cameraSession
        super.init(frame: .zero)
        posterLayer.contents = poster
        posterLayer.contentsGravity = .resizeAspectFill
        posterLayer.masksToBounds = true
        layer.addSublayer(posterLayer)
        movieLayer.player = player
        movieLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(movieLayer)
        MediaControlStyle.icon(back, "chevron.backward", "返回拍摄")
        if cameraSession {
            back.setImage(CameraSessionIcon.back, for: .normal)
            back.backgroundColor = MediaControlStyle.cameraNavigation
        }
        back.accessibilityIdentifier = "recording-retake"
        back.addAction(UIAction { [weak self] _ in self?.retake?() }, for: .touchUpInside)
        use.setTitle(confirmText, for: .normal)
        use.accessibilityIdentifier = "recording-confirm"
        MediaControlStyle.confirmation(use)
        use.addAction(UIAction { [weak self] _ in self?.confirm?() }, for: .touchUpInside)
        retry.setTitle("回放失败，点击重试", for: .normal)
        retry.setTitleColor(.white, for: .normal)
        retry.backgroundColor = MediaControlStyle.surface
        retry.titleLabel?.font = .preferredFont(forTextStyle: .callout)
        retry.titleLabel?.adjustsFontForContentSizeCategory = true
        retry.layer.cornerRadius = 12
        retry.isHidden = true
        retry.addAction(UIAction { [weak self] _ in self?.loadMovie() }, for: .touchUpInside)
        [back, use, retry].forEach(addSubview)
        NotificationCenter.default.addObserver(self, selector: #selector(pause),
            name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(resume),
            name: UIApplication.didBecomeActiveNotification, object: nil)
        loadMovie()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func loadMovie() {
        clearMovie()
        retry.isHidden = true
        let loop = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        looper = loop
        loopStatus = loop.observe(\.status, options: [.initial, .new]) { [weak self] loop, _ in
            guard loop.status == .failed else { return }
            DispatchQueue.main.async {
                guard let self = self, self.looper === loop, !self.delivering else { return }
                self.retry.isHidden = false
            }
        }
        resume()
    }

    func layoutMovie(in frame: CGRect, buttonY: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        posterLayer.frame = frame
        movieLayer.frame = frame
        CATransaction.commit()
        let safe = safeAreaInsets
        back.frame = CGRect(x: safe.left + 12, y: safe.top + 8, width: 48, height: 48)
        let right = bounds.width - safe.right - 24
        let width = min(max(cameraSession ? 88 : 76, use.intrinsicContentSize.width + (cameraSession ? 40 : 32)),
                        max(0, right - safe.left - 24))
        let height = max(48, use.intrinsicContentSize.height + 8)
        use.frame = CGRect(x: right - width, y: buttonY - height / 2, width: width, height: height)
        retry.bounds.size = CGSize(width: min(bounds.width, retry.intrinsicContentSize.width + 32),
                                   height: max(48, retry.intrinsicContentSize.height + 8))
        retry.center = CGPoint(x: frame.midX, y: frame.midY)
    }

    @objc private func pause() { player.pause() }
    @objc func resume() {
        if !delivering, window != nil, UIApplication.shared.applicationState == .active { player.play() }
    }

    func beginDelivery() {
        delivering = true
        pause()
        isUserInteractionEnabled = false
    }

    private func clearMovie() {
        loopStatus = nil
        player.pause()
        looper?.disableLooping()
        looper = nil
        player.removeAllItems()
    }

    func finish() {
        beginDelivery()
        NotificationCenter.default.removeObserver(self)
        clearMovie()
        movieLayer.player = nil
    }
}
