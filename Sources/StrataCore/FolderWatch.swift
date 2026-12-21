import CoreServices
import Foundation

/// FSEvents observes nested saves and atomic replacements without polling.
public final class FolderWatch {
    private let storePath: String
    private let changed: @Sendable () -> Void
    private var stream: FSEventStreamRef?

    public init(folder: URL, changed: @escaping @Sendable () -> Void) throws {
        storePath = folder.appendingPathComponent(".strata").path
        self.changed = changed
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
        stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            { _, info, _, paths, _, _ in
                guard let info else { return }
                let watcher = Unmanaged<FolderWatch>.fromOpaque(info).takeUnretainedValue()
                let events = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as NSArray
                if events.contains(where: { item in
                    guard let path = item as? String else { return true }
                    return path != watcher.storePath && !path.hasPrefix(watcher.storePath + "/")
                }) { watcher.changed() }
            },
            &context, [folder.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.35, flags
        )
        guard let stream else { throw CocoaError(.fileReadUnknown) }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            throw CocoaError(.fileReadUnknown)
        }
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
