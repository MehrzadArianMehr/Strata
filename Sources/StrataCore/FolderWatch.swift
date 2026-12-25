import CoreServices
import Foundation

/// Tells which paths in a folder change, without polling.
public final class FolderWatch {
    /// The changed paths, or nil when everything has to be looked at again.
    public typealias Changed = @Sendable (Set<String>?) -> Void
    private let folder: String, store: String
    private let changed: Changed
    private var stream: FSEventStreamRef?

    /// `changed` runs on the main queue.
    public init(folder: URL, changed: @escaping Changed) throws {
        let folder = History.real(folder).path
        self.folder = folder
        store = folder + "/" + History.storeName
        self.changed = changed
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot
        stream = FSEventStreamCreate(kCFAllocatorDefault, { _, info, count, paths, flags, _ in
            guard let info else { return }
            let paths = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            Unmanaged<FolderWatch>.fromOpaque(info).takeUnretainedValue().report(paths, Array(UnsafeBufferPointer(start: flags, count: count)))
        }, &context, [folder] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, FSEventStreamCreateFlags(flags))
        guard let stream else { throw CocoaError(.fileReadUnknown) }
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            throw CocoaError(.fileReadUnknown)
        }
    }

    private func report(_ paths: [String], _ flags: [FSEventStreamEventFlags]) {
        // Set when events were dropped, or the folder itself moved or came back.
        let lost = kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount
        var found = Set<String>()
        for (path, flag) in zip(paths, flags) {
            if Int(flag) & lost != 0 { return changed(nil) }
            // The folder itself says nothing: what changed in it has a path of its own.
            if path != folder, path != store, !path.hasPrefix(store + "/") { found.insert(path) }
        }
        if !found.isEmpty { changed(found) }
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
