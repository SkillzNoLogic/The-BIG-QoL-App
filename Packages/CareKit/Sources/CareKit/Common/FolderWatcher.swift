import Foundation
import CoreServices

/// FSEvents on a few folders, coalesced. Calls back on the main thread. Stops when told to or when released.
@MainActor final class FolderWatcher {
    private final class Box { let call: ([String]) -> Void; init(_ c: @escaping ([String]) -> Void) { call = c } }
    private var stream: FSEventStreamRef?
    init?(_ paths: [String], latency: TimeInterval = 2, _ handler: @escaping @MainActor ([String]) -> Void) {
        let existing = paths.filter { FileManager.default.fileExists(atPath: $0) }
        guard !existing.isEmpty else { return nil }
        let box = Box { p in MainActor.assumeIsolated { handler(p) } }
        // The stream retains the box through these callbacks, so no callback can outlive it.
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
            retain: { p in p.map { UnsafeRawPointer(Unmanaged<AnyObject>.fromOpaque($0).retain().toOpaque()) } },
            release: { p in if let p { Unmanaged<AnyObject>.fromOpaque(p).release() } }, copyDescription: nil)
        let s = withExtendedLifetime(box) {
            FSEventStreamCreate(nil, { _, info, _, paths, _, _ in
                guard let info, let p = unsafeBitCast(paths, to: NSArray.self) as? [String] else { return }
                Unmanaged<Box>.fromOpaque(info).takeUnretainedValue().call(p)
            }, &ctx, existing as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot))
        }
        guard let s else { return nil }
        FSEventStreamSetDispatchQueue(s, .main)
        guard FSEventStreamStart(s) else { FSEventStreamInvalidate(s); FSEventStreamRelease(s); return nil }
        stream = s
    }
    func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s); stream = nil
    }
    deinit { if let s = stream { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s) } }
}
