//
//  QSFSEventsWatcherTests.swift
//  QSCoreTests
//

import XCTest
@testable import QSCore

final class QSFSEventsWatcherTests: XCTestCase {
    func testCanonicalPathResolvesSystemSymlink() {
        XCTAssertEqual(QSFSEventsWatcher.canonicalPath("/tmp"), "/private/tmp")
    }

    func testCanonicalPathOfMissingChildResolvesExistingParent() {
        let name = UUID().uuidString
        XCTAssertEqual(QSFSEventsWatcher.canonicalPath("/tmp/\(name)"), "/private/tmp/\(name)")
    }

    func testCanonicalPathResolvesSymlinkedDirectory() throws {
        let base = QSFSEventsWatcher.canonicalPath(NSTemporaryDirectory())
        let root = (base as NSString).appendingPathComponent(UUID().uuidString)
        let target = (root as NSString).appendingPathComponent("target")
        let link = (root as NSString).appendingPathComponent("link")
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        XCTAssertEqual(QSFSEventsWatcher.canonicalPath(link), target)
    }

    func testCanonicalPathOfRootIsRoot() {
        XCTAssertEqual(QSFSEventsWatcher.canonicalPath("/"), "/")
    }

    func testCanonicalPathCollapsesDotComponents() {
        XCTAssertEqual(
            QSFSEventsWatcher.canonicalPath("/private/tmp/../tmp/./x-\(UUID().uuidString)")
                .hasPrefix("/private/tmp/x-"),
            true
        )
    }

    // MARK: isAncestor

    func testIsAncestorOfChild() {
        XCTAssertTrue(QSFSEventsWatcher.isAncestor("/a", of: "/a/b"))
    }

    func testIsAncestorRejectsSiblingWithSharedPrefix() {
        XCTAssertFalse(QSFSEventsWatcher.isAncestor("/a", of: "/ab"))
    }

    func testRootIsAncestorOfEverything() {
        XCTAssertTrue(QSFSEventsWatcher.isAncestor("/", of: "/anything"))
    }

    func testPathIsItsOwnAncestor() {
        XCTAssertTrue(QSFSEventsWatcher.isAncestor("/a", of: "/a"))
    }

    // MARK: effectiveRoots

    private func roots(_ paths: [String], directories: Set<String>) -> [String] {
        QSFSEventsWatcher.effectiveRoots(for: paths, isDirectory: { directories.contains($0) })
    }

    func testRootsOfSingleDirectoryIsItself() {
        XCTAssertEqual(roots(["/a"], directories: ["/a"]), ["/a"])
    }

    func testRootsOfFileIsParent() {
        XCTAssertEqual(roots(["/a/f"], directories: ["/a"]), ["/a"])
    }

    func testRootsCollapseNestedDirectories() {
        XCTAssertEqual(roots(["/a", "/a/b"], directories: ["/a", "/a/b"]), ["/a"])
    }

    func testRootsKeepSiblingDirectoriesSorted() {
        XCTAssertEqual(roots(["/a/c", "/a/b"], directories: ["/a/b", "/a/c"]), ["/a/b", "/a/c"])
    }

    func testRootsCollapseFileIntoWatchedParentDirectory() {
        XCTAssertEqual(roots(["/a/f", "/a"], directories: ["/a"]), ["/a"])
    }

    func testRootsOfNothingIsEmpty() {
        XCTAssertEqual(roots([], directories: []), [])
    }

    // MARK: match

    private func flags(_ values: Int...) -> FSEventStreamEventFlags {
        values.reduce(0) { $0 | FSEventStreamEventFlags($1) }
    }

    private func index(_ pairs: [(original: String, canonical: String)]) -> QSFSEventsWatcher.PathIndex {
        var index = QSFSEventsWatcher.PathIndex()
        for pair in pairs {
            index.insert(original: pair.original, canonical: pair.canonical)
        }
        return index
    }

    private func index(_ paths: String...) -> QSFSEventsWatcher.PathIndex {
        index(paths.map { ($0, $0) })
    }

    func testMatchExactPathReportsEventFlags() {
        let f = flags(kFSEventStreamEventFlagItemRemoved, kFSEventStreamEventFlagItemIsFile)
        XCTAssertEqual(
            QSFSEventsWatcher.match(eventPath: "/w/f", flags: f, index: index("/w/f")),
            ["/w/f": f]
        )
    }

    func testMatchChildContentChangeDoesNotReportParent() {
        let f = flags(kFSEventStreamEventFlagItemModified, kFSEventStreamEventFlagItemIsFile)
        XCTAssertEqual(QSFSEventsWatcher.match(eventPath: "/w/f", flags: f, index: index("/w")), [:])
    }

    func testMatchChildCreatedReportsParentAsModified() {
        let f = flags(kFSEventStreamEventFlagItemCreated, kFSEventStreamEventFlagItemIsFile)
        XCTAssertEqual(
            QSFSEventsWatcher.match(eventPath: "/w/f", flags: f, index: index("/w")),
            ["/w": flags(kFSEventStreamEventFlagItemModified)]
        )
    }

    func testMatchChildRenamedReportsParent() {
        let f = flags(kFSEventStreamEventFlagItemRenamed)
        XCTAssertEqual(
            Set(QSFSEventsWatcher.match(eventPath: "/w/f", flags: f, index: index("/w")).keys),
            ["/w"]
        )
    }

    func testMatchGrandchildCreatedDoesNotReportGrandparent() {
        let f = flags(kFSEventStreamEventFlagItemCreated)
        XCTAssertEqual(QSFSEventsWatcher.match(eventPath: "/w/a/b", flags: f, index: index("/w")), [:])
    }

    func testMatchMustScanSubDirsReportsWatchedDescendants() {
        let f = flags(kFSEventStreamEventFlagMustScanSubDirs)
        let result = QSFSEventsWatcher.match(
            eventPath: "/w", flags: f, index: index("/w/a", "/w/a/b", "/other"))
        XCTAssertEqual(Set(result.keys), ["/w/a", "/w/a/b"])
    }

    func testMatchMustScanSubDirsReportsWatchedAncestors() {
        let f = flags(kFSEventStreamEventFlagMustScanSubDirs)
        let result = QSFSEventsWatcher.match(eventPath: "/w/a", flags: f, index: index("/w"))
        XCTAssertEqual(Set(result.keys), ["/w"])
    }

    func testMatchVolumeMountReportsWatchedPathsInsideTheVolume() {
        let f = flags(kFSEventStreamEventFlagMount)
        let result = QSFSEventsWatcher.match(
            eventPath: "/Volumes/Ext",
            flags: f,
            index: index("/Volumes/Ext/Docs", "/other")
        )
        XCTAssertEqual(Set(result.keys), ["/Volumes/Ext/Docs"])
    }

    func testMatchRecoverySequenceAcrossTwoRootsReportsEveryWatchedPath() {
        let f = flags(kFSEventStreamEventFlagMustScanSubDirs, kFSEventStreamEventFlagUserDropped)
        let idx = index("/a", "/a/x", "/b/y")
        var reported = Set<String>()
        for root in ["/a", "/b"] {
            reported.formUnion(QSFSEventsWatcher.match(eventPath: root, flags: f, index: idx).keys)
        }
        XCTAssertEqual(reported, ["/a", "/a/x", "/b/y"])
    }

    func testMatchHistoryDoneReportsNothing() {
        let f = flags(kFSEventStreamEventFlagHistoryDone)
        XCTAssertEqual(QSFSEventsWatcher.match(eventPath: "/w", flags: f, index: index("/w")), [:])
    }

    func testMatchReportsAllOriginalsSharingACanonicalPath() {
        let f = flags(kFSEventStreamEventFlagItemRemoved)
        let idx = index([("/tmp/x", "/private/tmp/x"), ("/private/tmp/x", "/private/tmp/x")])
        XCTAssertEqual(
            Set(QSFSEventsWatcher.match(eventPath: "/private/tmp/x", flags: f, index: idx).keys),
            ["/tmp/x", "/private/tmp/x"]
        )
    }

    func testMatchUnwatchedEventReportsNothing() {
        let f = flags(kFSEventStreamEventFlagItemCreated)
        XCTAssertEqual(QSFSEventsWatcher.match(eventPath: "/z/f", flags: f, index: index("/w")), [:])
    }

    // MARK: parent paths and collapsed roots

    func testParentPath() {
        XCTAssertEqual(QSFSEventsWatcher.parentPath("/a/b"), "/a")
        XCTAssertEqual(QSFSEventsWatcher.parentPath("/a"), "/")
        XCTAssertEqual(QSFSEventsWatcher.parentPath("/"), "/")
    }

    func testCollapsedRootsDropNestedPathsAndSortByLength() {
        XCTAssertEqual(
            QSFSEventsWatcher.collapsedRoots(["/b/long", "/a", "/a/x/y", "/c"]),
            ["/a", "/c", "/b/long"]
        )
    }

    func testCollapsedRootsKeepSiblingsThatShareAPrefix() {
        XCTAssertEqual(QSFSEventsWatcher.collapsedRoots(["/a", "/ab"]), ["/a", "/ab"])
    }

    func testCollapsedRootsOfSlashIsOnlySlash() {
        XCTAssertEqual(QSFSEventsWatcher.collapsedRoots(["/", "/a", "/b/c"]), ["/"])
    }

    // MARK: limited roots

    func testLimitedRootsLeavesAShortListAlone() {
        XCTAssertEqual(QSFSEventsWatcher.limitedRoots(["/a/x", "/b/y"], limit: 2), ["/a/x", "/b/y"])
    }

    func testLimitedRootsMergesSiblingsIntoTheirParent() {
        XCTAssertEqual(QSFSEventsWatcher.limitedRoots(["/a/x", "/a/y", "/a/z"], limit: 2), ["/a"])
    }

    func testLimitedRootsLiftsTheDeepestRootsFirst() {
        XCTAssertEqual(QSFSEventsWatcher.limitedRoots(["/d", "/a/b/c1", "/a/b/c2"], limit: 2), ["/d", "/a/b"])
    }

    func testLimitedRootsCanFallBackToTheRootDirectory() {
        XCTAssertEqual(QSFSEventsWatcher.limitedRoots(["/a/x", "/b/y"], limit: 1), ["/"])
    }

    func testLimitedRootsStillCoverEveryInput() {
        let roots = (0..<5000).map { "/base/group-\($0 % 70)/dir-\($0)" }
        let limited = QSFSEventsWatcher.limitedRoots(roots, limit: 1024)
        XCTAssertLessThanOrEqual(limited.count, 1024)
        let covering = Set(limited)
        XCTAssertTrue(roots.allSatisfy { QSFSEventsWatcher.isCovered($0, by: covering) })
    }

    // MARK: path index

    func testIndexInsertIsIgnoredForAKnownOriginal() {
        var index = QSFSEventsWatcher.PathIndex()
        index.insert(original: "/tmp/x", canonical: "/private/tmp/x")
        index.insert(original: "/tmp/x", canonical: "/elsewhere")
        XCTAssertEqual(index.byCanonical, ["/private/tmp/x": ["/tmp/x"]])
    }

    func testIndexRemoveKeepsOtherOriginalsOfTheSameCanonicalPath() {
        var index = QSFSEventsWatcher.PathIndex()
        index.insert(original: "/tmp/x", canonical: "/private/tmp/x")
        index.insert(original: "/private/tmp/x", canonical: "/private/tmp/x")
        index.remove(original: "/tmp/x")
        XCTAssertEqual(index.byCanonical, ["/private/tmp/x": ["/private/tmp/x"]])
        index.remove(original: "/private/tmp/x")
        XCTAssertEqual(index.byCanonical, [:])
        XCTAssertEqual(index.originals, [])
    }

    // MARK: integration

    private final class RecordingDelegate: QSFSEventsWatcherDelegate {
        var onEvent: ((String) -> Void)?
        var wasCalledOnMainThread: Bool?

        func fileSystemWatcherDidReceiveEvent(atPath path: String, flags: FSEventStreamEventFlags) {
            wasCalledOnMainThread = Thread.isMainThread
            onEvent?(path)
        }
    }

    /// A boolean that is safe to flip from the test thread while the watcher reads it on its own queue.
    private final class Flag {
        private let lock = NSLock()
        private var value = false

        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set(_ newValue: Bool) {
            lock.lock()
            defer { lock.unlock() }
            value = newValue
        }
    }

    private let delegate = RecordingDelegate()

    private func makeWatcher(_ configuration: QSFSEventsWatcher.Configuration = .init()) -> QSFSEventsWatcher {
        let watcher = QSFSEventsWatcher(configuration: configuration)
        watcher.delegate = delegate
        return watcher
    }

    private func makeTemporaryDirectory() throws -> String {
        let base = QSFSEventsWatcher.canonicalPath(NSTemporaryDirectory())
        let dir = (base as NSString).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        return dir
    }

    private func createFile(in dir: String, named name: String = "f") {
        FileManager.default.createFile(atPath: (dir as NSString).appendingPathComponent(name), contents: Data())
    }

    /// Fulfilled by the next event the delegate receives for `path`. Replaces any earlier expectation.
    private func expectEvent(for path: String) -> XCTestExpectation {
        let received = expectation(description: "event for \(path)")
        received.assertForOverFulfill = false
        delegate.onEvent = { eventPath in
            if eventPath == path { received.fulfill() }
        }
        return received
    }

    func testDelegateIsCalledOnMainThreadByDefault() throws {
        let dir = try makeTemporaryDirectory()
        let watcher = makeWatcher()
        let received = expectEvent(for: dir)

        watcher.addPath(dir)
        createFile(in: dir)
        wait(for: [received], timeout: 5)
        XCTAssertEqual(delegate.wasCalledOnMainThread, true)
    }

    func testDelegateReceivesOriginalSymlinkedPath() throws {
        let real = try makeTemporaryDirectory()
        let link = real + "-link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: link) }
        let watcher = makeWatcher()
        let received = expectEvent(for: link)

        watcher.addPath(link)
        createFile(in: real)
        wait(for: [received], timeout: 5)
    }

    func testChangeRightAfterAddPathIsReplayed() throws {
        let dir = try makeTemporaryDirectory()
        let watcher = makeWatcher()
        let received = expectEvent(for: dir)

        watcher.addPath(dir)
        // Made before the stream exists, so it has to be replayed.
        createFile(in: dir)
        wait(for: [received], timeout: 5)
    }

    func testAddingARootKeepsDeliveringForTheExistingRoot() throws {
        let first = try makeTemporaryDirectory()
        let second = try makeTemporaryDirectory()
        let watcher = makeWatcher()
        watcher.addPath(first)
        watcher.flushForTesting()

        let received = expectEvent(for: first)
        watcher.addPath(second)
        // Made while the stream is being replaced.
        createFile(in: first)
        wait(for: [received], timeout: 5)
    }

    func testAddedRootDeliversChangesMadeBeforeItsStreamStarts() throws {
        let first = try makeTemporaryDirectory()
        let second = try makeTemporaryDirectory()
        let watcher = makeWatcher()
        watcher.addPath(first)
        watcher.flushForTesting()

        let received = expectEvent(for: second)
        watcher.addPath(second)
        createFile(in: second)
        wait(for: [received], timeout: 5)
    }

    func testPathAddedUnderAnExistingRootIsRoutedBeforeTheStreamIsRebuilt() throws {
        let root = try makeTemporaryDirectory()
        let child = (root as NSString).appendingPathComponent("child")
        try FileManager.default.createDirectory(atPath: child, withIntermediateDirectories: false)
        let watcher = makeWatcher(.init(rebuildDelay: 30))
        watcher.addPath(root)
        watcher.flushForTesting()

        let received = expectEvent(for: child)
        watcher.addPath(child)
        createFile(in: child)
        wait(for: [received], timeout: 5)
    }

    func testRootsOverTheLimitAreMergedIntoTheirParent() throws {
        let parent = try makeTemporaryDirectory()
        var dirs: [String] = []
        for index in 0..<5 {
            let dir = (parent as NSString).appendingPathComponent("d\(index)")
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: false)
            dirs.append(dir)
        }
        let watcher = makeWatcher(.init(maximumRootCount: 2))
        let received = expectEvent(for: dirs[4])

        dirs.forEach(watcher.addPath)
        watcher.flushForTesting()
        XCTAssertEqual(watcher.activeRootsForTesting, [parent])

        createFile(in: dirs[4])
        wait(for: [received], timeout: 5)
    }

    func testFailedStreamStartKeepsTheExistingStream() throws {
        let first = try makeTemporaryDirectory()
        let second = try makeTemporaryDirectory()
        let failStarts = Flag()
        let watcher = makeWatcher(.init(startStream: { failStarts.isSet ? false : FSEventStreamStart($0) }))
        watcher.addPath(first)
        watcher.flushForTesting()

        failStarts.set(true)
        watcher.addPath(second)
        watcher.flushForTesting()

        let received = expectEvent(for: first)
        createFile(in: first)
        wait(for: [received], timeout: 5)
    }

    func testFailedStreamStartIsReportedAndRetried() throws {
        let dir = try makeTemporaryDirectory()
        let failStarts = Flag()
        failStarts.set(true)
        let watcher = makeWatcher(.init(
            retryDelay: 3600,
            startStream: { failStarts.isSet ? false : FSEventStreamStart($0) }
        ))

        XCTAssertFalse(watcher.isDegraded)
        watcher.addPath(dir)
        watcher.flushForTesting()
        XCTAssertTrue(watcher.isDegraded)

        failStarts.set(false)
        watcher.flushForTesting() // runs the pending retry now instead of in an hour
        XCTAssertFalse(watcher.isDegraded)

        let received = expectEvent(for: dir)
        createFile(in: dir)
        wait(for: [received], timeout: 5)
    }

    func testWatcherCanBeReleasedWhileEventsAreArriving() throws {
        let dir = try makeTemporaryDirectory()
        for round in 0..<5 {
            var watcher: QSFSEventsWatcher? = makeWatcher()
            watcher?.addPath(dir)
            watcher?.flushForTesting()
            // Keep the event queue busy while a real event arrives, then drop the last reference.
            for index in 0..<3000 {
                watcher?.addPath((dir as NSString).appendingPathComponent("missing-\(index)"))
            }
            createFile(in: dir, named: "f\(round)")
            Thread.sleep(forTimeInterval: 0.15)
            watcher = nil
        }
    }
}

extension QSFSEventsWatcherTests {
    func testBulkMutationAcquiresOneCursorAndDuplicateAcquiresNone() {
        let delivery = DispatchQueue(label: "coverage-test")
        var count = 0
        var configuration = QSFSEventsWatcher.Configuration()
        configuration.deliveryQueue = delivery
        configuration.currentEventID = { count += 1; return FSEventsGetCurrentEventId() }
        let watcher = QSFSEventsWatcher(configuration: configuration)
        let root = NSTemporaryDirectory() + UUID().uuidString
        let paths = (0..<50_000).map { root + "/\($0)" }
        let acceptedAt = Date()
        let ready = expectation(description: "bulk paths covered")
        watcher.addPaths(paths, progress: Progress(totalUnitCount: 1)) { if $0 { ready.fulfill() } }
        let submittedAt = Date()
        watcher.flushForTesting()
        wait(for: [ready], timeout: 10)
        print("Watch benchmark: paths=50000 submission_ms=\(submittedAt.timeIntervalSince(acceptedAt) * 1000) coverage_ms=\(Date().timeIntervalSince(acceptedAt) * 1000)")
        XCTAssertEqual(count, 1)
        watcher.addPaths(paths)
        watcher.flushForTesting()
        XCTAssertEqual(count, 1)
        watcher.removePaths(paths)
        watcher.flushForTesting()
        XCTAssertEqual(count, 2)
        watcher.removePaths(paths)
        watcher.flushForTesting()
        XCTAssertEqual(count, 2)
    }

    func testCoverageWaitsForSuccessfulStartAndSurvivesRetry() {
        var allowStart = false
        var configuration = QSFSEventsWatcher.Configuration()
        configuration.deliveryQueue = DispatchQueue(label: "coverage-test")
        configuration.startStream = { allowStart && FSEventStreamStart($0) }
        let watcher = QSFSEventsWatcher(configuration: configuration)
        let failed = expectation(description: "failed start")
        let covered = expectation(description: "covered after retry")
        let progress = Progress(totalUnitCount: 1)
        watcher.addPaths([NSTemporaryDirectory()], progress: progress) { success in
            if success { covered.fulfill() } else { failed.fulfill() }
        }
        watcher.flushForTesting()
        wait(for: [failed], timeout: 5)
        XCTAssertTrue(watcher.isDegraded)
        allowStart = true
        watcher.flushForTesting()
        wait(for: [covered], timeout: 5)
        XCTAssertFalse(watcher.isDegraded)
    }
}

extension QSFSEventsWatcherTests {
    func testCancellingRecursiveSubscriptionKeepsLegacyCoverageAtSameRoot() throws {
        let root = try makeTemporaryDirectory()
        var configuration = QSFSEventsWatcher.Configuration()
        configuration.deliveryQueue = DispatchQueue(label: "independent-coverage-test")
        let watcher = QSFSEventsWatcher(configuration: configuration)
        let legacyReady = expectation(description: "legacy coverage ready")
        let subscriptionReady = expectation(description: "recursive coverage ready")
        let legacy = Progress(totalUnitCount: 1)
        watcher.addPaths([root], progress: legacy) { if $0 { legacyReady.fulfill() } }
        let subscription = watcher.subscribe(path: root, handler: { _, _ in }) {
            if $0 { subscriptionReady.fulfill() }
        }
        watcher.flushForTesting()
        wait(for: [legacyReady, subscriptionReady], timeout: 5)

        subscription.cancel()
        watcher.flushForTesting()
        let stillCovered = expectation(description: "legacy coverage survives subscription cancellation")
        watcher.addPaths([root], progress: Progress(totalUnitCount: 1)) {
            if $0 { stillCovered.fulfill() }
        }
        watcher.flushForTesting()
        wait(for: [stillCovered], timeout: 5)
        XCTAssertFalse(legacy.isCancelled)
        XCTAssertFalse(watcher.isDegraded)
    }

    func testRecursiveRoutingDistinguishesStructureContentAndHistory() {
        let root = "/example/a"
        XCTAssertTrue(QSFSEventsWatcher.recursiveMatch(eventPath: "/example", flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved), root: root))
        XCTAssertTrue(QSFSEventsWatcher.recursiveMatch(eventPath: root + "/new/sub/file", flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated), root: root))
        XCTAssertFalse(QSFSEventsWatcher.recursiveMatch(eventPath: root + "/file", flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified), root: root))
        XCTAssertFalse(QSFSEventsWatcher.recursiveMatch(eventPath: "/example/ab/file", flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated), root: root))
        XCTAssertFalse(QSFSEventsWatcher.recursiveMatch(eventPath: root, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone), root: root))
        XCTAssertTrue(QSFSEventsWatcher.recursiveMatch(eventPath: "/example", flags: FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs), root: root))
    }
    func testCancellingOneRecursiveSubscriptionPreservesAnotherAtSameRoot() throws {
        let root = NSTemporaryDirectory() + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        var configuration = QSFSEventsWatcher.Configuration()
        configuration.deliveryQueue = DispatchQueue(label: "recursive-test")
        let watcher = QSFSEventsWatcher(configuration: configuration)
        let ready = expectation(description: "second subscription covered")
        let event = expectation(description: "remaining subscription receives nested creation")
        event.assertForOverFulfill = false
        let first = watcher.subscribe(path: root, handler: { _, _ in }, completion: { _ in })
        let second = watcher.subscribe(path: root, handler: { path, _ in
            if path.hasSuffix("/child/file") { event.fulfill() }
        }, completion: { if $0 { ready.fulfill() } })
        defer { second.cancel() }
        watcher.flushForTesting()
        wait(for: [ready], timeout: 5)
        first.cancel()
        watcher.flushForTesting()
        try FileManager.default.createDirectory(atPath: root + "/child", withIntermediateDirectories: true)
        try Data().write(to: URL(fileURLWithPath: root + "/child/file"))
        wait(for: [event], timeout: 5)
    }
}
