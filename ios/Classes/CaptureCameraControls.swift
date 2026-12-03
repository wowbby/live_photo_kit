import UIKit

enum MediaControlStyle {
    static let accent = UIColor(red: 2 / 255, green: 193 / 255, blue: 96 / 255, alpha: 1)
    static let surface = UIColor(red: 31 / 255, green: 37 / 255, blue: 39 / 255, alpha: 0.82)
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

/// The picker supplies a portrait 3:4 viewfinder at the top of its bounds when
/// system controls are hidden. Only the viewfinder is aspect-filled; the capture
/// and the subsequent editable preview retain the complete original photo.
enum CaptureCameraLayout {
    static func viewfinder(bounds: CGRect, shutterTop: CGFloat) -> CGRect {
        let height = max(0, min(bounds.width * 16 / 9, shutterTop - 20 - bounds.minY))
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
    private let shutterCenter = UIView(frame: CGRect(x: 8, y: 8, width: 64, height: 64))
    var onCancel: (() -> Void)?
    var onFlip: (() -> Void)?
    var onFlash: (() -> Void)?
    private let spinner = UIActivityIndicatorView(style: .large)
    private let hint = UILabel()
    private let bottomBar = UIView()
    private var busy = false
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
        NSLayoutConstraint.activate([
            shutterButton.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            shutterButton.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -32),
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

    override func layoutSubviews() {
        super.layoutSubviews()
        viewfinderFrame = CaptureCameraLayout.viewfinder(bounds: bounds, shutterTop: shutterButton.frame.minY)
        bottomBar.frame = CGRect(x: bounds.minX, y: viewfinderFrame.maxY,
                                 width: bounds.width, height: bounds.maxY - viewfinderFrame.maxY)
        cover?.frame = viewfinderFrame
        spinner.sizeToFit()
        spinner.center = CGPoint(x: viewfinderFrame.midX, y: viewfinderFrame.midY)
        let available = max(0, bounds.width - 32)
        let text = hint.sizeThatFits(CGSize(width: max(0, available - 24), height: bounds.height))
        let width = min(available, text.width + 24)
        let height = text.height + 8
        hint.frame = CGRect(x: bounds.midX - width / 2, y: viewfinderFrame.maxY - height - 12,
                            width: width, height: height)
        hint.layer.cornerRadius = height / 2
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
        flashButton.setImage(UIImage(systemName: symbol, withConfiguration: MediaControlStyle.symbolSize), for: .normal)
        flashButton.tintColor = flashMode == .on ? MediaControlStyle.accent : .white
    }

    func configureVideo(mode: CaptureMode) {
        self.mode = mode
        shutterButton.accessibilityLabel = mode == .videoOnly ? "开始录像" : "拍照"
        cancelButton.accessibilityLabel = "取消拍摄"
        hint.text = mode == .videoOnly ? "点击开始录像" : "轻触拍照，长按录像"
        hint.isHidden = false
        if mode == .photoAndVideo {
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
            hold.minimumPressDuration = 0.35
            shutterButton.addGestureRecognizer(hold)
            enableAccessibleRecording()
        }
        progress.path = UIBezierPath(arcCenter: CGPoint(x: 40, y: 40), radius: 40,
                                     startAngle: -.pi / 2, endAngle: .pi * 1.5, clockwise: true).cgPath
        progress.fillColor = UIColor.clear.cgColor
        progress.strokeColor = MediaControlStyle.accent.cgColor
        progress.lineCap = .round
        progress.lineWidth = 5
        progress.strokeEnd = 0
    }

    private func enableAccessibleRecording() {
        shutterButton.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "开始录像", target: self, selector: #selector(accessibleRecord))
        ]
    }

    func resetAfterRetake() {
        busy = false
        recording = false
        shutterCenter.transform = .identity
        progress.removeAllAnimations()
        progress.strokeEnd = 0
        shutterButton.isEnabled = false // Re-enabled once the original camera is running again.
        shutterButton.accessibilityLabel = mode == .videoOnly ? "开始录像" : "拍照"
        if mode == .photoAndVideo { enableAccessibleRecording() }
        hint.text = mode == .videoOnly ? "点击开始录像" : "轻触拍照，长按录像"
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

    func showRecordingNotice(_ text: String) {
        hint.text = text
        setNeedsLayout()
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    func recordingStarted(limit: TimeInterval) {
        recording = true
        flipButton.isEnabled = false
        flashButton.isEnabled = false
        shutterButton.accessibilityLabel = "停止录像"
        shutterButton.accessibilityCustomActions = nil
        hint.text = mode == .videoOnly ? "点击结束录像" : "松开结束录像"
        shutterCenter.transform = CGAffineTransform(scaleX: 0.5, y: 0.5)
        let animation = CABasicAnimation(keyPath: "strokeEnd")
        animation.fromValue = 0
        animation.toValue = 1
        animation.duration = limit
        progress.strokeEnd = 1
        progress.add(animation, forKey: "duration")
        setNeedsLayout()
    }

    func recordingFinished() {
        busy = true
        recording = false
        progress.removeAllAnimations()
        shutterButton.isEnabled = false
        hint.text = "正在准备视频…"
        spinner.startAnimating()
        setNeedsLayout()
    }

    func showCapturedImage(_ image: UIImage) {
        let imageView = UIImageView(image: image)
        layoutIfNeeded()
        imageView.frame = viewfinderFrame
        // Hold the last camera composition while encoding. The Flutter preview
        // then displays the full original; this does not crop the saved file.
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.backgroundColor = .black
        cover?.removeFromSuperview()
        insertSubview(imageView, at: 0)
        cover = imageView
        hint.text = "正在准备照片…"
        setNeedsLayout()
    }

    @objc private func shutter() {
        guard !busy else { return }
        if mode == .videoOnly || recording {
            if recording { onStop?() } else { onRecord?() }
            return
        }
        guard let action = onShutter else { return }
        busy = true
        shutterButton.isEnabled = false
        shutterButton.alpha = 0.55
        flipButton.isEnabled = false
        flashButton.isEnabled = false
        hint.text = "正在拍摄…"
        hint.isHidden = false
        setNeedsLayout()
        spinner.startAnimating()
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
