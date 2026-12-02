import Foundation

var failures = 0
func check(_ condition: Bool, _ message: String) {
    if !condition { print("FAIL: \(message)"); failures += 1 }
}
let photo = MediaResourceEvidence(type: 1, bytes: 100)
let video = MediaResourceEvidence(type: 9, bytes: 200)
let full = MediaResourceValidation.assess(isLive: true, resources: [photo, video], expectedCount: 2, readableImage: true, playableVideo: true, pairingMatches: nil)
check(full.status == "verified" && full.canPreview && full.exportReady, "original Live Photo pair is complete")
let missing = MediaResourceValidation.assess(isLive: true, resources: [photo], expectedCount: 2, readableImage: true, playableVideo: false, pairingMatches: nil)
check(missing.status == "incomplete" && !missing.canPreview && !missing.exportReady, "single image must never count as complete Live Photo")
let edited = MediaResourceValidation.assess(isLive: true, resources: [.init(type: 5, bytes: 100), .init(type: 10, bytes: 200)], expectedCount: 2, readableImage: true, playableVideo: true, pairingMatches: nil)
check(!edited.exportReady, "edited rendition cannot stand in for original pair")
let partial = MediaResourceValidation.assess(isLive: true, resources: [photo, video], expectedCount: 3, readableImage: true, playableVideo: true, pairingMatches: nil)
check(partial.canPreview && !partial.exportReady && partial.status == "incomplete", "failed adjustment resource blocks full export while pair remains previewable")
let empty = MediaResourceValidation.assess(isLive: true, resources: [photo, .init(type: 9, bytes: 0)], expectedCount: 2, readableImage: true, playableVideo: true, pairingMatches: nil)
check(!empty.canPreview && !empty.exportReady, "zero-byte video is incomplete")
let corrupt = MediaResourceValidation.assess(isLive: true, resources: [photo, video], expectedCount: 2, readableImage: true, playableVideo: false, pairingMatches: nil)
check(!corrupt.canPreview && !corrupt.exportReady, "unplayable video must not be verified")
let mismatch = MediaResourceValidation.assess(isLive: true, resources: [photo, video], expectedCount: 2, readableImage: true, playableVideo: true, pairingMatches: false)
check(!mismatch.canPreview && !mismatch.exportReady, "known mismatched identifiers reject the pair")
let still = MediaResourceValidation.assess(isLive: false, resources: [photo], expectedCount: 1, readableImage: true, playableVideo: false, pairingMatches: nil)
check(still.status == "still" && still.exportReady && !still.canPreview, "ordinary photo exports without claiming dynamic playback")
let invalidStill = MediaResourceValidation.assess(isLive: false, resources: [photo], expectedCount: 1, readableImage: false, playableVideo: false, pairingMatches: nil)
check(invalidStill.status == "incomplete" && !invalidStill.exportReady, "invalid image blocks ordinary photo export")
if failures > 0 { exit(1) }
print("PASS: 9 native resource validation scenarios")

// Late Photos callbacks must not complete a newer inspect of the same asset.
let gate = MediaInspectionGate()
let first = gate.begin("asset")
check(gate.isCurrent("asset", token: first), "first resource request is current")
check(gate.finish("asset", token: first), "timeout can expire the active request")
let retry = gate.begin("asset")
check(!gate.isCurrent("asset", token: first), "late data from expired request must be ignored")
check(!gate.finish("asset", token: first) && gate.isCurrent("asset", token: retry), "late completion cannot remove a retry")
check(gate.finish("asset", token: retry) && !gate.finish("asset", token: retry), "completion must be delivered at most once")
if failures > 0 { exit(1) }
print("PASS: 5 request generation / timeout recovery scenarios")

// These fixtures are bytes, not claimed to be real Live Photos. They exercise
// resource identity and ownership before the Photos decoder receives the URLs.
let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: cacheRoot) }
let source = cacheRoot.appendingPathComponent("originals")
try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
let stillURL = source.appendingPathComponent("original.heic")
let videoURL = source.appendingPathComponent("original.mov")
try Data([1, 2, 3]).write(to: stillURL)
try Data([4, 5, 6, 7]).write(to: videoURL)
let cached: [String: Any] = ["format": "livePhoto", "canPreview": true, "exportReady": true,
    "stillPath": stillURL.path, "videoPath": videoURL.path,
    "resources": [["path": stillURL.path, "role": "originalPhoto", "bytes": Int64(3), "isOriginal": true],
                  ["path": videoURL.path, "role": "pairedVideo", "bytes": Int64(4), "isOriginal": true]]]
let date = Date(timeIntervalSince1970: 42)
check(MediaResourceCache.canReuse(cached, cachedDate: date, assetDate: date, refresh: false), "unchanged valid cache can be reused")
check(!MediaResourceCache.canReuse(cached, cachedDate: date, assetDate: date, refresh: true), "explicit refresh bypasses even unchanged cache")
check(!MediaResourceCache.canReuse(cached, cachedDate: date, assetDate: nil, refresh: false), "changed modification date bypasses cache")
var portable = cached
portable["format"] = "portableMotion"
portable["resources"] = [
    ["path": stillURL.path, "role": "image", "bytes": Int64(3), "isOriginal": false],
    ["path": videoURL.path, "role": "video", "bytes": Int64(4), "isOriginal": false]
]
var portableSnapshot = try? MediaPreviewSnapshot(value: portable, stillPath: stillURL.path, videoPath: videoURL.path, root: cacheRoot)
check(portableSnapshot?.resourceURLs.count == 2, "portable pair requires no Apple pairing metadata")
portableSnapshot = nil
func snapshotRejected(_ value: [String: Any], stillPath: String? = nil, videoPath: String? = nil) -> Bool {
    do {
        _ = try MediaPreviewSnapshot(value: value, stillPath: stillPath ?? stillURL.path,
                                     videoPath: videoPath ?? videoURL.path, root: cacheRoot)
        return false
    } catch { return true }
}
check(snapshotRejected(cached, stillPath: source.appendingPathComponent("unregistered.heic").path), "preview rejects a path not registered for the selected asset")
var unverified = cached
unverified["canPreview"] = false
check(snapshotRejected(unverified), "unverified pair cannot enter preview")
var swapped = cached
swapped["stillPath"] = videoURL.path
check(snapshotRejected(swapped, stillPath: videoURL.path), "registered path must also have originalPhoto role")
var noExport = cached
noExport["exportReady"] = false
check(!MediaResourceCache.canReuse(noExport, cachedDate: date, assetDate: date, refresh: false), "partial offline preparation must never satisfy a foreground complete-cache lookup")
var snapshot: MediaPreviewSnapshot?
do {
    snapshot = try MediaPreviewSnapshot(value: noExport, stillPath: stillURL.path, videoPath: videoURL.path, root: cacheRoot)
} catch { check(false, "verified pair may preview even if an unrelated adjustment resource failed") }
check(snapshot != nil, "verified pair may preview when unrelated adjustment export failed")
let snapshotURLs = snapshot?.resourceURLs ?? []
check(snapshotURLs.count == 2, "preview has exactly original image and paired video")
try FileManager.default.removeItem(at: source)
check(snapshotURLs.count == 2 && (try? Data(contentsOf: snapshotURLs[0])) == Data([1, 2, 3]) &&
      (try? Data(contentsOf: snapshotURLs[1])) == Data([4, 5, 6, 7]), "refresh deleting source cache cannot destroy the active preview")
check(!MediaResourceCache.canReuse(cached, cachedDate: date, assetDate: date, refresh: false), "deleted files invalidate cache")
check(snapshotRejected(cached), "missing original files reject preview rather than refetch Photos")
snapshot = nil
check(snapshotURLs.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, "releasing preview removes its temporary resources")
try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
try Data([1, 2, 3]).write(to: stillURL)
try Data([4]).write(to: videoURL)
check(snapshotRejected(cached), "truncated video rejects preview")
if failures > 0 { exit(1) }
print("PASS: 14 cached resource / preview ownership scenarios")

// Export keeps reading the registered paths; snapshotting different URLs would
// not protect it. Hold the original directory until every export has finished.
try Data([4, 5, 6, 7]).write(to: videoURL)
let leases = MediaResourceLeases()
func leaseRejected(_ value: [String: Any], stillPath: String? = nil, videoPath: String? = nil) -> Bool {
    do {
        let token = try leases.retain(value: value, directory: source,
            stillPath: stillPath ?? stillURL.path, videoPath: videoPath ?? videoURL.path)
        leases.release(token)
        return false
    } catch { return true }
}
check(leaseRejected(noExport), "incomplete export cannot acquire a lease")
check(leaseRejected(cached, stillPath: cacheRoot.appendingPathComponent("wrong.heic").path), "export lease rejects unregistered paths")
let firstLease = try leases.retain(value: cached, directory: source, stillPath: stillURL.path, videoPath: videoURL.path)
let secondLease = try leases.retain(value: cached, directory: source, stillPath: stillURL.path, videoPath: videoURL.path)
check(firstLease != secondLease, "independent exports receive distinct lease tokens")
leases.retire(source)
check(leases.matchesRetained(directory: source), "retired generation remains addressable while leased")
let reused = try? leases.retain(value: cached, directory: source, stillPath: stillURL.path, videoPath: videoURL.path)
check(reused != nil, "exact retained generation can be borrowed after replacement")
if let token = reused { leases.release(token) }
check((try? Data(contentsOf: videoURL)) == Data([4, 5, 6, 7]), "refresh preserves resources while exports are active")
leases.release(firstLease)
check(FileManager.default.fileExists(atPath: source.path), "first export completing must not interrupt the second")
leases.release(firstLease)
leases.release("unknown-token")
check(FileManager.default.fileExists(atPath: source.path), "duplicate or unknown release cannot decrement another lease")
leases.release(secondLease)
check(!FileManager.default.fileExists(atPath: source.path), "last export release deletes the retired directory")
let unleased = cacheRoot.appendingPathComponent("unleased")
try FileManager.default.createDirectory(at: unleased, withIntermediateDirectories: true)
leases.retire(unleased)
check(!FileManager.default.fileExists(atPath: unleased.path), "unleased cache invalidation deletes immediately")
try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
try Data([1, 2, 3]).write(to: stillURL)
var ordinary = cached
ordinary["format"] = "still"
ordinary["canPreview"] = false
ordinary.removeValue(forKey: "videoPath")
ordinary["resources"] = [["path": stillURL.path, "role": "originalPhoto", "bytes": Int64(3), "isOriginal": true]]
let ordinaryLease = try leases.retain(value: ordinary, directory: source, stillPath: stillURL.path, videoPath: nil)
leases.release(ordinaryLease)
check(FileManager.default.fileExists(atPath: stillURL.path), "releasing a current ordinary-image cache must not delete it")
leases.retire(source)
check(!FileManager.default.fileExists(atPath: source.path), "released current cache is removed on later invalidation")
if failures > 0 { exit(1) }
print("PASS: 10 export lease / deferred cache cleanup scenarios")

// An engine detach ends every consumer, including abandoned export leases.
try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
try Data([1, 2, 3]).write(to: stillURL)
let detachedLease = try leases.retain(value: ordinary, directory: source, stillPath: stillURL.path, videoPath: nil)
leases.retire(source)
check(FileManager.default.fileExists(atPath: source.path), "detach fixture is protected by outstanding export lease")
leases.releaseAll()
check(!FileManager.default.fileExists(atPath: source.path), "engine detach releases abandoned retired resource directories")
leases.releaseAll()
leases.release(detachedLease)
check(!FileManager.default.fileExists(atPath: source.path), "detach and late lease release are idempotent")
if failures > 0 { exit(1) }
print("PASS: 3 engine-detach resource cleanup scenarios")

// Starting a request is not playback evidence. Only the matching native
// delegate may mark it played; late delegates must not complete a new request.
let playback = InlineMotionPlaybackSession()
var playbackResults: [Bool] = []
let cancelledPlay = playback.begin { playbackResults.append($0) }
playback.stop()
check(playbackResults == [false], "stop before native playback completes pending play as not played")
let currentPlay = playback.begin { playbackResults.append($0) }
check(!playback.didStart(cancelledPlay), "stale playback cannot uncover the current photo")
playback.finish(cancelledPlay)
check(playbackResults == [false] && playback.isPending, "late playback delegates cannot complete a replacement play")
check(playback.didStart(currentPlay), "prepared native playback signals cover readiness")
check(!playback.didStart(currentPlay), "duplicate native start cannot signal readiness twice")
playback.finish(currentPlay)
check(!playback.didStart(currentPlay), "completed native playback cannot hide the restored cover")
playback.finish(currentPlay)
check(playbackResults == [false, true] && !playback.isPending, "native start and end complete exactly once as played")
_ = playback.begin { playbackResults.append($0) }
let replacementPlay = playback.begin { playbackResults.append($0) }
check(playbackResults == [false, true, false], "replay completes superseded pending request")
playback.didStart(replacementPlay)
playback.stop()
playback.stop()
check(playbackResults == [false, true, false, true], "stop after actual native start reports played and is idempotent")
if failures > 0 { exit(1) }
print("PASS: 9 inline playback evidence / readiness / cancellation scenarios")

// Two independent Photos resources may transfer together, but results preserve
// their original indices and nothing can finish an invalidated batch twice.
var readStarts: [Int] = []
var readCancels: [Int] = []
var readResults: [[String]] = []
let readBatch = MediaResourceReadBatch<String>(count: 4, limit: 2,
    start: { readStarts.append($0) }, cancel: { readCancels.append($0) },
    completion: { readResults.append($0) })
readBatch.start()
check(readStarts == [0, 1], "photo and video reads begin without waiting for each other")
readBatch.complete(1, value: "video")
check(readStarts == [0, 1, 2] && readResults.isEmpty, "one free slot advances while first resource remains pending")
readBatch.complete(1, value: "duplicate")
check(readStarts == [0, 1, 2], "duplicate completion cannot admit extra concurrent reads")
readBatch.complete(2, value: "adjustment-error")
readBatch.complete(3, value: "edited")
check(readResults.isEmpty, "an error result does not finish before every resource settles")
readBatch.complete(0, value: "photo")
check(readResults == [["photo", "video", "adjustment-error", "edited"]], "out-of-order success and error results retain original resource order")
readBatch.start(); readBatch.cancel(); readBatch.complete(0, value: "late")
check(readResults.count == 1 && readCancels.isEmpty, "finished batch cannot restart, cancel completed reads, or complete twice")

var cancelledStarts: [Int] = []
var cancelledReads: [Int] = []
var cancelledResults = 0
let cancelledBatch = MediaResourceReadBatch<Int>(count: 5, limit: 2,
    start: { cancelledStarts.append($0) }, cancel: { cancelledReads.append($0) },
    completion: { _ in cancelledResults += 1 })
cancelledBatch.start(); cancelledBatch.complete(0, value: 0); cancelledBatch.cancel()
cancelledBatch.complete(1, value: 1); cancelledBatch.complete(2, value: 2)
cancelledBatch.start(); cancelledBatch.cancel()
check(cancelledStarts == [0, 1, 2] && cancelledReads == [1, 2], "timeout cancels every active branch once and never starts queued resources")
check(cancelledResults == 0, "late Photos callbacks after cancellation cannot deliver inspection data")
var synchronousBatch: MediaResourceReadBatch<Int>!
var synchronousResults: [[Int]] = []
synchronousBatch = MediaResourceReadBatch<Int>(count: 5, limit: 2,
    start: { synchronousBatch.complete($0, value: $0) }, cancel: { _ in },
    completion: { synchronousResults.append($0) })
synchronousBatch.start()
check(synchronousResults == [[0, 1, 2, 3, 4]], "synchronous callback reentrancy neither overbooks nor loses results")
var emptyResults = 0
let emptyBatch = MediaResourceReadBatch<Int>(count: 0, limit: 2,
    start: { _ in check(false, "empty batch started a resource") }, cancel: { _ in },
    completion: { if $0.isEmpty { emptyResults += 1 } })
emptyBatch.start(); emptyBatch.start()
check(emptyResults == 1, "empty resource list settles once without hanging")

let writerRoot = cacheRoot.appendingPathComponent("parallel-writes")
try FileManager.default.createDirectory(at: writerRoot, withIntermediateDirectories: true)
let writerA = try MediaResourceFileWrite(file: writerRoot.appendingPathComponent("photo"))
let writerB = try MediaResourceFileWrite(file: writerRoot.appendingPathComponent("video"))
var writerCancellations = 0
writerA.setCancellation { writerCancellations += 1 }
writerB.setCancellation { writerCancellations += 1 }
writerA.append(Data([1, 2])); writerB.append(Data([3, 4]))
writerA.cancel(); writerB.cancel(); writerA.cancel()
try FileManager.default.removeItem(at: writerRoot)
writerA.append(Data([5])); writerB.append(Data([6]))
check(writerCancellations == 2 && !FileManager.default.fileExists(atPath: writerRoot.path), "cancel closes every writer before directory deletion and ignores late chunks")
try FileManager.default.createDirectory(at: writerRoot, withIntermediateDirectories: true)
let goodFile = writerRoot.appendingPathComponent("good")
let goodWriter = try MediaResourceFileWrite(file: goodFile)
goodWriter.setCancellation { writerCancellations += 1 }
goodWriter.append(Data([7, 8])); let goodFailure = goodWriter.finish(error: nil)
goodWriter.append(Data([9])); goodWriter.cancel()
check(goodFailure == nil && (try? Data(contentsOf: goodFile)) == Data([7, 8]) && writerCancellations == 2,
      "completed writer preserves exact bytes and ignores late chunks without cancelling a completed request")
let failedWriter = try MediaResourceFileWrite(file: writerRoot.appendingPathComponent("failed"))
let reportedFailure = NSError(domain: "Photos-test", code: 17)
let returnedFailure = failedWriter.finish(error: reportedFailure) as NSError?
failedWriter.append(Data([10]))
check(returnedFailure?.domain == "Photos-test" && returnedFailure?.code == 17,
      "resource failure remains attached to its branch after writer closes")
let lateCancellationWriter = try MediaResourceFileWrite(file: writerRoot.appendingPathComponent("late"))
lateCancellationWriter.cancel()
lateCancellationWriter.setCancellation { writerCancellations += 1 }
check(writerCancellations == 3, "request registered after cancellation is cancelled immediately")
if failures > 0 { exit(1) }
print("PASS: 14 concurrent resource scheduling / writer cancellation scenarios")

// Displaying a decoded cover is independent from advancing the video clock.
let portablePlayback = InlineMotionPlaybackSession()
var portableResults: [Bool] = []
let readyOnly = portablePlayback.begin { portableResults.append($0) }
check(portablePlayback.didBecomeReady(readyOnly), "first decoded frame uncovers once")
check(!portablePlayback.didBecomeReady(readyOnly), "duplicate frame readiness is ignored")
portablePlayback.stop()
check(portableResults == [false], "decoded frame with frozen clock is not playback")
let advancing = portablePlayback.begin { portableResults.append($0) }
check(!portablePlayback.didAdvance(advancing, seconds: 0), "initial zero time is not playback")
check(!portablePlayback.didAdvance(advancing, seconds: .nan), "invalid clock is not playback")
check(!portablePlayback.didAdvance(readyOnly, seconds: 1), "stale time observer cannot mark new session")
check(portablePlayback.didAdvance(advancing, seconds: 0.05), "advancing video clock is playback evidence")
portablePlayback.finish(advancing)
portablePlayback.stop()
check(portableResults == [false, true], "ready and advancing sessions complete exactly once")
let offsetTime = portablePlayback.begin { portableResults.append($0) }
check(!portablePlayback.didAdvance(offsetTime, seconds: 10), "nonzero initial timestamp is only a baseline")
check(!portablePlayback.didAdvance(offsetTime, seconds: 10), "frozen nonzero clock is not playback")
portablePlayback.stop()
check(portableResults == [false, true, false], "offset frozen clock reports not played")
if failures > 0 { exit(1) }
print("PASS: separate cover readiness and video clock evidence")

// Cache eviction must account for still-owned versions before publishing.
let budget = AlbumCacheBudget(maxBytes: 10, maxEntries: 2)
let firstFolder = cacheRoot.appendingPathComponent("first")
let next = cacheRoot.appendingPathComponent("second")
budget.insert(firstFolder, bytes: 6)
budget.insert(next, bytes: 4)
budget.touch(firstFolder)
check(budget.victims(adding: 4, pinned: { _ in false }) == [next], "least recently used unleased directory is evicted first")
check(budget.victims(adding: 5, pinned: { $0 == firstFolder }) == nil, "pinned bytes make over-budget publication fail")
budget.remove(next)
check(budget.victims(adding: 4, pinned: { _ in true }) == [], "exact remaining capacity accepted")
let third = cacheRoot.appendingPathComponent("third")
check(budget.reserve(next, additionalBytes: 3, pinned: { _ in true }) == [], "an in-flight chunk reserves remaining disk space")
check(budget.reserve(third, additionalBytes: 2, pinned: { _ in true }) == nil, "other in-flight streams share the byte and entry caps")
check(budget.reserve(next, additionalBytes: 1, pinned: { _ in true }) == [], "same read can grow to the exact byte boundary")
check(budget.reserve(next, additionalBytes: 1, pinned: { _ in true }) == nil, "excess chunk must be rejected before its write")
budget.remove(next)
check(budget.reserve(third, additionalBytes: 4, pinned: { _ in true }) == [], "a cancelled read frees its reservation for a retry")
let diskRoot = cacheRoot.appendingPathComponent("generations")
var previous: AlbumCacheSession? = try AlbumCacheSession(root: diskRoot)
let previousPath = previous!.directory
let active = try AlbumCacheSession(root: diskRoot)
check(FileManager.default.fileExists(atPath: previousPath.path), "another active engine keeps its album files")
previous = nil
let restarted = try AlbumCacheSession(root: diskRoot)
check(!FileManager.default.fileExists(atPath: previousPath.path) &&
      FileManager.default.fileExists(atPath: active.directory.path), "a new session sweeps abandoned caches only")
if failures > 0 { exit(1) }
print("PASS: retained generations, bounded album cache and restart cleanup")
