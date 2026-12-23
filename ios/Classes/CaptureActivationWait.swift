import Foundation

/// One pending presentation on the main thread, scoped to its originating scene.
final class CaptureActivationWait {
    private var observers: [NSObjectProtocol] = []
    private var deadline: DispatchWorkItem?
    private var completion: ((Bool) -> Void)?

    init(scene: NSObject, activation: Notification.Name, interruptions: [Notification.Name],
         timeout: TimeInterval = 5, completion: @escaping (Bool) -> Void) {
        self.completion = completion
        for name in [activation] + interruptions {
            let token = NotificationCenter.default.addObserver(forName: name, object: scene, queue: .main) {
                [weak self] _ in self?.resolve(name == activation)
            }
            observers.append(token)
        }
        // A scene that never comes back must not keep the picker occupied.
        let deadline = DispatchWorkItem { [weak self] in self?.resolve(false) }
        self.deadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: deadline)
    }

    private func resolve(_ active: Bool) {
        let callback = completion
        cancel()
        callback?(active)
    }

    func cancel() {
        completion = nil
        deadline?.cancel()
        deadline = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
    }

    deinit { cancel() }
}
