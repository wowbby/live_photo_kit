import UIKit

@main
enum MediaControlStyleTests {
    static func rgb(_ color: UIColor?) -> [Int] {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        precondition(color?.getRed(&r, green: &g, blue: &b, alpha: &a) == true)
        return [r, g, b, a].map { Int(($0 * 255).rounded()) }
    }

    static func main() {
        let green = [2, 193, 96, 255]
        let white = [255, 255, 255, 255]
        let confirm = UIButton(type: .system)
        MediaControlStyle.confirmation(confirm)
        precondition(rgb(confirm.backgroundColor) == green)
        precondition(rgb(confirm.titleColor(for: .normal)) == white)

        let player = UIButton(type: .system)
        MediaControlStyle.icon(player, "pause", "暂停", active: true)
        precondition(rgb(player.tintColor) == green)
        MediaControlStyle.icon(player, "play", "播放")
        precondition(rgb(player.tintColor) == white)

        let controls = CaptureCameraControls(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        controls.updateCapabilities(canSwitch: true, hasFlash: true, flashMode: .on)
        precondition(rgb(controls.flashButton.tintColor) == green)
        controls.updateCapabilities(canSwitch: true, hasFlash: true, flashMode: .off)
        precondition(rgb(controls.flashButton.tintColor) == white)
        controls.configureVideo(mode: .videoOnly)
        let ring = controls.shutterButton.layer.sublayers?.compactMap { $0 as? CAShapeLayer }.first
        precondition(rgb(ring?.strokeColor.map { UIColor(cgColor: $0) }) == green)
        controls.recordingStarted(limit: 3)
        precondition(!controls.flashButton.isEnabled && !controls.flipButton.isEnabled)
        print("iOS camera and playback accent checks passed")
    }
}
