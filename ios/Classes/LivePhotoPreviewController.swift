import AVFoundation
import Photos
import PhotosUI
import UIKit

final class LivePhotoPreviewController: UIViewController, PHLivePhotoViewDelegate {
    private var snapshot: MediaPreviewSnapshot?
    private let playOnce: Bool
    private var completion: ((Bool, String?) -> Void)?
    private let livePhotoView = PHLivePhotoView()
    private let statusLabel = UILabel()
    private let playButton = UIButton(type: .system)
    private let soundButton = UIButton(type: .system)
    private var requestID: PHLivePhotoRequestID = PHLivePhotoRequestIDInvalid
    private var timeout: DispatchWorkItem?
    private var played = false
    private var isPlaying = false
    private var ready = false
    private var closing = false
    private var appeared = false
    private var resumeOnActive = false
    private var automaticPlaybackStarted = false
    private var failure: String?
    private var audioConfigured = false
    private var interruptionActive = false
    private var previousAudio: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?

    init(snapshot: MediaPreviewSnapshot, playOnce: Bool = false, completion: @escaping (Bool, String?) -> Void) {
        self.snapshot = snapshot
        self.playOnce = playOnce
        self.completion = completion
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override var prefersStatusBarHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        livePhotoView.contentMode = .scaleAspectFit
        livePhotoView.delegate = self
        livePhotoView.isMuted = false
        livePhotoView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(livePhotoView)

        let close = UIButton(type: .system)
        MediaControlStyle.icon(close, "chevron.backward", "关闭")
        close.addTarget(self, action: #selector(closePreview), for: .touchUpInside)
        MediaControlStyle.icon(playButton, "play", "播放")
        playButton.isEnabled = false
        playButton.addTarget(self, action: #selector(togglePlayback), for: .touchUpInside)
        updateSoundButton()
        soundButton.addTarget(self, action: #selector(toggleSound), for: .touchUpInside)
        let controls = UIStackView(arrangedSubviews: [close, UIView(), soundButton, playButton])
        controls.axis = .horizontal
        controls.spacing = 8
        for button in [close, playButton, soundButton] {
            button.widthAnchor.constraint(equalToConstant: 48).isActive = true
            button.heightAnchor.constraint(equalToConstant: 48).isActive = true
        }
        controls.tintColor = .white
        controls.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controls)
        statusLabel.textColor = UIColor(white: 0.8, alpha: 1)
        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.adjustsFontForContentSizeCategory = true
        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .center
        statusLabel.text = "正在载入实况…"
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            controls.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            controls.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            controls.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            controls.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            statusLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            statusLabel.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            statusLabel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -20),
            livePhotoView.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 8),
            livePhotoView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            livePhotoView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            livePhotoView.bottomAnchor.constraint(equalTo: statusLabel.topAnchor, constant: -12)
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(suspendPlayback), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(resumePlayback), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(suspendPlayback), name: UIScene.willDeactivateNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(resumePlayback), name: UIScene.didActivateNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(audioInterrupted(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(audioRouteChanged(_:)), name: AVAudioSession.routeChangeNotification, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        appeared = true
        if requestID == PHLivePhotoRequestIDInvalid && !ready && failure == nil { loadLivePhoto() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        appeared = false
        stopPlayback()
        restoreAudio()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { finish() }
    }

    private func loadLivePhoto() {
        guard let snapshot = snapshot else { fail("原始实况缓存已释放，请重新打开预览。"); return }
        let scale = view.window?.screen.scale ?? UIScreen.main.scale
        let size = CGSize(width: view.bounds.width * scale, height: view.bounds.height * scale)
        requestID = PHLivePhoto.request(withResourceFileURLs: snapshot.resourceURLs,
            placeholderImage: nil, targetSize: size, contentMode: .aspectFit) { [weak self, snapshot] livePhoto, info in
                // Retain the snapshot through any late/cancelled callback, even
                // when the controller has already dismissed and released it.
                DispatchQueue.main.async {
                    withExtendedLifetime(snapshot) {
                        guard let self = self, !self.closing, !self.ready, self.failure == nil else { return }
                        if (info[PHLivePhotoInfoCancelledKey] as? Bool) == true {
                            self.fail("实况加载已取消，请重新打开预览。"); return
                        }
                        if let error = info[PHLivePhotoInfoErrorKey] as? Error {
                            self.fail("实况加载失败：\(error.localizedDescription)"); return
                        }
                        // A degraded result is not enough for dynamic playback.
                        if (info[PHLivePhotoInfoIsDegradedKey] as? Bool) == true { return }
                        guard let livePhoto = livePhoto else {
                            self.fail("系统未能从已读取的原始资源构建完整实况内容，请重新读取后重试。"); return
                        }
                        self.timeout?.cancel()
                        self.livePhotoView.livePhoto = livePhoto
                        self.ready = true
                        self.playButton.isEnabled = true
                        self.statusLabel.text = "实况已就绪"
                        if self.appeared && UIApplication.shared.applicationState == .active { self.startPlayback(automatic: true) }
                        else { self.resumeOnActive = true }
                    }
                }
            }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self, !self.ready, !self.closing else { return }
            self.fail("实况加载超时，请重新读取原始资源后重试。")
        }
        self.timeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: timeout)
    }

    private func startPlayback(automatic: Bool = false) {
        guard ready, appeared, !closing, !interruptionActive, UIApplication.shared.applicationState == .active else { return }
        // PHLivePhotoView.full already ends after one pass. Do not restart an
        // automatic preview after completion, a duplicate load callback, or an
        // interruption; an explicit play button/gesture can still replay it.
        if automatic && playOnce && automaticPlaybackStarted { return }
        if automatic { automaticPlaybackStarted = true }
        configureAudio()
        livePhotoView.startPlayback(with: .full)
    }

    private func stopPlayback() {
        livePhotoView.stopPlayback()
        isPlaying = false
        MediaControlStyle.icon(playButton, "play", "播放")
    }

    @objc private func togglePlayback() {
        if isPlaying {
            resumeOnActive = false
            stopPlayback()
            restoreAudio()
            statusLabel.text = "已暂停，轻点可重播"
        } else { startPlayback() }
    }

    @objc private func toggleSound() {
        livePhotoView.isMuted.toggle()
        updateSoundButton()
    }

    private func updateSoundButton() {
        MediaControlStyle.icon(soundButton, livePhotoView.isMuted ? "speaker.slash" : "speaker.wave.2",
                               livePhotoView.isMuted ? "开启声音" : "静音", active: !livePhotoView.isMuted)
    }

    @objc private func suspendPlayback() {
        // UIApplication and UIScene may both notify for the same transition.
        resumeOnActive = resumeOnActive || isPlaying || (!ready && failure == nil)
        stopPlayback()
        restoreAudio()
        if ready {
            statusLabel.text = playOnce ? "已暂停，轻点可重播" : "已暂停，返回后继续播放"
        }
    }

    @objc private func resumePlayback() {
        guard resumeOnActive, !closing, !interruptionActive,
              UIApplication.shared.applicationState == .active else { return }
        resumeOnActive = false
        startPlayback(automatic: true)
    }

    @objc private func audioInterrupted(_ notification: Notification) {
        guard let value = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: value) else { return }
        if type == .began {
            interruptionActive = true
            suspendPlayback()
        }
        else {
            interruptionActive = false
            let raw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            if AVAudioSession.InterruptionOptions(rawValue: raw).contains(.shouldResume) { resumePlayback() }
            else { resumeOnActive = false }
        }
    }

    @objc private func audioRouteChanged(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
        resumeOnActive = false
        stopPlayback()
        restoreAudio()
        statusLabel.text = "音频设备已断开，点播放继续"
    }

    private func configureAudio() {
        guard !audioConfigured else { return }
        let session = AVAudioSession.sharedInstance()
        previousAudio = (session.category, session.mode, session.categoryOptions)
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
            audioConfigured = true
        } catch {
            statusLabel.text = "声音会话不可用：\(error.localizedDescription)"
            restoreAudio()
        }
    }

    private func restoreAudio() {
        guard previousAudio != nil || audioConfigured else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        if let previous = previousAudio {
            try? session.setCategory(previous.0, mode: previous.1, options: previous.2)
        }
        previousAudio = nil
        audioConfigured = false
    }

    func livePhotoView(_ livePhotoView: PHLivePhotoView, canBeginPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) -> Bool {
        ready && appeared && !closing && !interruptionActive && UIApplication.shared.applicationState == .active
    }

    func livePhotoView(_ livePhotoView: PHLivePhotoView, willBeginPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
        guard playbackStyle == .full, ready, !closing else { return }
        configureAudio()
        played = true
        isPlaying = true
        MediaControlStyle.icon(playButton, "pause", "暂停", active: true)
        statusLabel.text = "实况播放中"
    }

    func livePhotoView(_ livePhotoView: PHLivePhotoView, didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
        isPlaying = false
        if playOnce { resumeOnActive = false }
        MediaControlStyle.icon(playButton, "play", "播放")
        if ready && !closing { statusLabel.text = "播放已结束" }
        restoreAudio()
    }

    private func fail(_ message: String) {
        guard failure == nil else { return }
        timeout?.cancel()
        failure = message
        cancelLoad()
        livePhotoView.livePhoto = nil
        snapshot = nil
        ready = false
        playButton.isEnabled = false
        statusLabel.text = message
    }

    @objc private func closePreview() {
        guard !closing else { return }
        closing = true
        timeout?.cancel()
        cancelLoad()
        stopPlayback()
        restoreAudio()
        dismiss(animated: true) { self.finish() }
    }

    func cancelForPluginDetach() {
        finish()
        dismiss(animated: false)
    }

    private func finish() {
        closing = true
        appeared = false
        stopPlayback()
        restoreAudio()
        timeout?.cancel()
        cancelLoad()
        livePhotoView.livePhoto = nil
        snapshot = nil
        NotificationCenter.default.removeObserver(self)
        let callback = completion
        completion = nil
        callback?(played, failure)
    }

    private func cancelLoad() {
        guard requestID != PHLivePhotoRequestIDInvalid else { return }
        let id = requestID
        requestID = PHLivePhotoRequestIDInvalid
        PHLivePhoto.cancelRequest(withRequestID: id)
    }

    deinit {
        if requestID != PHLivePhotoRequestIDInvalid { PHLivePhoto.cancelRequest(withRequestID: requestID) }
        timeout?.cancel()
        NotificationCenter.default.removeObserver(self)
    }
}
