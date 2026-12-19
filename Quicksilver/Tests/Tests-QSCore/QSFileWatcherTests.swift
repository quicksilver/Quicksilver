//
//  QSFileWatcherTests.swift
//  QSCoreTests
//

import Darwin
import XCTest
@testable import QSCore

final class QSFileWatcherTests: XCTestCase {
    private static let write = UInt32(NOTE_WRITE)
    private static let delete = UInt32(NOTE_DELETE)
    private static let rename = UInt32(NOTE_RENAME)
    private static let attrib = UInt32(NOTE_ATTRIB)

    private final class Recorder: NSObject, QSFileWatcherDelegate {
        var onEvents: ((String, UInt32) -> Void)?
        var onThread: ((Bool) -> Void)?

        func fileWatcher(_ watcher: QSFileWatcher, didReceiveEvents events: UInt32, forPath path: String) {
            onThread?(Thread.isMainThread)
            onEvents?(path, events)
        }
    }

    private var watcher = QSFileWatcher()
    private let recorder = Recorder()
    private var log: [(path: String, events: UInt32)] = []
    private var waiters: [(path: String, bits: UInt32, expectation: XCTestExpectation)] = []

    override func setUp() {
        super.setUp()
        watcher.delegate = recorder
        recorder.onEvents = { [unowned self] path, events in
            self.log.append((path, events))
            for waiter in self.waiters where waiter.path == path && events & waiter.bits != 0 {
                waiter.expectation.fulfill()
            }
        }
        addTeardownBlock { [watcher] in watcher.removeAllPaths() }
    }

    private func makeTemporaryDirectory() throws -> String {
        let base = QSFSEventsWatcher.canonicalPath(NSTemporaryDirectory())
        let dir = (base as NSString).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        return dir
    }

    /// Fulfilled once an event on `path` whose bits include `bits` has been delivered.
    private func expectEvent(on path: String, containing bits: UInt32) -> XCTestExpectation {
        let received = expectation(description: "event \(bits) on \(path)")
        received.assertForOverFulfill = false
        if log.contains(where: { $0.path == path && $0.events & bits != 0 }) {
            received.fulfill()
        }
        waiters.append((path, bits, received))
        return received
    }

    private func eventsLogged(on path: String) -> UInt32 {
        log.filter { $0.path == path }.reduce(0) { $0 | $1.events }
    }

    private func create(_ name: String, in dir: String) -> String {
        let path = (dir as NSString).appendingPathComponent(name)
        FileManager.default.createFile(atPath: path, contents: Data())
        return path
    }

    /// Lets events from earlier activity arrive, so they cannot be mistaken for what happens next.
    private func waitForQuiet(_ seconds: TimeInterval = 1.5) {
        let quiet = expectation(description: "no more events")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { quiet.fulfill() }
        wait(for: [quiet], timeout: seconds + 5)
    }

    func testNumberOfWatchedPathsTracksAddsReaddsAndRemoves() throws {
        let dir = try makeTemporaryDirectory()
        let other = (dir as NSString).appendingPathComponent("other")
        XCTAssertEqual(watcher.numberOfWatchedPaths, 0)
        watcher.addPath(dir)
        XCTAssertEqual(watcher.numberOfWatchedPaths, 1)
        watcher.addPath(dir)
        XCTAssertEqual(watcher.numberOfWatchedPaths, 1)
        watcher.addPath(other)
        XCTAssertEqual(watcher.numberOfWatchedPaths, 2)
        watcher.removePath(dir)
        XCTAssertEqual(watcher.numberOfWatchedPaths, 1)
        watcher.removeAllPaths()
        XCTAssertEqual(watcher.numberOfWatchedPaths, 0)
    }

    // MARK: event translation

    func testCreationFlagsAreReportedAsWrite() {
        for flag in [kFSEventStreamEventFlagItemCreated, kFSEventStreamEventFlagItemCloned] {
            XCTAssertNotEqual(
                QSFileWatcher.events(forFlags: UInt32(flag), pathExists: true) & Self.write,
                0
            )
        }
    }

    // MARK: delivery

    func testDeletingWatchedFilePostsDelete() throws {
        let dir = try makeTemporaryDirectory()
        let file = create("f", in: dir)
        watcher.addPath(file)
        watcher.flushForTesting()
        let received = expectEvent(on: file, containing: Self.delete)
        try FileManager.default.removeItem(atPath: file)
        wait(for: [received], timeout: 5)
    }

    func testRenamingWatchedFilePostsRenameForOldPath() throws {
        let dir = try makeTemporaryDirectory()
        let file = create("f", in: dir)
        watcher.addPath(file)
        watcher.flushForTesting()
        let received = expectEvent(on: file, containing: Self.rename)
        try FileManager.default.moveItem(atPath: file, toPath: file + "-moved")
        wait(for: [received], timeout: 5)
    }

    func testChangingModeOfWatchedFilePostsAttributeChange() throws {
        let dir = try makeTemporaryDirectory()
        let file = create("f", in: dir)
        XCTAssertEqual(chmod(file, 0o644), 0)
        watcher.addPath(file)
        watcher.flushForTesting()
        let received = expectEvent(on: file, containing: Self.attrib)
        XCTAssertEqual(chmod(file, 0o600), 0)
        wait(for: [received], timeout: 5)
    }

    func testCreatingWatchedFilePostsWrite() throws {
        let dir = try makeTemporaryDirectory()
        let file = (dir as NSString).appendingPathComponent("f")
        watcher.addPath(file)
        watcher.flushForTesting()
        let received = expectEvent(on: file, containing: Self.write)
        FileManager.default.createFile(atPath: file, contents: nil)
        wait(for: [received], timeout: 5)
    }

    func testRecreatingEmptyWatchedDirectoryPostsWrite() throws {
        let dir = try makeTemporaryDirectory()
        watcher.addPath(dir)
        watcher.flushForTesting()
        let deleted = expectEvent(on: dir, containing: Self.delete)
        try FileManager.default.removeItem(atPath: dir)
        wait(for: [deleted], timeout: 5)

        log.removeAll()
        let written = expectEvent(on: dir, containing: Self.write)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: false)
        wait(for: [written], timeout: 5)
    }

    func testChangeRightAfterAddPathIsReported() throws {
        let dir = try makeTemporaryDirectory()
        watcher.addPath(dir)
        let received = expectEvent(on: dir, containing: Self.write)
        _ = create("child", in: dir)
        wait(for: [received], timeout: 5)
    }

    func testSymlinkCreatedInWatchedDirectoryPostsWrite() throws {
        let dir = try makeTemporaryDirectory()
        let target = try makeTemporaryDirectory()
        watcher.addPath(dir)
        watcher.flushForTesting()

        // A positive baseline first. A late creation event for `dir` itself would otherwise
        // satisfy the real expectation below.
        let baseline = expectEvent(on: dir, containing: Self.write)
        _ = create("baseline", in: dir)
        wait(for: [baseline], timeout: 5)
        waitForQuiet()
        log.removeAll()
        waiters.removeAll()

        let received = expectEvent(on: dir, containing: Self.write)
        try FileManager.default.createSymbolicLink(
            atPath: (dir as NSString).appendingPathComponent("link"),
            withDestinationPath: target
        )
        wait(for: [received], timeout: 5)
    }

    func testPathIsNotToldAboutEventsOutsideItsMask() throws {
        let narrow = try makeTemporaryDirectory()
        let sentinel = try makeTemporaryDirectory()
        watcher.addPath(narrow, notifyingAbout: Self.delete)
        watcher.addPath(sentinel)
        watcher.flushForTesting()

        _ = create("child", in: narrow)
        let received = expectEvent(on: sentinel, containing: Self.write)
        _ = create("child", in: sentinel)
        wait(for: [received], timeout: 5)

        XCTAssertEqual(eventsLogged(on: narrow), 0)
    }

    func testRemovedPathPostsNothing() throws {
        let removed = try makeTemporaryDirectory()
        let sentinel = try makeTemporaryDirectory()
        watcher.addPath(removed)
        watcher.addPath(sentinel)
        watcher.flushForTesting()
        watcher.removePath(removed)

        _ = create("child", in: removed)
        let received = expectEvent(on: sentinel, containing: Self.write)
        _ = create("child", in: sentinel)
        wait(for: [received], timeout: 5)

        XCTAssertEqual(eventsLogged(on: removed), 0)
    }

    func testDelegateIsCalledOnTheGivenQueue() throws {
        let queue = DispatchQueue(label: "QSFileWatcherTests.delivery")
        let queueWatcher = QSFileWatcher(deliveryQueue: queue)
        queueWatcher.delegate = recorder
        var onMainThread: Bool?
        recorder.onThread = { onMainThread = $0 }
        let dir = try makeTemporaryDirectory()
        queueWatcher.addPath(dir)
        let received = expectEvent(on: dir, containing: Self.write)
        _ = create("child", in: dir)
        wait(for: [received], timeout: 5)
        queue.sync {}
        XCTAssertEqual(onMainThread, false)
    }

    // MARK: file descriptors

    private func openFileDescriptorCount() -> Int? {
        let size = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(size))
        let used = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, &buffer, size)
        guard used > 0, used < size else { return nil }
        return Int(used) / MemoryLayout<proc_fdinfo>.size
    }

    func testOpenFileDescriptorCountCountsLiveDescriptors() {
        var matched = false
        for _ in 0..<5 where !matched {
            guard let before = openFileDescriptorCount() else { return XCTFail("count unavailable") }
            let descriptor = open("/dev/null", O_RDONLY)
            XCTAssertGreaterThanOrEqual(descriptor, 0)
            let whileOpen = openFileDescriptorCount()
            close(descriptor)
            matched = whileOpen == before + 1
        }
        XCTAssertTrue(matched)
    }

    func testWatchingManyPathsUsesBoundedFileDescriptors() throws {
        let root = try makeTemporaryDirectory()
        let before = try XCTUnwrap(openFileDescriptorCount())

        watcher.addPath(root)
        for index in 0..<256 {
            let path = (root as NSString).appendingPathComponent(String(index))
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
            watcher.addPath(path)
        }
        XCTAssertEqual(watcher.numberOfWatchedPaths, 257)
        watcher.flushForTesting()

        let changed = (root as NSString).appendingPathComponent("0")
        let received = expectEvent(on: changed, containing: Self.write)
        _ = create("probe", in: changed)
        wait(for: [received], timeout: 5)

        let after = try XCTUnwrap(openFileDescriptorCount())
        XCTAssertLessThan(after - before, 32)
    }

    func testWatchingUnrelatedDirectoriesUsesBoundedFileDescriptors() throws {
        // Each directory is its own stream root, unlike testWatchingManyPathsUsesBoundedFileDescriptors,
        // where every path sits under one root.
        let parent = try makeTemporaryDirectory()
        var directories: [String] = []
        for index in 0..<10 {
            let directory = (parent as NSString).appendingPathComponent("sibling-\(index)/leaf")
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            directories.append(directory)
        }
        let before = try XCTUnwrap(openFileDescriptorCount())

        for directory in directories {
            watcher.addPath(directory)
        }
        watcher.flushForTesting()
        let received = expectEvent(on: directories[9], containing: Self.write)
        _ = create("probe", in: directories[9])
        wait(for: [received], timeout: 5)

        let after = try XCTUnwrap(openFileDescriptorCount())
        XCTAssertLessThan(after - before, 16)
    }

    func testRegisteringManyPathsIsFast() throws {
        let root = try makeTemporaryDirectory()
        let paths = (0..<1000).map { (root as NSString).appendingPathComponent("dir-\($0)") }
        let start = Date()
        for path in paths {
            watcher.addPath(path)
        }
        watcher.flushForTesting()
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 2)
    }

    func testRepeatedRebuildsDoNotLeakFileDescriptors() throws {
        let first = try makeTemporaryDirectory()
        let second = try makeTemporaryDirectory()
        watcher.addPath(first)
        watcher.flushForTesting()

        func rebuildOnce() {
            watcher.addPath(second)
            watcher.flushForTesting()
            watcher.removePath(second)
            watcher.flushForTesting()
        }

        let before = try XCTUnwrap(openFileDescriptorCount())
        for _ in 0..<30 {
            rebuildOnce()
        }
        let after = try XCTUnwrap(openFileDescriptorCount())
        XCTAssertLessThan(after - before, 4)
    }

    func testIsDegradedWhenTheStreamCannotStart() throws {
        let dir = try makeTemporaryDirectory()
        let failing = QSFileWatcher(configuration: .init(retryDelay: 3600, startStream: { _ in false }))
        addTeardownBlock { failing.removeAllPaths() }
        XCTAssertFalse(failing.isDegraded)
        failing.addPath(dir)
        failing.flushForTesting()
        XCTAssertTrue(failing.isDegraded)
    }

    func testWatchedDirectorySurvivesBeingRenamedAwayAndRecreated() throws {
        let parent = try makeTemporaryDirectory()
        let dir = (parent as NSString).appendingPathComponent("watched")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: false)
        watcher.addPath(dir)
        watcher.flushForTesting()

        let renamed = expectEvent(on: dir, containing: Self.rename)
        try FileManager.default.moveItem(atPath: dir, toPath: dir + "-moved")
        wait(for: [renamed], timeout: 5)

        log.removeAll()
        waiters.removeAll()
        let recreated = expectEvent(on: dir, containing: Self.write)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: false)
        wait(for: [recreated], timeout: 5)

        // A later change, after everything has gone quiet, must still be seen.
        waitForQuiet()
        log.removeAll()
        waiters.removeAll()
        let changed = expectEvent(on: dir, containing: Self.write)
        _ = create("child", in: dir)
        wait(for: [changed], timeout: 5)
    }
}
