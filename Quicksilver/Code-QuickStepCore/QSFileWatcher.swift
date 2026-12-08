//
//  QSFileWatcher.swift
//  Quicksilver
//

import CoreServices
import Darwin
import Foundation

@objc public protocol QSFileWatcherDelegate: AnyObject {
    /// `events` is a combination of `NOTE_DELETE`, `NOTE_WRITE`, `NOTE_RENAME` and `NOTE_ATTRIB`.
    @objc(fileWatcher:didReceiveEvents:forPath:)
    func fileWatcher(_ watcher: QSFileWatcher, didReceiveEvents events: UInt32, forPath path: String)
}

/// Watches files and directories and reports changes as kqueue-style `NOTE_*` events.
///
/// This has the interface that `VDKQueue` had, but is built on FSEvents (see `QSFSEventsWatcher`),
/// so it does not hold a file descriptor open for each watched path.
/// A path does not have to exist to be watched, and stays watched if it is deleted and recreated.
@objcMembers
public final class QSFileWatcher: NSObject, QSFSEventsWatcherDelegate {
    public static let allEvents = UInt32(NOTE_DELETE | NOTE_WRITE | NOTE_RENAME | NOTE_ATTRIB)

    public weak var delegate: QSFileWatcherDelegate?

    private let backend: QSFSEventsWatcher
    private let lock = NSLock()
    /// Watched path -> the events its delegate wants to hear about. Guarded by `lock`.
    private var masks: [String: UInt32] = [:]

    /// - Parameter deliveryQueue: The queue the delegate is called on.
    ///   A delegate that does slow work, such as rescanning a catalog, should not use the main queue.
    public convenience init(deliveryQueue: DispatchQueue = .main) {
        var configuration = QSFSEventsWatcher.Configuration()
        configuration.deliveryQueue = deliveryQueue
        self.init(configuration: configuration)
    }

    init(configuration: QSFSEventsWatcher.Configuration) {
        backend = QSFSEventsWatcher(configuration: configuration)
        super.init()
        backend.delegate = self
    }

    public var numberOfWatchedPaths: Int {
        lock.lock()
        defer { lock.unlock() }
        return masks.count
    }

    /// True while the file system watcher could not start, so watched paths may be missing events.
    public var isDegraded: Bool {
        backend.isDegraded
    }

    /// Like VDKQueue, adding a path that is already watched changes nothing, not even its events.
    public func addPath(_ path: String, notifyingAbout events: UInt32 = QSFileWatcher.allEvents) {
        _ = addPaths([path], notifyingAbout: events, coverage: nil)
    }

    /// Completion reports active coverage (or a failed start); cancellation suppresses later delivery.
    @discardableResult
    public func addPaths(_ paths: [String], notifyingAbout events: UInt32,
                         coverage: ((Bool) -> Void)?) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        lock.lock()
        defer { lock.unlock() }
        for var path in paths where !path.isEmpty {
            path.makeContiguousUTF8()
            if masks[path] == nil {
                masks[path] = events
            }
        }
        backend.addPaths(paths.filter { !$0.isEmpty }, progress: progress, completion: coverage)
        return progress
    }

    public func removePath(_ path: String) { removePaths([path]) }

    public func removePaths(_ paths: [String]) {
        lock.lock()
        defer { lock.unlock() }
        let removed = paths.filter { masks.removeValue(forKey: $0) != nil }
        if !removed.isEmpty { backend.removePaths(removed) }
    }

    /// Root-scale recursive events for catalog subscribers, independent of legacy path masks.
    public func subscribe(toPath path: String, handler: @escaping (String, UInt32) -> Void,
                          coverage: @escaping (Bool) -> Void) -> Progress {
        backend.subscribe(path: path, handler: handler, completion: coverage)
    }

    public func removeAllPaths() {
        lock.lock()
        defer { lock.unlock() }
        masks.removeAll()
        backend.removeAllPaths()
    }

    func fileSystemWatcherDidReceiveEvent(atPath path: String, flags: FSEventStreamEventFlags) {
        lock.lock()
        let mask = masks[path]
        lock.unlock()
        guard let mask = mask else {
            return
        }

        let events = Self.events(forFlags: flags, pathExists: FileManager.default.fileExists(atPath: path)) & mask
        if events != 0 {
            delegate?.fileWatcher(self, didReceiveEvents: events, forPath: path)
        }
    }

    /// Translates FSEvents flags for a watched path into `NOTE_*` events.
    /// `NOTE_EXTEND`, `NOTE_LINK` and `NOTE_REVOKE` have no reliable FSEvents equivalent, so they are never reported.
    static func events(forFlags flags: FSEventStreamEventFlags, pathExists: Bool) -> UInt32 {
        func has(_ flag: Int) -> Bool {
            flags & FSEventStreamEventFlags(flag) != 0
        }

        var events: UInt32 = 0
        if has(kFSEventStreamEventFlagItemRemoved) {
            events |= UInt32(NOTE_DELETE)
        }
        if has(kFSEventStreamEventFlagItemRenamed) {
            // A rename is reported at both the old and the new path.
            // Something moved into place at a watched path is a change to it, not a rename of it.
            events |= UInt32(pathExists ? NOTE_WRITE : NOTE_RENAME)
        }
        // A path that appears, whether created or cloned, has changed as far as a watcher can tell.
        if has(kFSEventStreamEventFlagItemCreated)
            || has(kFSEventStreamEventFlagItemCloned)
            || has(kFSEventStreamEventFlagItemModified) {
            events |= UInt32(NOTE_WRITE)
        }
        if has(kFSEventStreamEventFlagItemInodeMetaMod)
            || has(kFSEventStreamEventFlagItemFinderInfoMod)
            || has(kFSEventStreamEventFlagItemChangeOwner)
            || has(kFSEventStreamEventFlagItemXattrMod) {
            events |= UInt32(NOTE_ATTRIB)
        }
        return events
    }

    /// Performs any pending change to the watched paths immediately.
    func flushForTesting() {
        backend.flushForTesting()
    }
}
