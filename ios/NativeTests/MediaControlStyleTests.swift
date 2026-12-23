import UIKit

@main
enum MediaControlStyleTests {
    static func rgb(_ color: UIColor?) -> [Int] {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        precondition(color?.getRed(&r, green: &g, blue: &b, alpha: &a) == true)
        return [r, g, b, a].map { Int(($0 * 255).rounded()) }
    }

    static func main() {
        let accent = [19, 189, 192, 255]
        let white = [255, 255, 255, 255]
        let confirm = UIButton(type: .system)
        MediaControlStyle.confirmation(confirm)
        precondition(rgb(confirm.backgroundColor) == accent)
        precondition(rgb(confirm.titleColor(for: .normal)) == white)

        let player = UIButton(type: .system)
        MediaControlStyle.icon(player, "pause", "暂停", active: true)
        precondition(rgb(player.tintColor) == accent)
        MediaControlStyle.icon(player, "play", "播放")
        precondition(rgb(player.tintColor) == white)

        let controls = CaptureCameraControls(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        controls.updateCapabilities(canSwitch: true, hasFlash: true, flashMode: .on)
        precondition(rgb(controls.flashButton.tintColor) == accent)
        controls.updateCapabilities(canSwitch: true, hasFlash: true, flashMode: .off)
        precondition(rgb(controls.flashButton.tintColor) == white)
        controls.configureVideo(mode: .videoOnly)
        let ring = controls.shutterButton.layer.sublayers?.compactMap { $0 as? CAShapeLayer }.first
        precondition(rgb(ring?.strokeColor.map { UIColor(cgColor: $0) }) == accent)
        // The simulator executable has no UIApplication to dispatch UIControl actions.
        func tap(_ view: CaptureCameraControls) {
            let action = view.shutterButton.actions(forTarget: view, forControlEvent: .touchUpInside)!.first!
            _ = view.perform(NSSelectorFromString(action))
        }
        var starts = 0
        controls.onRecord = { starts += 1 }
        tap(controls)
        precondition(starts == 1)
        for mode in [CaptureMode.videoOnly, .photoAndVideo, .photoOnly] {
            let fresh = CaptureCameraControls(frame: controls.frame)
            fresh.configureVideo(mode: mode, cameraSession: true)
            let hint = fresh.subviews.compactMap { $0 as? UILabel }.first!
            precondition(rgb(hint.backgroundColor) == [16, 20, 21, 179])
            precondition(rgb(hint.textColor) == white)
            precondition(rgb(fresh.cancelButton.backgroundColor) == [0, 0, 0, 102])
            fresh.layoutIfNeeded()
            precondition(fresh.viewfinderFrame.maxY - hint.frame.maxY == 12)
            for button in [fresh.flashButton, fresh.flipButton, fresh.cancelButton] {
                precondition(button.currentImage?.size == CGSize(width: 24, height: 24))
                precondition(button.accessibilityLabel?.isEmpty == false)
            }
            fresh.updateCapabilities(canSwitch: true, hasFlash: true, flashMode: .on)
            precondition(rgb(fresh.flashButton.tintColor) == accent)
            let hasHold = fresh.shutterButton.gestureRecognizers?.contains { $0 is UILongPressGestureRecognizer } == true
            precondition(hasHold == (mode != .photoOnly))
            var photos = 0
            fresh.onRecord = { preconditionFailure("short tap started recording") }
            fresh.onShutter = { photos += 1 }
            tap(fresh)
            precondition(photos == (mode == .videoOnly ? 0 : 1))
            if mode == .videoOnly {
                precondition(fresh.shutterButton.accessibilityLabel == "长按录像")
                precondition(hint.text == "长按录像，松开结束")
                fresh.updateCapabilities(canSwitch: true, hasFlash: false, flashMode: .off)
                fresh.recordingStarted(limit: 3)
                precondition(hint.text == "松开结束  00:00 / 00:03")
                precondition(fresh.flashButton.alpha == 0 && fresh.flipButton.alpha == 0)
                let rings = fresh.shutterButton.layer.sublayers!.compactMap { $0 as? CAShapeLayer }
                precondition(rings.count == 2 && rings.allSatisfy { $0.lineWidth == 5 })
                precondition(rgb(UIColor(cgColor: rings[0].strokeColor!)) == [69, 80, 78, 255])
                precondition(rgb(UIColor(cgColor: rings[1].strokeColor!)) == accent)
                // A release before AVFoundation starts must not reactivate the clock.
                fresh.recordingFinished()
                fresh.recordingClockStarted(limit: 3)
                precondition(rings[1].strokeEnd == 0)
                fresh.resetAfterRetake()
                precondition(fresh.shutterButton.accessibilityLabel == "长按录像")
                precondition(fresh.flashButton.alpha == 1 && fresh.flashButton.isHidden)
                precondition(fresh.flipButton.alpha == 1 && !fresh.flipButton.isHidden)
                precondition(rings[0].isHidden && fresh.shutterButton.layer.borderWidth == 2)
                fresh.showShortRecordingNotice(minimumMs: 0)
                precondition(hint.text == "录像时间过短，请重新录制")
                fresh.showShortRecordingNotice(minimumMs: 1005)
                precondition(hint.text == "录像至少需要1.005秒，请重新录制")
                fresh.recordingStarted(limit: 61)
                fresh.recordingClockStarted(limit: 61)
                precondition(hint.text == "松开结束  00:00 / 01:01")
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.25))
                precondition(hint.text == "松开结束  00:01 / 01:01")
                fresh.recordingFinished()
                fresh.resetAfterRetake()
                fresh.showShortRecordingNotice(minimumMs: 1000)
                precondition(hint.text == "录像至少需要1秒，请重新录制")
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 2.7))
                precondition(hint.text == "长按录像")
            }
        }
        controls.recordingStarted(limit: 3)
        precondition(!controls.flashButton.isEnabled && !controls.flipButton.isEnabled)
        precondition(controls.subviews.compactMap { $0 as? UILabel }.first?.text == "点击结束录像")
        precondition(controls.flashButton.alpha == 1 && controls.flipButton.alpha == 1)
        print("iOS camera and playback accent checks passed")
    }
}
