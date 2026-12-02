import Foundation

/// Serial-worker-owned admission and results for independent Photos requests.
/// The callbacks may synchronously finish/cancel a branch, so pumping is guarded.
final class MediaResourceReadBatch<Value> {
    private let count: Int
    private let limit: Int
    private var startRead: ((Int) -> Void)?
    private var cancelRead: ((Int) -> Void)?
    private var completion: (([Value]) -> Void)?
    private var active = Set<Int>()
    private var values: [Int: Value] = [:]
    private var next = 0
    private var started = false
    private var stopped = false
    private var pumping = false

    init(count: Int, limit: Int, start: @escaping (Int) -> Void,
         cancel: @escaping (Int) -> Void, completion: @escaping ([Value]) -> Void) {
        precondition(count >= 0 && limit > 0)
        self.count = count
        self.limit = limit
        startRead = start
        cancelRead = cancel
        self.completion = completion
    }

    func start() {
        guard !started, !stopped else { return }
        started = true
        pump()
    }

    func isActive(_ index: Int) -> Bool { !stopped && active.contains(index) }

    func complete(_ index: Int, value: Value) {
        guard !stopped, active.remove(index) != nil else { return }
        values[index] = value
        pump()
    }

    func cancel() {
        guard !stopped else { return }
        stopped = true
        let indices = active.sorted()
        let cancel = cancelRead
        clear()
        indices.forEach { cancel?($0) }
    }

    private func pump() {
        guard !pumping, !stopped else { return }
        pumping = true
        while !stopped && active.count < limit && next < count {
            let index = next
            next += 1
            active.insert(index)
            startRead?(index)
        }
        pumping = false
        guard !stopped, values.count == count else { return }
        stopped = true
        let ordered = (0..<count).map { values[$0]! }
        let done = completion
        clear()
        done?(ordered)
    }

    private func clear() {
        active.removeAll()
        values.removeAll()
        startRead = nil
        cancelRead = nil
        completion = nil
    }
}

/// One Photos request owns one file handle and cancellation callback. Every
/// method runs on the adapter's serial worker, including queued chunk callbacks.
final class MediaResourceFileWrite {
    private var handle: FileHandle?
    private var cancellation: (() -> Void)?
    private var failure: Error?
    private var closed = false
    private var cancelled = false

    init(file: URL) throws {
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: file)
    }

    func setCancellation(_ action: @escaping () -> Void) {
        if cancelled { action() }
        else if !closed { cancellation = action }
    }

    func append(_ data: Data) {
        guard !closed, failure == nil, let handle = handle else { return }
        do { try handle.write(contentsOf: data) }
        catch {
            failure = error
            let cancel = cancellation
            cancellation = nil
            cancel?()
        }
    }

    func finish(error: Error?) -> Error? {
        guard !closed else { return failure }
        closed = true
        cancellation = nil // Photos has already completed this request.
        if failure == nil { failure = error }
        do { try handle?.close() }
        catch { if failure == nil { failure = error } }
        handle = nil
        return failure
    }

    func cancel() {
        guard !closed else { return }
        closed = true
        cancelled = true
        let cancel = cancellation
        cancellation = nil
        try? handle?.close()
        handle = nil
        cancel?()
    }

    deinit { cancel() }
}
