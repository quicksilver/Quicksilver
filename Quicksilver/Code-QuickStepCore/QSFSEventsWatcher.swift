//
//  QSFSEventsWatcher.swift
//  Quicksilver
//

import CoreServices
import Foundation

protocol QSFSEventsWatcherDelegate: AnyObject {
    /// `path` is the string that was given to `addPath`. `flags` are `kFSEventStreamEventFlag…` values.
    func fileSystemWatcherDidReceiveEvent(atPath path: String, flags: FSEventStreamEventFlags)
}

/// Watches any number of files and directories with a single FSEvents stream.
///
/// kqueue needs an open file descriptor for every watched path. An FSEvents stream needs none,
/// however many paths it covers.
///
/// How it works:
/// - Each watched path is resolved to its canonical form, because that is how FSEvents reports paths.
/// - The stream is given a small set of directories, the roots, that together contain every watched path.
/// - Each event is routed to the watched paths it affects (see `match`), and reported with the
///   string the caller originally registered.
///
/// Changing the watched paths updates the routing straight away and replaces the stream shortly after.
/// The new stream replays from the moment of the change, so nothing in between is missed.
///
/// This is deliberately not an `NSObject` subclass. A stream callback can run while the watcher is
/// being deallocated, because `deinit` waits for the event queue. The callback forms weak references
/// to the watcher, and doing that to a deallocating Objective-C object aborts the process. For a
/// native Swift object it is safe, and the reference simply reads as nil.
final class QSFSEventsWatcher {
    /// Settings that never change after `init`. Tests replace the defaults.
    struct Configuration {
        /// Queue the delegate is called on.
        var deliveryQueue: DispatchQueue = .main
        /// How long a burst of path changes is coalesced before the stream is replaced.
        var rebuildDelay: TimeInterval = 0.05
        /// How long to wait before trying again after a stream failed to start.
        var retryDelay: TimeInterval = 30
        /// The most roots one stream is given. FSEvents refuses a stream with more than 4096 paths
        /// (measured on macOS 27.2), so stay well below that.
        var maximumRootCount = 1024
        /// Starts a stream. Tests replace this to simulate a failure.
        var startStream: (FSEventStreamRef) -> Bool = { FSEventStreamStart($0) }
        var currentEventID: () -> FSEventStreamEventId = { FSEventsGetCurrentEventId() }
    }

    weak var delegate: QSFSEventsWatcherDelegate?

    private let configuration: Configuration
    private let eventQueue = DispatchQueue(label: "com.blacktree.Quicksilver.fsevents", qos: .utility)
    private let eventQueueKey = DispatchSpecificKey<Void>()

    // These are only touched on `eventQueue`.
    private let mutationLock = NSLock()
    private var acceptedPaths = Set<String>() // mutationLock; preserves submission order and replay boundary.
    private var index = PathIndex()
    private var stream: FSEventStreamRef?
    private var activeRoots: [String] = []
    private var pendingRebuild: DispatchWorkItem?
    /// The FSEvents event ID at the time of the oldest path change that the stream does not cover yet.
    private var uncoveredSince: FSEventStreamEventId?
    private enum CoverageTarget {
        case paths([String])
        case subscription(UUID)
    }
    private struct Coverage {
        let target: CoverageTarget
        let progress: Progress
        let completion: (Bool) -> Void
    }
    private var coverage: [Coverage] = []
    private struct Subscription {
        let root: String
        var canonical: String
        let progress: Progress
        let handler: (String, FSEventStreamEventFlags) -> Void
    }
    private var subscriptions: [UUID: Subscription] = [:]

    /// Independent subscription identity; cancellation never removes a legacy or sibling registration.
    func subscribe(path: String, handler: @escaping (String, FSEventStreamEventFlags) -> Void,
                   completion: @escaping (Bool) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let identifier = UUID()
        progress.cancellationHandler = { [weak self] in
            self?.eventQueue.async { [weak self] in
                guard let self = self else { return }
                self.subscriptions.removeValue(forKey: identifier)
                self.coverage.removeAll { $0.progress.isCancelled }
                self.scheduleRebuild(after: self.configuration.rebuildDelay)
            }
        }
        let cursor = path.isEmpty ? 0 : configuration.currentEventID()
        eventQueue.async { [weak self] in
            guard let self = self, !progress.isCancelled, !path.isEmpty else { return }
            self.subscriptions[identifier] = Subscription(root: path, canonical: Self.canonicalPath(path), progress: progress, handler: handler)
            self.coverage.append(Coverage(target: .subscription(identifier), progress: progress, completion: completion))
            self.uncoveredSince = self.uncoveredSince ?? cursor
            self.scheduleRebuild(after: self.configuration.rebuildDelay)
            self.completeCoverage()
        }
        return progress
    }

    private let degradedLock = NSLock()
    private var degraded = false

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        eventQueue.setSpecific(key: eventQueueKey, value: ())
    }

    deinit {
        // The last reference can be dropped by a block running on the event queue itself.
        if DispatchQueue.getSpecific(key: eventQueueKey) != nil {
            stop()
        } else {
            eventQueue.sync(execute: stop)
        }
    }

    /// True while the most recent attempt to start a stream failed.
    /// Some watched paths may then be receiving no events.
    var isDegraded: Bool {
        degradedLock.lock()
        defer { degradedLock.unlock() }
        return degraded
    }

    // MARK: - Watched paths

    func addPath(_ path: String) { addPaths([path]) }

    func addPaths(_ paths: [String], progress: Progress? = nil, completion: ((Bool) -> Void)? = nil) {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let additions = Set(paths.compactMap { original -> String? in
            guard !original.isEmpty else { return nil }
            var path = original
            path.makeContiguousUTF8()
            return acceptedPaths.contains(path) ? nil : path
        })
        acceptedPaths.formUnion(additions)
        // Capture acceptance before returning, so immediate legacy changes can be replayed.
        // Catalog sessions submit these batches on their preparation worker, never main.
        let cursor = additions.isEmpty ? nil : configuration.currentEventID()
        eventQueue.async { [weak self] in
            guard let self = self else { return }
            if let cursor = cursor {
                for path in additions {
                    self.index.insert(original: path, canonical: Self.canonicalPath(path))
                }
                self.uncoveredSince = self.uncoveredSince ?? cursor
                self.scheduleRebuild(after: self.configuration.rebuildDelay)
            }
            if let progress = progress, let completion = completion {
                self.coverage.append(Coverage(target: .paths(paths), progress: progress, completion: completion))
            }
            self.completeCoverage()
        }
    }

    func removePath(_ path: String) { removePaths([path]) }

    func removePaths(_ paths: [String]) {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let removals = Set(paths.filter { acceptedPaths.contains($0) })
        guard !removals.isEmpty else { return }
        acceptedPaths.subtract(removals)
        let cursor = configuration.currentEventID()
        eventQueue.async { [weak self] in
            guard let self = self else { return }
            for path in removals { self.index.remove(original: path) }
            self.uncoveredSince = self.uncoveredSince ?? cursor
            self.scheduleRebuild(after: self.configuration.rebuildDelay)
        }
    }

    func removeAllPaths() {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        guard !acceptedPaths.isEmpty else { return }
        acceptedPaths.removeAll()
        let cursor = configuration.currentEventID()
        eventQueue.async { [weak self] in
            guard let self = self else { return }
            self.uncoveredSince = self.uncoveredSince ?? cursor
            self.index = PathIndex()
            self.scheduleRebuild(after: self.configuration.rebuildDelay)
        }
    }

    private func completeCoverage() {
        let roots = Set(activeRoots)
        coverage.removeAll { request in
            if request.progress.isCancelled { return true }
            let covered: Bool
            switch request.target {
            case .paths(let paths):
                covered = paths.allSatisfy { path in
                    guard let canonical = index.canonical(for: path) else { return false }
                    return Self.isCovered(canonical, by: roots)
                }
            case .subscription(let identifier):
                covered = subscriptions[identifier].map { Self.isCovered($0.canonical, by: roots) } ?? false
            }
            guard covered else { return false }
            configuration.deliveryQueue.async {
                if !request.progress.isCancelled { request.completion(true) }
            }
            return true
        }
    }

    // MARK: - Stream

    /// Callers often add paths one at a time, so a burst of changes is coalesced into one rebuild.
    private func scheduleRebuild(after delay: TimeInterval) {
        pendingRebuild?.cancel()
        let rebuild = DispatchWorkItem { [weak self] in
            self?.rebuildStream()
        }
        pendingRebuild = rebuild
        eventQueue.asyncAfter(deadline: .now() + delay, execute: rebuild)
    }

    private func rebuildStream() {
        pendingRebuild = nil

        // Resolve the paths again, since a symlink may have changed since its path was added.
        var refreshed = PathIndex()
        for original in index.originals {
            refreshed.insert(original: original, canonical: Self.canonicalPath(original))
        }
        index = refreshed

        for identifier in Array(subscriptions.keys) {
            if let subscription = subscriptions[identifier] {
                subscriptions[identifier]?.canonical = Self.canonicalPath(subscription.root)
            }
        }
        let roots = Self.limitedRoots(
            Self.effectiveRoots(for: index.canonicalPaths + subscriptions.values.map { $0.canonical }, isDirectory: Self.isDirectory),
            limit: configuration.maximumRootCount
        )
        if roots.isEmpty {
            stopStream()
        } else if roots != activeRoots {
            startStream(for: roots)
        }

        if activeRoots == roots {
            uncoveredSince = nil
            setDegraded(false)
            completeCoverage()
        } else {
            // The stream could not be started, and the previous one, if any, is still running.
            // Try again later. Any change to the watched paths before then also tries again.
            setDegraded(true)
            for request in coverage where !request.progress.isCancelled {
                configuration.deliveryQueue.async {
                    if !request.progress.isCancelled { request.completion(false) }
                }
            }
            scheduleRebuild(after: configuration.retryDelay)
        }
    }

    /// Starts a stream for `roots` and only then retires the old one, so a failure keeps the old coverage.
    private func startStream(for roots: [String]) {
        // A newly added root needs every event since its path was added. The roots of the stream
        // being replaced need every event after the last one it delivered, because it may be holding
        // later ones back. Resuming from the earlier of the two misses nothing; events between the
        // two may be delivered twice.
        var sinceWhen = uncoveredSince ?? configuration.currentEventID()
        if let stream = stream {
            sinceWhen = min(sinceWhen, FSEventStreamGetLatestEventId(stream))
        }

        // `info` is deliberately unretained. Supplying retain/release callbacks would make the
        // stream own the watcher while the watcher owns the stream, so deinit would never run.
        // This is safe because deinit stops the stream on `eventQueue`, where every callback runs,
        // so no callback can run after deallocation.
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        // Do not add kFSEventStreamCreateFlagWatchRoot. It opens a file descriptor for every path
        // component of every root, which is the descriptor exhaustion this class exists to avoid.
        // FSEvents matches by path, so a root that is deleted and recreated keeps delivering without it.
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagFileEvents
        )

        guard let newStream = FSEventStreamCreate(
            nil,
            Self.callback,
            &context,
            roots as CFArray,
            sinceWhen,
            0.1,
            flags
        ) else {
            NSLog("Unable to create FSEvents stream for \(roots)")
            return
        }

        FSEventStreamSetDispatchQueue(newStream, eventQueue)
        guard configuration.startStream(newStream) else {
            NSLog("Unable to start FSEvents stream for \(roots)")
            FSEventStreamInvalidate(newStream)
            FSEventStreamRelease(newStream)
            return
        }

        stopStream()
        stream = newStream
        activeRoots = roots
    }

    private func stopStream() {
        if let stream = stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
        activeRoots = []
    }

    /// Must run on `eventQueue`.
    private func stop() {
        pendingRebuild?.cancel()
        pendingRebuild = nil
        stopStream()
    }

    private func setDegraded(_ newValue: Bool) {
        degradedLock.lock()
        defer { degradedLock.unlock() }
        degraded = newValue
    }

    // MARK: - Events

    private static let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
        guard let info = info,
            let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String]
        else {
            return
        }

        let watcher = Unmanaged<QSFSEventsWatcher>.fromOpaque(info).takeUnretainedValue()
        watcher.receive(paths: paths, flags: UnsafeBufferPointer(start: eventFlags, count: count))
    }

    private func receive(paths: [String], flags: UnsafeBufferPointer<FSEventStreamEventFlags>) {
        for (eventPath, eventFlags) in zip(paths, flags) {
            for subscription in subscriptions.values
            where Self.recursiveMatch(eventPath: eventPath, flags: eventFlags, root: subscription.canonical) {
                configuration.deliveryQueue.async {
                    if !subscription.progress.isCancelled { subscription.handler(eventPath, eventFlags) }
                }
            }
        }
        var merged: [String: FSEventStreamEventFlags] = [:]
        // FSEvents already reports real paths. Resolving them again would follow a symlink that is
        // itself the changed entry, and attribute the event to the link's target.
        for (eventPath, eventFlags) in zip(paths, flags) {
            for (path, matchedFlags) in Self.match(eventPath: eventPath, flags: eventFlags, index: index) {
                merged[path, default: 0] |= matchedFlags
            }
        }
        guard !merged.isEmpty else {
            return
        }

        let matches = merged
        configuration.deliveryQueue.async { [weak self] in
            guard let delegate = self?.delegate else {
                return
            }

            for (path, flags) in matches {
                delegate.fileSystemWatcherDidReceiveEvent(atPath: path, flags: flags)
            }
        }
    }

    // MARK: - Routing events to watched paths

    private static let itemModified = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)

    /// An entry appeared in, vanished from, or moved within its directory.
    private static let entryChangeFlags = FSEventStreamEventFlags(
        kFSEventStreamEventFlagItemCreated
            | kFSEventStreamEventFlagItemRemoved
            | kFSEventStreamEventFlagItemRenamed
            | kFSEventStreamEventFlagItemCloned
    )

    /// FSEvents cannot say exactly what changed, only where to look again.
    private static let rescanFlags = FSEventStreamEventFlags(
        kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagEventIdsWrapped
            | kFSEventStreamEventFlagMount
            | kFSEventStreamEventFlagUnmount
    )

    /// Recursive catalogs care about membership and visibility, not ordinary descendant content writes.
    static func recursiveMatch(eventPath: String, flags: FSEventStreamEventFlags, root: String) -> Bool {
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) != 0 { return false }
        if flags & rescanFlags != 0 {
            return isAncestor(root, of: eventPath) || isAncestor(eventPath, of: root)
        }
        if isAncestor(eventPath, of: root) && flags & entryChangeFlags != 0 { return true }
        guard isAncestor(root, of: eventPath) else { return false }
        if eventPath == root { return true }
        let metadata = FSEventStreamEventFlags(kFSEventStreamEventFlagItemInodeMetaMod | kFSEventStreamEventFlagItemFinderInfoMod | kFSEventStreamEventFlagItemXattrMod)
        return flags & (entryChangeFlags | metadata) != 0
    }

    /// The watched paths an event should be reported to, as original path -> flags to report.
    ///
    /// This mirrors what kqueue reported: a watched directory hears about entries being added,
    /// removed or renamed directly inside it, but not about changes to the contents of those entries.
    static func match(
        eventPath: String,
        flags: FSEventStreamEventFlags,
        index: PathIndex
    ) -> [String: FSEventStreamEventFlags] {
        // Marks the end of a replay. It is not a change.
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) != 0 {
            return [:]
        }

        var results: [String: FSEventStreamEventFlags] = [:]
        func report(_ flags: FSEventStreamEventFlags, toWatchersOf canonical: String) {
            for original in index.byCanonical[canonical] ?? [] {
                results[original, default: 0] |= flags
            }
        }

        // The watched path itself changed.
        report(flags, toWatchersOf: eventPath)

        // An entry changed in a watched directory, which modifies that directory.
        // FSEvents coalesces flags, so a plain modification can still carry ItemCreated from earlier
        // activity. That causes an occasional needless report; over-notifying is acceptable,
        // under-notifying is not.
        if flags & entryChangeFlags != 0 {
            report(itemModified, toWatchersOf: parentPath(eventPath))
        }

        // Everything at, above or below the event path may have changed.
        if flags & rescanFlags != 0 {
            for canonical in index.canonicalPaths
            where isAncestor(canonical, of: eventPath) || isAncestor(eventPath, of: canonical) {
                report(itemModified, toWatchersOf: canonical)
            }
        }

        return results
    }

    /// Whether `ancestor` is `descendant` or contains it.
    static func isAncestor(_ ancestor: String, of descendant: String) -> Bool {
        ancestor == descendant
            || ancestor == "/"
            || descendant.hasPrefix(ancestor + "/")
    }

    /// The watched paths, by canonical path for routing and by original path for bookkeeping.
    /// Several original paths can share one canonical path, for example `/tmp/x` and `/private/tmp/x`.
    struct PathIndex {
        /// canonical path -> the original paths registered for it
        private(set) var byCanonical: [String: [String]] = [:]
        /// original path -> its canonical path
        private var canonicalByOriginal: [String: String] = [:]

        var canonicalPaths: [String] {
            Array(byCanonical.keys)
        }

        func canonical(for original: String) -> String? { canonicalByOriginal[original] }

        var originals: [String] {
            Array(canonicalByOriginal.keys)
        }

        /// Does nothing, and does not evaluate `canonical`, if `original` is already present.
        mutating func insert(original: String, canonical: @autoclosure () -> String) {
            guard canonicalByOriginal[original] == nil else {
                return
            }
            let canonical = canonical()
            canonicalByOriginal[original] = canonical
            byCanonical[canonical, default: []].append(original)
        }

        mutating func remove(original: String) {
            guard let canonical = canonicalByOriginal.removeValue(forKey: original),
                var originals = byCanonical[canonical]
            else {
                return
            }
            originals.removeAll { $0 == original }
            byCanonical[canonical] = originals.isEmpty ? nil : originals
        }
    }

    // MARK: - Choosing the directories to watch

    /// The directories that together contain every watched path.
    ///
    /// A directory is watched directly. A file, or a path that does not exist yet, is watched through
    /// its parent directory. A directory inside another chosen directory is already covered by it.
    static func effectiveRoots(
        for canonicalPaths: [String],
        isDirectory: (String) -> Bool
    ) -> [String] {
        collapsedRoots(Set(canonicalPaths.map { path in
            isDirectory(path) ? path : parentPath(path)
        }))
    }

    /// Drops every candidate that has another candidate above it, and sorts the rest by length, then alphabetically.
    static func collapsedRoots(_ candidates: Set<String>) -> [String] {
        // Shortest first, so a directory is always considered before anything inside it.
        let sorted = candidates.sorted { lhs, rhs in
            lhs.utf8.count == rhs.utf8.count ? lhs < rhs : lhs.utf8.count < rhs.utf8.count
        }
        var accepted = Set<String>()
        var roots: [String] = []
        for candidate in sorted where !isCovered(candidate, by: accepted) {
            accepted.insert(candidate)
            roots.append(candidate)
        }
        return roots
    }

    /// Merges the deepest roots into their parent directories until at most `limit` roots remain.
    /// The result still covers every input, because a parent directory covers everything inside it.
    static func limitedRoots(_ roots: [String], limit: Int) -> [String] {
        var current = roots
        while current.count > max(limit, 1) {
            let depths = current.map { depth(of: $0) }
            guard let deepest = depths.max(), deepest > 0 else {
                break
            }
            var lifted = Set<String>()
            for (root, depth) in zip(current, depths) {
                lifted.insert(depth == deepest ? parentPath(root) : root)
            }
            current = collapsedRoots(lifted)
        }
        return current
    }

    /// Whether `path`, or any directory above it, is in `roots`.
    static func isCovered(_ path: String, by roots: Set<String>) -> Bool {
        var current = path
        while true {
            if roots.contains(current) {
                return true
            }
            let parent = parentPath(current)
            if parent == current {
                return false
            }
            current = parent
        }
    }

    // MARK: - Paths

    /// The parent directory of an absolute path, without touching the file system. The parent of "/" is "/".
    static func parentPath(_ path: String) -> String {
        let slash = UInt8(ascii: "/")
        guard let last = path.utf8.lastIndex(of: slash), last != path.utf8.startIndex else {
            return "/"
        }
        return String(path[..<last])
    }

    /// Number of components below "/": 0 for "/", 1 for "/a", 2 for "/a/b".
    static func depth(of path: String) -> Int {
        guard path != "/" else {
            return 0
        }
        let slash = UInt8(ascii: "/")
        return path.utf8.reduce(0) { $1 == slash ? $0 + 1 : $0 }
    }

    static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// `path` with symlinks resolved, in the form FSEvents reports, for example `/private/tmp` for `/tmp`.
    /// For a path that does not exist, the nearest existing parent is resolved and the rest is appended.
    static func canonicalPath(_ path: String) -> String {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        if let resolved = realpath(standardized, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let nsPath = standardized as NSString
        let parent = nsPath.deletingLastPathComponent
        guard parent != standardized, !parent.isEmpty else {
            return standardized
        }
        return (canonicalPath(parent) as NSString)
            .appendingPathComponent(nsPath.lastPathComponent)
    }

    // MARK: - Testing

    /// Performs any pending stream rebuild immediately.
    func flushForTesting() {
        eventQueue.sync {
            if let rebuild = pendingRebuild {
                rebuild.cancel()
                rebuildStream()
            }
        }
    }

    var activeRootsForTesting: [String] {
        eventQueue.sync { activeRoots }
    }
}
