import Foundation

@main
enum CaptureActivationTests {
    static func main() {
        let scene = NSObject()
        let otherScene = NSObject()
        let active = Notification.Name("activate")
        let background = Notification.Name("background")
        let disconnect = Notification.Name("disconnect")
        var events: [Bool] = []
        func makeWait(timeout: TimeInterval = 5) -> CaptureActivationWait {
            CaptureActivationWait(scene: scene, activation: active, interruptions: [background, disconnect],
                                  timeout: timeout) { events.append($0) }
        }
        func post(_ name: Notification.Name, to target: NSObject) {
            NotificationCenter.default.post(name: name, object: target)
        }

        // Camera and microphone can finish while their original scene is still inactive.
        let pending = makeWait()
        post(active, to: otherScene)
        post(disconnect, to: otherScene)
        precondition(events.isEmpty)
        post(active, to: scene)
        post(active, to: scene)
        post(background, to: scene)
        precondition(events == [true])
        pending.cancel()

        for interruption in [background, disconnect] {
            let interrupted = makeWait()
            post(interruption, to: scene)
            post(active, to: scene)
            precondition(events.removeLast() == false && events == [true])
            interrupted.cancel()
        }
        let disposed = makeWait()
        disposed.cancel()
        post(active, to: scene)
        precondition(events == [true])

        let expired = makeWait(timeout: 0)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        post(active, to: scene)
        precondition(events == [true, false])
        expired.cancel()
        print("Capture activation checks passed")
    }
}
