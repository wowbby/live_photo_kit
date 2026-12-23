import UIKit

enum MediaControlStyle {
    static let accent = UIColor(red: 19 / 255, green: 189 / 255, blue: 192 / 255, alpha: 1)
    static let surface = UIColor(red: 31 / 255, green: 37 / 255, blue: 39 / 255, alpha: 0.82)
    static let cameraNavigation = UIColor(white: 0, alpha: 0.4)
    static let symbolSize = UIImage.SymbolConfiguration(pointSize: 21, weight: .medium)

    static func icon(_ button: UIButton, _ symbol: String, _ label: String, active: Bool = false) {
        button.setImage(UIImage(systemName: symbol, withConfiguration: symbolSize), for: .normal)
        button.tintColor = active ? accent : .white
        button.backgroundColor = surface
        button.layer.cornerRadius = 24
        button.accessibilityLabel = label
    }

    static func confirmation(_ button: UIButton) {
        button.setTitleColor(.white, for: .normal)
        button.backgroundColor = accent
        button.layer.cornerRadius = 12
        button.layer.cornerCurve = .continuous
        button.titleLabel?.font = UIFontMetrics(forTextStyle: .callout).scaledFont(for: .systemFont(ofSize: 16, weight: .semibold))
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.titleLabel?.adjustsFontSizeToFitWidth = true
    }
}

/// The camera session uses the same 24-point stroke paths as the Android camera.
enum CameraSessionIcon {
    private static func draw(_ lines: (UIBezierPath) -> Void) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { _ in
            let path = UIBezierPath()
            path.lineWidth = 1.8
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            lines(path)
            UIColor.white.setStroke()
            path.stroke()
        }.withRenderingMode(.alwaysTemplate)
    }

    static let close = draw { p in
        p.move(to: .init(x: 6, y: 6))
        p.addLine(to: .init(x: 18, y: 18))
        p.move(to: .init(x: 18, y: 6))
        p.addLine(to: .init(x: 6, y: 18))
    }

    static let back = draw { p in
        p.move(to: .init(x: 14.5, y: 4.5))
        p.addLine(to: .init(x: 7, y: 12))
        p.addLine(to: .init(x: 14.5, y: 19.5))
    }

    static let flash = draw { p in
        p.move(to: .init(x: 13, y: 2))
        p.addLine(to: .init(x: 4.5, y: 13.5))
        p.addLine(to: .init(x: 10.8, y: 13.5))
        p.addLine(to: .init(x: 10.1, y: 22))
        p.addLine(to: .init(x: 19.5, y: 9.6))
        p.addLine(to: .init(x: 13.1, y: 9.6))
        p.close()
    }

    static let flashOff = draw { p in
        p.move(to: .init(x: 12, y: 5))
        p.addLine(to: .init(x: 13.5, y: 2))
        p.addLine(to: .init(x: 13, y: 9))
        p.addLine(to: .init(x: 19.5, y: 9))
        p.addLine(to: .init(x: 17.6, y: 11.6))
        p.move(to: .init(x: 15.3, y: 15.1))
        p.addLine(to: .init(x: 10, y: 22))
        p.addLine(to: .init(x: 10.8, y: 13.5))
        p.addLine(to: .init(x: 4.5, y: 13.5))
        p.addLine(to: .init(x: 7.4, y: 9.6))
        p.move(to: .init(x: 2.8, y: 3))
        p.addLine(to: .init(x: 21.2, y: 21.4))
    }

    static let flip = draw { p in
        p.move(to: .init(x: 4, y: 9))
        p.addCurve(to: .init(x: 11.7, y: 3.5), controlPoint1: .init(x: 5.1, y: 5.5), controlPoint2: .init(x: 8.1, y: 3.5))
        p.addCurve(to: .init(x: 20, y: 9.5), controlPoint1: .init(x: 15.7, y: 3.5), controlPoint2: .init(x: 18.9, y: 6.2))
        p.addLine(to: .init(x: 16.5, y: 8.5))
        p.move(to: .init(x: 20, y: 9.5))
        p.addLine(to: .init(x: 21, y: 5.8))
        p.move(to: .init(x: 20, y: 15))
        p.addCurve(to: .init(x: 12.2, y: 20.5), controlPoint1: .init(x: 18.8, y: 18.6), controlPoint2: .init(x: 15.8, y: 20.5))
        p.addCurve(to: .init(x: 4, y: 14.5), controlPoint1: .init(x: 8.2, y: 20.5), controlPoint2: .init(x: 5.2, y: 18))
        p.addLine(to: .init(x: 7.6, y: 15.5))
        p.move(to: .init(x: 4, y: 14.5))
        p.addLine(to: .init(x: 3, y: 18.1))
    }
}

/// The picker supplies a portrait 3:4 viewfinder at the top of its bounds when
/// system controls are hidden. Only the viewfinder is aspect-filled; the capture
/// and the subsequent editable preview retain the complete original photo.
enum CaptureCameraLayout {
    static func viewfinder(bounds: CGRect, shutterTop: CGFloat, spacing: CGFloat = 20) -> CGRect {
        let height = max(0, min(bounds.width * 16 / 9, shutterTop - spacing - bounds.minY))
        return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: height)
    }

    static func previewTransform(bounds: CGRect, viewfinder: CGRect) -> CGAffineTransform {
        guard bounds.width > 0 else { return .identity }
        // UIView transforms act around the original preview's center. Assign an
        // absolute transform on every layout; never accumulate translations.
        let scale = max(viewfinder.width / bounds.width, viewfinder.height / (bounds.width * 4 / 3))
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                 tx: viewfinder.midX - bounds.midX,
                                 ty: viewfinder.midY - (bounds.minY + bounds.width * 2 / 3))
    }
}

/// The transparent viewfinder keeps UIKit's focus gestures. Reposition the
/// camera via its public transform, without copying frames or cropping photos.
final class CaptureCameraControls: UIView {
    let shutterButton = UIButton(type: .custom)
    let cancelButton = UIButton(type: .system)
    let flipButton = UIButton(type: .system)
    let flashButton = UIButton(type: .system)
    var onShutter: (() -> Void)?
    var onRecord: (() -> Void)?
    var onStop: (() -> Void)?
    private var mode = CaptureMode.photoOnly
    private var recording = false
    private let progress = CAShapeLayer()
    private let progressTrack = CAShapeLayer()
    private let shutterCenter = UIView(frame: CGRect(x: 8, y: 8, width: 64, height: 64))
    var onCancel: (() -> Void)?
    var onFlip: (() -> Void)?
    var onFlash: (() -> Void)?
    private let spinner = UIActivityIndicatorView(style: .large)
    private let hint = UILabel()
    private var hintTimer: Timer? { didSet { oldValue?.invalidate() } }
    private let bottomBar = UIView()
    private var busy = false
    private var cameraSession = false
    private var shutterBottom: NSLayoutConstraint!
    private var cover: UIImageView?
    private(set) var viewfinderFrame = CGRect.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        shutterButton.backgroundColor = .clear
        shutterButton.layer.cornerRadius = 40
        shutterButton.layer.borderWidth = 2
        shutterButton.layer.borderColor = UIColor.white.cgColor
        shutterButton.layer.addSublayer(progress)
        shutterCenter.backgroundColor = .white
        shutterCenter.layer.cornerRadius = 32
        shutterCenter.isUserInteractionEnabled = false
        shutterButton.addSubview(shutterCenter)
        shutterButton.accessibilityLabel = "拍照"
        shutterButton.accessibilityIdentifier = "camera-shutter"
        shutterButton.addTarget(self, action: #selector(shutter), for: .touchUpInside)
        configure(cancelButton, symbol: "xmark", label: "取消拍照", identifier: "camera-cancel")
        configure(flipButton, symbol: "arrow.triangle.2.circlepath", label: "切换摄像头", identifier: "camera-flip")
        configure(flashButton, symbol: "bolt.badge.a", label: "闪光灯", identifier: "camera-flash")
        cancelButton.addTarget(self, action: #selector(cancel), for: .touchUpInside)
        flipButton.addTarget(self, action: #selector(flip), for: .touchUpInside)
        flashButton.addTarget(self, action: #selector(flash), for: .touchUpInside)
        hint.isHidden = true
        hint.textColor = .white
        hint.font = .preferredFont(forTextStyle: .footnote)
        hint.adjustsFontForContentSizeCategory = true
        hint.textAlignment = .center
        hint.backgroundColor = MediaControlStyle.surface
        hint.layer.cornerRadius = 12
        hint.clipsToBounds = true
        spinner.color = .white
        spinner.hidesWhenStopped = true
        bottomBar.backgroundColor = .black
        bottomBar.isUserInteractionEnabled = false
        addSubview(bottomBar)
        for control in [shutterButton, cancelButton, flipButton, flashButton] {
            control.translatesAutoresizingMaskIntoConstraints = false
            addSubview(control)
        }
        addSubview(hint)
        addSubview(spinner)
        let safe = safeAreaLayoutGuide
        shutterBottom = shutterButton.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -32)
        NSLayoutConstraint.activate([
            shutterButton.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            shutterBottom,
            shutterButton.widthAnchor.constraint(equalToConstant: 80),
            shutterButton.heightAnchor.constraint(equalToConstant: 80),
            cancelButton.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            cancelButton.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 12),
            cancelButton.widthAnchor.constraint(equalToConstant: 48),
            cancelButton.heightAnchor.constraint(equalToConstant: 48),
            flipButton.centerYAnchor.constraint(equalTo: shutterButton.centerYAnchor),
            flipButton.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -34),
            flipButton.widthAnchor.constraint(equalToConstant: 48),
            flipButton.heightAnchor.constraint(equalToConstant: 48),
            flashButton.centerYAnchor.constraint(equalTo: shutterButton.centerYAnchor),
            flashButton.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 34),
            flashButton.widthAnchor.constraint(equalToConstant: 48),
            flashButton.heightAnchor.constraint(equalToConstant: 48),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { hintTimer?.invalidate() }

    override func layoutSubviews() {
        super.layoutSubviews()
        // New camera sessions and the Dart confirmation screen share an identical
        // top-aligned viewfinder with 112 points reserved above the bottom safe area.
        viewfinderFrame = CaptureCameraLayout.viewfinder(bounds: bounds,
            shutterTop: shutterButton.frame.minY, spacing: cameraSession ? 16 : 20)
        bottomBar.frame = CGRect(x: bounds.minX, y: viewfinderFrame.maxY,
                                 width: bounds.width, height: bounds.maxY - viewfinderFrame.maxY)
        cover?.frame = viewfinderFrame
        cover?.contentMode = coverMode
        spinner.sizeToFit()
        spinner.center = CGPoint(x: viewfinderFrame.midX, y: viewfinderFrame.midY)
        let available = max(0, bounds.width - 32)
        let text = hint.sizeThatFits(CGSize(width: max(0, available - 24), height: bounds.height))
        let width = min(available, text.width + 24)
        let height = text.height + (cameraSession ? 10 : 8)
        hint.frame = CGRect(x: bounds.midX - width / 2, y: viewfinderFrame.maxY - height - 12,
                            width: width, height: height)
        hint.layer.cornerRadius = cameraSession ? min(18, height / 2) : height / 2
    }

    var hintTop: CGFloat { hint.frame.minY }

    private func configure(_ button: UIButton, symbol: String, label: String, identifier: String) {
        MediaControlStyle.icon(button, symbol, label)
        button.accessibilityIdentifier = identifier
    }

    func updateCapabilities(canSwitch: Bool, hasFlash: Bool, flashMode: UIImagePickerController.CameraFlashMode) {
        flipButton.isHidden = !canSwitch
        flashButton.isHidden = !hasFlash
        let label: String
        let symbol: String
        switch flashMode {
        case .auto: label = "自动"; symbol = "bolt.badge.a"
        case .on: label = "开启"; symbol = "bolt.fill"
        default: label = "关闭"; symbol = "bolt.slash"
        }
        flashButton.accessibilityValue = label
        let icon = cameraSession ? (flashMode == .on ? CameraSessionIcon.flash : CameraSessionIcon.flashOff)
                                 : UIImage(systemName: symbol, withConfiguration: MediaControlStyle.symbolSize)
        flashButton.setImage(icon, for: .normal)
        flashButton.tintColor = flashMode == .on ? MediaControlStyle.accent : .white
    }

    private var holdToRecord: Bool { mode == .photoAndVideo || (mode == .videoOnly && cameraSession) }

    private var readyHint: String {
        switch mode {
        case .photoOnly: return "轻触拍照"
        case .photoAndVideo: return "轻触拍照，长按录像"
        case .videoOnly: return holdToRecord ? "长按录像" : "点击开始录像"
        }
    }

    private func showReadyState() {
        shutterButton.accessibilityLabel = mode == .videoOnly ? (holdToRecord ? "长按录像" : "开始录像") : "拍照"
        if holdToRecord { enableAccessibleRecording() }
        hint.text = readyHint
        setNeedsLayout()
    }

    func configureVideo(mode: CaptureMode, cameraSession: Bool = false) {
        self.mode = mode
        self.cameraSession = cameraSession
        if cameraSession {
            shutterBottom.constant = -16
            hint.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 14))
            hint.numberOfLines = 0
            hint.backgroundColor = UIColor(red: 16 / 255, green: 20 / 255, blue: 21 / 255, alpha: 179 / 255)
            cancelButton.setImage(CameraSessionIcon.close, for: .normal)
            cancelButton.backgroundColor = MediaControlStyle.cameraNavigation
            flipButton.setImage(CameraSessionIcon.flip, for: .normal)
            flashButton.setImage(CameraSessionIcon.flashOff, for: .normal)
            [flipButton, flashButton].forEach { $0.backgroundColor = .clear }
        }
        showReadyState()
        cancelButton.accessibilityLabel = "取消拍摄"
        hint.isHidden = false
        if holdToRecord {
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
            hold.minimumPressDuration = 0.35
            shutterButton.addGestureRecognizer(hold)
        }
        progress.path = UIBezierPath(arcCenter: CGPoint(x: 40, y: 40), radius: cameraSession ? 37.5 : 40,
                                     startAngle: -.pi / 2, endAngle: .pi * 1.5, clockwise: true).cgPath
        progress.fillColor = UIColor.clear.cgColor
        progress.strokeColor = MediaControlStyle.accent.cgColor
        progress.lineCap = .round
        progress.lineWidth = 5
        progress.strokeEnd = 0
        if cameraSession {
            progress.actions = ["strokeEnd": NSNull()]
            progressTrack.actions = ["hidden": NSNull()]
            progressTrack.isHidden = true
            progressTrack.path = progress.path
            progressTrack.lineWidth = progress.lineWidth
            progressTrack.fillColor = UIColor.clear.cgColor
            progressTrack.strokeColor = UIColor(red: 69 / 255, green: 80 / 255, blue: 78 / 255, alpha: 1).cgColor
            shutterButton.layer.insertSublayer(progressTrack, below: progress)
        }
    }

    private func enableAccessibleRecording() {
        shutterButton.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "开始录像", target: self, selector: #selector(accessibleRecord))
        ]
    }

    func resetAfterRetake() {
        stopHintUpdates()
        busy = false
        recording = false
        if cameraSession {
            progressTrack.isHidden = true
            shutterButton.layer.borderWidth = 2
            flipButton.alpha = 1
            flashButton.alpha = 1
        }
        shutterCenter.transform = .identity
        progress.removeAllAnimations()
        progress.strokeEnd = 0
        shutterButton.isEnabled = false // Re-enabled once the original camera is running again.
        showReadyState()
        spinner.stopAnimating()
    }

    func resumePhotoCapture() {
        resetAfterRetake()
        shutterButton.isEnabled = true
        shutterButton.alpha = 1
        flipButton.isEnabled = true
        flashButton.isEnabled = true
        hint.isHidden = true
    }

    @objc private func accessibleRecord() -> Bool {
        guard !busy, !recording else { return false }
        onRecord?()
        return true
    }

    @objc private func held(_ gesture: UILongPressGestureRecognizer) {
        if gesture.state == .began, !busy, !recording { onRecord?() }
        if [.ended, .cancelled, .failed].contains(gesture.state), recording { onStop?() }
    }

    func stopHintUpdates() {
        hintTimer = nil
    }

    func showRecordingNotice(_ text: String, temporary: Bool = false) {
        stopHintUpdates()
        hint.text = text
        setNeedsLayout()
        UIAccessibility.post(notification: .announcement, argument: text)
        if cameraSession && temporary {
            hintTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
                guard let self, !self.busy, !self.recording else { return }
                self.hint.text = self.readyHint
                self.setNeedsLayout()
            }
        }
    }

    func showShortRecordingNotice(minimumMs: Int64) {
        let seconds = NSDecimalNumber(value: minimumMs).dividing(by: 1000).stringValue
        let text = minimumMs > 0 ? "录像至少需要\(seconds)秒，请重新录制" : "录像时间过短，请重新录制"
        showRecordingNotice(cameraSession ? text : text + "。", temporary: true)
    }

    func recordingStarted(limit: TimeInterval) {
        stopHintUpdates()
        recording = true
        flipButton.isEnabled = false
        flashButton.isEnabled = false
        shutterButton.accessibilityLabel = "停止录像"
        shutterButton.accessibilityCustomActions = nil
        if cameraSession {
            // Keep each control's hardware capability (isHidden) intact for retakes.
            flipButton.alpha = 0
            flashButton.alpha = 0
            shutterButton.layer.borderWidth = 0
            progressTrack.isHidden = false
            shutterCenter.transform = CGAffineTransform(scaleX: 28 / 64, y: 28 / 64)
            updateClock(elapsed: 0, limit: limit)
        } else {
            hint.text = holdToRecord ? "松开结束录像" : "点击结束录像"
            shutterCenter.transform = CGAffineTransform(scaleX: 0.5, y: 0.5)
            animateProgress(limit: limit)
            setNeedsLayout()
        }
    }

    private func updateClock(elapsed: TimeInterval, limit: TimeInterval) {
        func label(_ time: TimeInterval) -> String {
            let seconds = Int(time)
            return String(format: "%02ld:%02ld", seconds / 60, seconds % 60)
        }
        hint.text = "松开结束  \(label(min(elapsed, limit))) / \(label(limit))"
        setNeedsLayout()
    }

    // Starting a movie may first attach the microphone. Count from the first
    // recording callback, and ignore one arriving after the finger was lifted.
    func recordingClockStarted(limit: TimeInterval) {
        guard cameraSession, recording else { return }
        let start = CACurrentMediaTime()
        animateProgress(limit: limit)
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.updateClock(elapsed: CACurrentMediaTime() - start, limit: limit)
        }
        hintTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func animateProgress(limit: TimeInterval) {
        let animation = CABasicAnimation(keyPath: "strokeEnd")
        animation.fromValue = 0
        animation.toValue = 1
        animation.duration = limit
        progress.strokeEnd = 1
        progress.add(animation, forKey: "duration")
    }

    func recordingFinished() {
        stopHintUpdates()
        busy = true
        recording = false
        progress.removeAllAnimations()
        shutterButton.isEnabled = false
        hint.text = "正在准备视频…"
        spinner.startAnimating()
        setNeedsLayout()
    }

    private var coverMode: UIView.ContentMode {
        cameraSession && viewfinderFrame.width >= viewfinderFrame.height ? .scaleAspectFit : .scaleAspectFill
    }

    func showCapturedImage(_ image: UIImage) {
        let imageView = UIImageView(image: image)
        layoutIfNeeded()
        imageView.frame = viewfinderFrame
        // Hold the last camera composition while encoding. The Flutter preview
        // then displays the full original; this does not crop the saved file.
        imageView.contentMode = coverMode
        imageView.clipsToBounds = true
        imageView.backgroundColor = .black
        cover?.removeFromSuperview()
        insertSubview(imageView, at: 0)
        cover = imageView
        if cameraSession {
            spinner.stopAnimating()
            hint.isHidden = true
        } else {
            hint.text = "正在准备照片…"
        }
        setNeedsLayout()
    }

    func detachedCover() -> UIImageView? {
        guard let cover else { return nil }
        self.cover = nil
        cover.removeFromSuperview()
        return cover
    }

    @objc private func shutter() {
        guard !busy else { return }
        if recording { onStop?(); return }
        if mode == .videoOnly {
            if holdToRecord { showRecordingNotice("长按录像，松开结束", temporary: true) } else { onRecord?() }
            return
        }
        guard let action = onShutter else { return }
        stopHintUpdates()
        busy = true
        shutterButton.isEnabled = false
        shutterButton.alpha = 0.55
        flipButton.isEnabled = false
        flashButton.isEnabled = false
        hint.text = "正在拍摄…"
        hint.isHidden = cameraSession
        setNeedsLayout()
        if !cameraSession { spinner.startAnimating() }
        action()
    }
    @objc private func cancel() { onCancel?() }
    @objc private func flip() { if !busy { onFlip?() } }
    @objc private func flash() { if !busy { onFlash?() } }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if busy { return hit }
        return (hit === self || hit === hint) && viewfinderFrame.contains(point) ? nil : hit
    }
}
