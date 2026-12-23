import AVFoundation
import Flutter
import Photos
import UIKit
import UniformTypeIdentifiers

/// One ordinary-photo camera operation per engine. UIKit/session state belongs
/// to main; JPEG encoding and all file operations run on a serial worker.
final class PhotoCaptureCoordinator: NSObject, UIImagePickerControllerDelegate,
                                     UINavigationControllerDelegate, UIAdaptivePresentationControllerDelegate {
    private enum Phase { case preparing, camera, capturing, processing, album, finishing }
    private final class Session {
        let saveToAlbum: Bool
        let result: FlutterResult
        var phase = Phase.preparing
        let mode: CaptureMode
        let durationMs: Int64
        let moviePath: String?
        var reviewLabel: String?
        var minimumDurationMs: Int64 = 0
        var captureHD = false
        var cameraSession = false
        var retake = false
        var videoCamera: VideoCaptureController?
        var movieOutput: CapturePhotoFile?
        var recordingReceipt: (cover: CapturePhotoFile.Receipt, movie: CapturePhotoFile.Receipt)?
        var export: AVAssetExportSession?
        var output: CapturePhotoFile?
        var picker: CaptureCameraController?
        weak var origin: UIViewController?
        weak var scene: UIWindowScene?
        var activationWait: CaptureActivationWait?
        var captureTimeout: DispatchWorkItem?
        init(mode: CaptureMode, durationMs: Int64, moviePath: String?, saveToAlbum: Bool, result: @escaping FlutterResult) {
            self.mode = mode; self.durationMs = durationMs; self.moviePath = moviePath
            self.saveToAlbum = saveToAlbum; self.result = result
        }
    }
    private let presenter: () -> UIViewController?
    private let worker = DispatchQueue(label: "live_photo_kit.camera", qos: .userInitiated)
    private var session: Session?
    private var handoff: (path: String, cover: UIView)?
    private var disposed = false
    private(set) var lastRecording: (cover: CapturePhotoFile.Receipt, movie: CapturePhotoFile.Receipt)?
    var isCapturing: Bool { session != nil }

    init(presenter: @escaping () -> UIViewController?) { self.presenter = presenter }

    func capture(arguments: [String: Any], result: @escaping FlutterResult) {
        guard !disposed else { result(error("unavailable", "相机插件已关闭。")); return }
        guard session == nil else { result(error("busy", "请先完成当前拍摄。")); return }
        guard let path = arguments["destinationPath"] as? String,
              let saveToAlbum = arguments["saveToAlbum"] as? Bool else {
            result(error("invalid_arguments", "缺少拍摄目标或保存相册选项。")); return
        }
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            result(error("unsupported", "当前设备没有可用相机。")); return
        }
        guard let usage = Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") as? String,
              !usage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            result(error("unsupported", "宿主未配置 NSCameraUsageDescription。")); return
        }
        guard let host = presenter(), host.viewIfLoaded?.window != nil,
              host.presentedViewController == nil, !host.isBeingDismissed else {
            result(error("busy", "当前页面暂时无法打开相机。")); return
        }
        guard let mode = CaptureMode(rawValue: arguments["captureMode"] as? String ?? "photoOnly") else {
            result(error("invalid_arguments", "拍摄模式无效。")); return
        }
        let durationMs = (arguments["maxRecordingDurationMs"] as? NSNumber)?.int64Value ?? 60000
        let moviePath = arguments["videoDestinationPath"] as? String
        if mode != .photoOnly {
            guard durationMs > 0, let target = moviePath, URL(fileURLWithPath: target) == URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("mp4") else {
                result(error("invalid_arguments", "录像时长或目标文件无效。")); return
            }
            if mode == .videoOnly && !VideoCaptureController.hasMicrophoneUsageDescription {
                result(error("unsupported", "宿主未配置 NSMicrophoneUsageDescription。")); return
            }
        }
        let cameraSession = arguments["cameraSession"] as? Bool == true
        let current = Session(mode: mode, durationMs: durationMs, moviePath: moviePath,
                              saveToAlbum: saveToAlbum && !cameraSession, result: result)
        current.origin = host
        current.scene = host.viewIfLoaded?.window?.windowScene
        current.cameraSession = cameraSession
        current.retake = cameraSession && arguments["retake"] as? Bool == true
        let minimum = (arguments["minRecordingDurationMs"] as? NSNumber)?.int64Value ?? 0
        guard minimum >= 0, minimum < durationMs else { result(error("invalid_arguments", "最短录像时长无效。")); return }
        current.minimumDurationMs = minimum
        current.captureHD = !cameraSession && arguments["capturePreset"] as? String == "hd1280x720"
        if arguments["reviewVideo"] as? Bool == true {
            current.reviewLabel = arguments["confirmText"] as? String ?? "完成"
        }
        lastRecording = nil
        session = current
        worker.async {
            do {
                let output = try CapturePhotoFile(path: path)
                DispatchQueue.main.async {
                    guard self.session === current, current.phase == .preparing, !self.disposed else {
                        self.worker.async { output.discard() }; return
                    }
                    current.output = output
                    self.authorizeCamera(current)
                }
            } catch {
                DispatchQueue.main.async {
                    self.finish(current, value: self.error("storage_failed", "无法创建拍摄草稿：\(error.localizedDescription)"))
                }
            }
        }
    }

    func releaseCameraCover(path: String) {
        guard let handoff, handoff.path == path else { return }
        self.handoff = nil
        handoff.cover.removeFromSuperview()
    }

    // The native controller must dismiss before delivering the result to Flutter.
    // Keep the still in the same viewfinder until Dart renders its first frame.
    private func retainCover(_ current: Session) {
        guard let camera = current.videoCamera, let path = current.output?.path,
              let window = camera.view.window, let image = camera.controls.detachedCover() else { return }
        handoff?.cover.removeFromSuperview()
        let screen = UIView(frame: window.bounds)
        screen.backgroundColor = .black
        screen.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        image.frame = camera.controls.convert(camera.controls.viewfinderFrame, to: window)
        screen.addSubview(image)
        window.addSubview(screen)
        handoff = (path, screen)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak screen] in
            guard self?.handoff?.cover === screen else { return }
            self?.releaseCameraCover(path: path)
        }
    }

    func dispose() {
        handoff?.cover.removeFromSuperview()
        handoff = nil
        disposed = true
        lastRecording = nil
        if let current = session {
            // A successful result may already be waiting for its final main
            // callback. Detachment still owns it until that callback is sent.
            let output = current.output
            let movie = current.movieOutput
            worker.async { output?.discard(); movie?.discard() }
            finish(current, value: error("unavailable", "相机插件已关闭。"), animated: false)
        }
    }

    private func authorizeCamera(_ current: Session) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: authorizeMicrophone(current)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    guard self.session === current, current.phase == .preparing, !self.disposed else { return }
                    if granted { self.authorizeMicrophone(current) }
                    else { self.finish(current, value: self.error("permission_denied", "相机权限未授予，请在系统设置中允许相机访问。")) }
                }
            }
        default: finish(current, value: error("permission_denied", "相机权限未授予，请在系统设置中允许相机访问。"))
        }
    }

    private func authorizeMicrophone(_ current: Session) {
        guard current.mode == .videoOnly else { presentCamera(current); return }
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async {
                guard self.session === current, current.phase == .preparing, !self.disposed else { return }
                if granted { self.presentCamera(current) }
                else { self.finish(current, value: self.error("permission_denied", "录像需要麦克风权限，请在系统设置中允许访问。")) }
            }
        }
    }

    private func presentCamera(_ current: Session) {
        guard session === current, current.phase == .preparing, !disposed else { return }
        // AVFoundation can confirm access before the system permission sheet
        // has finished dismissing. Wait only for the scene that started capture.
        if let scene = current.scene, scene.activationState == .foregroundInactive {
            current.activationWait = CaptureActivationWait(
                scene: scene, activation: UIScene.didActivateNotification,
                interruptions: [UIScene.didEnterBackgroundNotification, UIScene.didDisconnectNotification]
            ) { [weak self, weak current] active in
                guard let self, let current, self.session === current,
                      current.phase == .preparing, !self.disposed else { return }
                current.activationWait = nil
                if active { self.showCamera(current) }
                else { self.finish(current, value: self.error("busy", "当前页面暂时无法打开相机。")) }
            }
            return
        }
        showCamera(current)
    }

    private func showCamera(_ current: Session) {
        guard let scene = current.scene, scene.activationState == .foregroundActive,
              let host = presenter(), host === current.origin, host.viewIfLoaded?.window?.windowScene === scene,
              host.presentedViewController == nil, !host.isBeingDismissed else {
            finish(current, value: error("busy", "当前页面暂时无法打开相机。")); return
        }
        if current.mode != .photoOnly || current.cameraSession {
            let controller = VideoCaptureController(mode: current.mode, durationMs: current.durationMs, minimumDurationMs: current.minimumDurationMs,
                                                   captureHD: current.captureHD, reviewLabel: current.reviewLabel, cameraSession: current.cameraSession)
            current.videoCamera = controller
            current.phase = .camera
            controller.onCancel = { [weak self, weak current] in
                guard let self = self, let current = current else { return }
                self.finish(current, value: nil)
            }
            controller.onFailure = { [weak self, weak current] message in
                guard let self = self, let current = current, current.phase == .camera else { return }
                self.finish(current, value: self.error("capture_failed", message))
            }
            controller.onImage = { [weak self, weak current, weak controller] image in
                guard let self = self, let current = current, current.phase == .camera else { return }
                controller?.controls.showCapturedImage(image)
                self.processImage(image, current: current)
            }
            controller.onMovie = { [weak self, weak current] url in
                guard let self = self, let current = current, current.phase == .camera else {
                    try? FileManager.default.removeItem(at: url); return
                }
                self.processMovie(url, current: current)
            }
            host.present(controller, animated: !current.retake)
            return
        }
        let picker = CaptureCameraController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.cameraCaptureMode = .photo
        picker.allowsEditing = false
        // The documented custom-overlay capture path delivers the image to the
        // delegate directly, without UIKit's Retake / Use Photo review screen.
        picker.showsCameraControls = false
        picker.installControls()
        picker.controls.onShutter = { [weak self, weak current, weak picker] in
            guard let self = self, let current = current, let picker = picker,
                  self.session === current, current.phase == .camera, !self.disposed else { return }
            current.phase = .capturing
            let timeout = DispatchWorkItem { [weak self, weak current] in
                guard let self = self, let current = current,
                      self.session === current, current.phase == .capturing else { return }
                self.finish(current, value: self.error("capture_failed", "拍摄超时，请重新打开相机后重试。"))
            }
            current.captureTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)
            picker.takePicture()
        }
        picker.controls.onCancel = { [weak self, weak current] in
            guard let self = self, let current = current,
                  self.session === current else { return }
            self.finish(current, value: nil)
        }
        picker.modalPresentationStyle = .fullScreen
        picker.delegate = self
        picker.onDismissed = { [weak self, weak current] in
            guard let self = self, let current = current,
                  [.camera, .capturing, .processing].contains(current.phase) else { return }
            self.finish(current, value: nil)
        }
        current.picker = picker
        current.phase = .camera
        host.present(picker, animated: true)
        picker.presentationController?.delegate = self
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        guard let current = session, current.picker === picker,
              [.camera, .capturing].contains(current.phase) else { return }
        finish(current, value: nil)
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard let current = session, current.picker === presentationController.presentedViewController,
              [.camera, .capturing, .processing].contains(current.phase) else { return }
        finish(current, value: nil)
    }

    func imagePickerController(_ picker: UIImagePickerController,
                               didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        guard let current = session, current.picker === picker,
              current.phase == .capturing else { return }
        current.captureTimeout?.cancel()
        current.captureTimeout = nil
        guard let image = info[.originalImage] as? UIImage else {
            finish(current, value: error("capture_failed", "相机未返回有效照片。")); return
        }
        if current.captureHD, let camera = current.picker {
            camera.reviewPhoto(image, retake: { [weak current, weak camera] in
                current?.phase = .camera
                camera?.controls.resumePhotoCapture()
            }) { [weak self, weak current] in
                guard let self = self, let current = current, self.session === current, current.phase == .capturing else { return }
                current.picker?.controls.showCapturedImage(image)
                self.processImage(image, current: current)
            }
        } else {
            current.picker?.controls.showCapturedImage(image)
            processImage(image, current: current)
        }
    }

    private func processImage(_ image: UIImage, current: Session) {
        guard let output = current.output else { finish(current, value: error("capture_failed", "缺少照片目标。")); return }
        current.phase = .processing
        // Keep the captured frame visible while the serial worker encodes it.
        // Do not show a blank caller/loading page during full-resolution work.
        worker.async {
            do {
                let encoded = try autoreleasepool { try Self.encode(image, captureHD: current.captureHD) }
                try output.write(encoded.data)
                let value: [String: Any] = ["path": output.path, "mimeType": "image/jpeg",
                    "width": encoded.width, "height": encoded.height,
                    "bytes": encoded.data.count, "albumSaved": false]
                DispatchQueue.main.async {
                    guard self.session === current, current.phase == .processing, !self.disposed else { return }
                    self.deliver(current, data: encoded.data, value: value)
                }
            } catch {
                DispatchQueue.main.async {
                    self.finish(current, value: self.error("capture_failed", "拍摄图片处理失败：\(error.localizedDescription)"))
                }
            }
        }
    }

    private func processMovie(_ source: URL, current: Session) {
        current.phase = .processing
        let converted = FileManager.default.temporaryDirectory.appendingPathComponent("live-photo-export-\(UUID()).mp4")
        guard let path = current.moviePath, let cover = current.output,
              let exporter = try? StandaloneVideo.mp4Export(source: source, target: converted, limitMs: current.durationMs) else {
            try? FileManager.default.removeItem(at: source)
            finish(current, value: error("capture_failed", "无法封装所录视频。")); return
        }
        current.export = exporter
        exporter.exportAsynchronously {
            self.worker.async {
                defer {
                    try? FileManager.default.removeItem(at: source)
                    try? FileManager.default.removeItem(at: converted)
                }
                do {
                    guard exporter.status == .completed else {
                        throw exporter.error ?? StandaloneVideo.failure("视频封装失败。")
                    }
                    let asset = AVURLAsset(url: converted)
                    let poster = try StandaloneVideo.poster(for: asset)
                    var value = StandaloneVideo.metadata(asset)
                    guard let duration = value["durationMs"] as? Int, duration > 0, duration <= current.durationMs,
                          value["hasAudio"] as? Bool == true else { throw StandaloneVideo.failure("录制文件时长或音视频轨道无效。") }
                    let output = try CapturePhotoFile(path: path, isMovie: true)
                    do {
                        let bytes = try output.copyMovie(from: converted)
                        try cover.write(poster)
                        let receipt = (try cover.receipt(), try output.receipt())
                        value["codec"] = value.removeValue(forKey: "videoCodec")
                        value["path"] = path
                        value["mimeType"] = "video/mp4"
                        if current.reviewLabel != nil { value["videoReviewed"] = true }
                        value["bytes"] = bytes
                        value["albumSaved"] = false
                        let result = value
                        DispatchQueue.main.async {
                            guard self.session === current, current.phase == .processing, !self.disposed else {
                                self.worker.async { output.discard() }; return
                            }
                            current.movieOutput = output
                            current.recordingReceipt = receipt
                            self.deliver(current, data: nil, value: result)
                        }
                    } catch { output.discard(); throw error }
                } catch {
                    DispatchQueue.main.async { self.finish(current, value: self.error("capture_failed", error.localizedDescription)) }
                }
            }
        }
    }

    private func deliver(_ current: Session, data: Data?, value: [String: Any]) {
        current.picker?.onDismissed = nil
        if current.cameraSession && data != nil { retainCover(current) }
        current.videoCamera?.close()
        let camera: UIViewController? = current.videoCamera ?? (current.picker as UIViewController?)
        let complete = {
            guard self.session === current, current.phase == .processing, !self.disposed else { return }
            current.picker = nil
            current.videoCamera = nil
            if current.saveToAlbum { self.saveToAlbum(current, data: data, value: value) }
            else { self.finish(current, value: value, keep: true) }
        }
        if let camera = camera, camera.presentingViewController != nil { camera.dismiss(animated: false, completion: complete) }
        else { complete() }
    }

    private func saveToAlbum(_ current: Session, data: Data?, value: [String: Any]) {
        current.phase = .album
        guard let usage = Bundle.main.object(forInfoDictionaryKey: "NSPhotoLibraryAddUsageDescription") as? String,
              !usage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            albumFinished(current, value: value, warning: "拍摄文件已保留为草稿；宿主未配置 NSPhotoLibraryAddUsageDescription，未保存到相册。")
            return
        }
        func accept(_ status: PHAuthorizationStatus) {
            DispatchQueue.main.async {
                guard self.session === current, current.phase == .album, !self.disposed else { return }
                guard status == .authorized || status == .limited else {
                    self.albumFinished(current, value: value, warning: "拍摄文件已保留为草稿；相册添加权限未授予，未保存到相册。")
                    return
                }
                PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCreationRequest.forAsset()
                    let options = PHAssetResourceCreationOptions()
                    if let data = data {
                        options.uniformTypeIdentifier = UTType.jpeg.identifier
                        request.addResource(with: .photo, data: data, options: options)
                    } else if let path = current.movieOutput?.path {
                        options.uniformTypeIdentifier = UTType.mpeg4Movie.identifier
                        request.addResource(with: .video, fileURL: URL(fileURLWithPath: path), options: options)
                    }
                } completionHandler: { success, failure in
                    DispatchQueue.main.async {
                        self.albumFinished(current, value: value,
                            warning: success ? nil : "拍摄文件已保留为草稿；保存相册失败：\(failure?.localizedDescription ?? "系统未完成保存")")
                    }
                }
            }
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined { PHPhotoLibrary.requestAuthorization(for: .addOnly, handler: accept) }
        else { accept(status) }
    }

    private func albumFinished(_ current: Session, value: [String: Any], warning: String?) {
        guard session === current, current.phase == .album, !disposed else { return }
        var value = value
        value["albumSaved"] = warning == nil
        if let warning = warning { value["albumSaveError"] = warning }
        finish(current, value: value, keep: true)
    }

    private func finish(_ current: Session, value: Any?, keep: Bool = false, animated: Bool = true) {
        guard session === current, current.phase != .finishing else { return }
        current.phase = .finishing
        current.activationWait?.cancel()
        current.activationWait = nil
        current.videoCamera?.close()
        current.export?.cancelExport()
        current.export = nil
        current.captureTimeout?.cancel()
        current.captureTimeout = nil
        let complete = {
            self.worker.async {
                if !keep { current.output?.discard(); current.movieOutput?.discard() }
                DispatchQueue.main.async {
                    guard self.session === current else { return }
                    self.lastRecording = keep && !self.disposed ? current.recordingReceipt : nil
                    self.session = nil
                    current.result(self.disposed ? self.error("unavailable", "相机插件已关闭。") : value)
                }
            }
        }
        current.picker?.onDismissed = nil
        if let picker = current.videoCamera ?? (current.picker as UIViewController?), picker.presentingViewController != nil {
            if animated {
                picker.dismiss(animated: true, completion: complete)
            } else {
                // Engine detachment may arrive during an existing dismissal;
                // cleanup must not depend on a second UIKit completion firing.
                picker.dismiss(animated: false)
                complete()
            }
        } else { complete() }
    }

    private static func encode(_ image: UIImage, captureHD: Bool) throws -> (data: Data, width: Int, height: Int) {
        guard let cgImage = image.cgImage else {
            throw NSError(domain: "live_photo_kit.capture", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "相机图片无法解码。"])
        }
        if captureHD {
            let portrait = image.size.height >= image.size.width
            let target = portrait ? CGSize(width: 720, height: 1280) : CGSize(width: 1280, height: 720)
            let scale = max(target.width / image.size.width, target.height / image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let upright = UIGraphicsImageRenderer(size: target, format: format).image { _ in
                image.draw(in: CGRect(x: (target.width-size.width)/2, y: (target.height-size.height)/2,
                                      width: size.width, height: size.height))
            }
            guard let bytes = upright.jpegData(compressionQuality: 1), !bytes.isEmpty else {
                throw StandaloneVideo.failure("无法编码拍摄图片。")
            }
            return (bytes, Int(target.width), Int(target.height))
        }
        // Upright camera images need no second full-resolution rendering buffer.
        if image.imageOrientation == .up, let data = image.jpegData(compressionQuality: 0.95), !data.isEmpty {
            return (data, cgImage.width, cgImage.height)
        }
        let rotated = [UIImage.Orientation.left, .right, .leftMirrored, .rightMirrored].contains(image.imageOrientation)
        let width = rotated ? cgImage.height : cgImage.width
        let height = rotated ? cgImage.width : cgImage.height
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1; format.opaque = true
        let size = CGSize(width: CGFloat(width), height: CGFloat(height))
        let normalized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let data = normalized.jpegData(compressionQuality: 0.95), !data.isEmpty else {
            throw NSError(domain: "live_photo_kit.capture", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "无法编码拍摄图片。"])
        }
        return (data, width, height)
    }

    private func error(_ code: String, _ message: String) -> FlutterError {
        FlutterError(code: code, message: message, details: nil)
    }
}

/// Also settles a capture if its host dismisses the camera outside its delegate.
private final class CaptureCameraController: UIImagePickerController {
    var onDismissed: (() -> Void)?
    let controls = CaptureCameraControls(frame: .zero)

    func installControls() {
        view.clipsToBounds = true
        controls.frame = view.bounds
        cameraOverlayView = controls
        controls.onFlip = { [weak self] in
            guard let self = self else { return }
            let next: CameraDevice = self.cameraDevice == .rear ? .front : .rear
            guard Self.isCameraDeviceAvailable(next) else { return }
            self.cameraDevice = next
            if Self.isFlashAvailable(for: next) { self.cameraFlashMode = .auto }
            self.refreshControls()
        }
        controls.onFlash = { [weak self] in
            guard let self = self, Self.isFlashAvailable(for: self.cameraDevice) else { return }
            switch self.cameraFlashMode {
            case .auto: self.cameraFlashMode = .on
            case .on: self.cameraFlashMode = .off
            default: self.cameraFlashMode = .auto
            }
            self.refreshControls()
        }
        refreshControls()
    }

    func reviewPhoto(_ image: UIImage, retake: @escaping () -> Void, confirm: @escaping () -> Void) {
        let panel = UIView(frame: controls.bounds)
        panel.backgroundColor = .black
        panel.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let picture = UIImageView(image: image)
        picture.contentMode = .scaleAspectFill
        picture.clipsToBounds = true
        let buttons = UIStackView()
        buttons.axis = .horizontal
        buttons.distribution = .equalSpacing
        for (label, action, primary) in [("重拍", retake, false), ("使用照片", confirm, true)] {
            let button = UIButton(type: .system)
            button.setTitle(label, for: .normal)
            if primary {
                MediaControlStyle.confirmation(button)
                button.widthAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true
            } else {
                button.setTitleColor(.white, for: .normal)
            }
            button.addAction(UIAction { [weak panel] _ in
                panel?.removeFromSuperview()
                action()
            }, for: .touchUpInside)
            buttons.addArrangedSubview(button)
        }
        // The photo being confirmed uses the same centered 9:16 framing as the saved still.
        for child in [picture, buttons] { child.translatesAutoresizingMaskIntoConstraints = false; panel.addSubview(child) }
        controls.addSubview(panel)
        let fit = picture.widthAnchor.constraint(equalTo: panel.widthAnchor)
        fit.priority = .defaultHigh
        let portrait = image.size.height >= image.size.width
        NSLayoutConstraint.activate([fit, picture.widthAnchor.constraint(lessThanOrEqualTo: panel.widthAnchor),
            picture.heightAnchor.constraint(equalTo: picture.widthAnchor, multiplier: portrait ? 16.0/9 : 9.0/16),
            picture.centerXAnchor.constraint(equalTo: panel.centerXAnchor),
            picture.topAnchor.constraint(equalTo: panel.safeAreaLayoutGuide.topAnchor),
            picture.bottomAnchor.constraint(lessThanOrEqualTo: buttons.topAnchor, constant: -8),
            buttons.leadingAnchor.constraint(equalTo: panel.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            buttons.trailingAnchor.constraint(equalTo: panel.safeAreaLayoutGuide.trailingAnchor, constant: -24),
            buttons.bottomAnchor.constraint(equalTo: panel.safeAreaLayoutGuide.bottomAnchor, constant: -16),
            buttons.heightAnchor.constraint(equalToConstant: 48)])
    }

    private func refreshControls() {
        controls.updateCapabilities(canSwitch: Self.isCameraDeviceAvailable(.front) && Self.isCameraDeviceAvailable(.rear),
            hasFlash: Self.isFlashAvailable(for: cameraDevice), flashMode: cameraFlashMode)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        controls.frame = view.bounds
        controls.setNeedsLayout()
        controls.layoutIfNeeded()
        let transform = CaptureCameraLayout.previewTransform(bounds: view.bounds, viewfinder: controls.viewfinderFrame)
        if cameraViewTransform != transform { cameraViewTransform = transform }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if presentingViewController == nil { onDismissed?() }
    }
}
