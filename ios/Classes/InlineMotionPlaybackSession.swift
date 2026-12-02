import Foundation

/// Main-thread-owned request identity and evidence. Creating or loading a view
/// must never be reported as dynamic playback; use native playback or clock evidence.
final class InlineMotionPlaybackSession {
    private var token: UUID?
    private var completion: ((Bool) -> Void)?
    private var played = false
    private var ready = false
    private var lastVideoTime: Double?
    var isPending: Bool { token != nil }

    func isCurrent(_ id: UUID) -> Bool { token == id }

    @discardableResult
    func begin(completion: @escaping (Bool) -> Void) -> UUID {
        stop()
        let id = UUID()
        token = id
        played = false
        self.completion = completion
        return id
    }

    /// A displayable first frame only allows the Flutter cover to be removed.
    @discardableResult
    func didBecomeReady(_ id: UUID) -> Bool {
        guard isCurrent(id), !ready else { return false }
        ready = true
        return true
    }

    /// Compare observations, including the baseline captured before play().
    /// A nonzero initial media timestamp is not itself playback evidence.
    @discardableResult
    func didAdvance(_ id: UUID, seconds: Double) -> Bool {
        guard isCurrent(id), seconds.isFinite, seconds >= 0 else { return false }
        let previous = lastVideoTime
        lastVideoTime = seconds
        guard let previous = previous, seconds > previous else { return false }
        return didStart(id)
    }

    /// Accept only a native playback delegate or actual video clock advancement.
    @discardableResult
    func didStart(_ id: UUID) -> Bool {
        guard isCurrent(id), !played else { return false }
        played = true
        return true
    }

    func finish(_ id: UUID) {
        guard isCurrent(id) else { return }
        stop()
    }

    func stop() {
        let callback = completion
        let didPlay = played
        completion = nil
        token = nil
        played = false
        ready = false
        lastVideoTime = nil
        callback?(didPlay)
    }
}
