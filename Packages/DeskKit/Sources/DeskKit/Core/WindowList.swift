import AppKit
import ScreenCaptureKit
import QoLCore

/// A window as the window server sees it. Bounds use the top-left origin.
struct WindowInfo: Equatable, Identifiable {
    var id: CGWindowID, pid: pid_t, app: String, title: String, bounds: CGRect, layer: Int, onScreen: Bool, alpha: Double
    init(id: CGWindowID, pid: pid_t, app: String = "", title: String = "", bounds: CGRect = .zero, layer: Int = 0, onScreen: Bool = true, alpha: Double = 1) {
        self.id = id; self.pid = pid; self.app = app; self.title = title; self.bounds = bounds
        self.layer = layer; self.onScreen = onScreen; self.alpha = alpha
    }
    init?(_ d: [String: Any]) {
        guard let id = (d[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
              let pid = (d[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              let b = d[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b) else { return nil }
        self.init(id: id, pid: pid, app: d[kCGWindowOwnerName as String] as? String ?? "", title: d[kCGWindowName as String] as? String ?? "",
                  bounds: r, layer: (d[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0,
                  onScreen: (d[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false,
                  alpha: (d[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1)
    }
}

enum WindowList {
    /// Front to back. About 0.5 ms for the on-screen list.
    static func all(onScreenOnly: Bool = true) -> [WindowInfo] {
        let o: CGWindowListOption = onScreenOnly ? [.optionOnScreenOnly, .excludeDesktopElements] : [.optionAll, .excludeDesktopElements]
        return (CGWindowListCopyWindowInfo(o, kCGNullWindowID) as? [[String: Any]] ?? []).compactMap(WindowInfo.init)
    }
    static func bounds(of id: CGWindowID) -> CGRect? {
        (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first.flatMap(WindowInfo.init)?.bounds
    }
    static func topmost(at p: CGPoint, in list: [WindowInfo], excluding me: pid_t = getpid()) -> WindowInfo? {
        // Anything of a higher layer (menu, Dock, panel) covering the point hides the window beneath it.
        guard let w = list.first(where: { $0.bounds.contains(p) && $0.alpha > 0.01 && !($0.layer != 0 && isOverlay($0)) }) else { return nil }
        return w.layer == 0 && w.pid != me ? w : nil
    }
    /// Full-display transparent helpers (Dock, wallpaper, other utilities' overlays) must not count as obstacles.
    private static func isOverlay(_ w: WindowInfo) -> Bool { w.bounds.width > 1000 && w.bounds.height > 600 || w.layer < 0 }

    /// Whether a window of `pid` covers a whole display: native full screen or a borderless game.
    static func coversDisplay(pid: pid_t, windows: [WindowInfo], displays: [CGRect]) -> Bool {
        windows.contains { w in w.pid == pid && w.layer == 0 && w.onScreen && displays.contains { $0.equalTo(w.bounds) } }
    }

    // MARK: Spaces

    private typealias Connection = @convention(c) () -> Int32
    private typealias SpacesFor = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias Capture = @convention(c) (Int32, UnsafePointer<UInt32>, Int32, UInt32) -> Unmanaged<CFArray>?
    private static let connection = Private.symbol("CGSMainConnectionID", as: Connection.self)
    private static let spacesFor = Private.symbol("CGSCopySpacesForWindows", as: SpacesFor.self)
    private static let capture = Private.symbol("CGSHWCaptureWindowList", as: Capture.self)

    private typealias ActiveSpace = @convention(c) (Int32) -> UInt64
    private static let spaceGetter = Private.symbol("CGSGetActiveSpace", as: ActiveSpace.self)
    static var activeSpace: UInt64? { connection.flatMap { c in spaceGetter.map { $0(c()) } } }

    /// Closed windows linger in the window list without belonging to any Space. nil when the API is gone.
    static func isOnSomeSpace(_ id: CGWindowID) -> Bool? {
        guard let connection, let spacesFor else { return nil }
        return !((spacesFor(connection(), 7, [NSNumber(value: id)] as CFArray)?.takeRetainedValue() as? [Any]) ?? []).isEmpty
    }
    /// Works for windows on other Spaces, which ScreenCaptureKit refuses. Blocks: call off the main thread.
    static func privateCapture(_ id: CGWindowID) -> CGImage? {
        guard let connection, let capture, CGPreflightScreenCaptureAccess() else { return nil }
        var i = id
        return (capture(connection(), &i, 1, (1 << 11) | (1 << 8))?.takeRetainedValue() as? [CGImage])?.first
    }
}

/// Everything the switcher and Dock previews need to know about one window.
struct WindowItem: Identifiable, Equatable {
    var id: CGWindowID, pid: pid_t, app: String, bundleID: String, title: String
    var minimized = false, otherSpace = false, hidden = false
    var bounds: CGRect = .zero
}

enum WindowCatalog {
    struct AppRef { let pid: pid_t, name: String, bundleID: String, hidden: Bool }
    struct AXInfo: Equatable { var id: CGWindowID, title: String, minimized: Bool, standard: Bool, frame: CGRect }

    @MainActor static func apps(only: String? = nil) -> [AppRef] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != getpid() }
            .map { AppRef(pid: $0.processIdentifier, name: $0.localizedName ?? "", bundleID: $0.bundleIdentifier ?? "", hidden: $0.isHidden) }
            .filter { only == nil || $0.bundleID == only }
    }

    /// Blocks (AX): call off the main thread. Asks all apps in parallel so that one hung app costs a single timeout.
    static func load(_ apps: [AppRef]) -> [WindowItem] {
        let cg = WindowList.all(onScreenOnly: false).filter { $0.layer == 0 }
        var ax = [[AXInfo]](repeating: [], count: apps.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: apps.count) { i in
            let found = AX.windows(apps[i].pid).compactMap { w -> AXInfo? in
                guard let id = w.id else { return nil }
                return AXInfo(id: id, title: w.title, minimized: w.isMinimized, standard: w.isStandard || w.subrole == kAXDialogSubrole, frame: w.frame ?? .zero)
            }
            lock.lock(); ax[i] = found; lock.unlock()
        }
        let byPID = Dictionary(uniqueKeysWithValues: zip(apps.map(\.pid), ax))
        return merge(apps: apps, cg: cg, ax: byPID, onSpace: { WindowList.isOnSomeSpace($0) ?? false })
    }

    /// On-screen windows front to back, then the rest. AX knows the current Space and minimised windows;
    /// the window server also knows other Spaces but lists closed ones too, hence `onSpace`.
    static func merge(apps: [AppRef], cg: [WindowInfo], ax: [pid_t: [AXInfo]], onSpace: (CGWindowID) -> Bool) -> [WindowItem] {
        let ref = Dictionary(apps.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [WindowItem] = [], seen = Set<CGWindowID>()
        for w in cg.filter(\.onScreen) + cg.filter({ !$0.onScreen }) {
            guard let a = ref[w.pid], seen.insert(w.id).inserted else { continue }
            let known = ax[w.pid]?.first { $0.id == w.id }
            if let known {
                guard known.standard else { continue }
                out.append(WindowItem(id: w.id, pid: w.pid, app: a.name, bundleID: a.bundleID, title: known.title.isEmpty ? w.title : known.title,
                                      minimized: known.minimized, hidden: a.hidden, bounds: w.bounds))
            } else if !w.onScreen, w.bounds.width > 100, w.bounds.height > 80, w.alpha > 0.01, !w.title.isEmpty, onSpace(w.id) {
                out.append(WindowItem(id: w.id, pid: w.pid, app: a.name, bundleID: a.bundleID, title: w.title,
                                      otherSpace: !a.hidden, hidden: a.hidden, bounds: w.bounds))
            }
        }
        return out
    }
}

/// Window pictures, newest kept so that minimised windows still show something.
@MainActor final class Thumbnails: ObservableObject {
    @Published private(set) var images: [CGWindowID: CGImage] = [:]
    private var task: Task<Void, Never>?

    func load(_ items: [WindowItem], maxSize: CGSize = CGSize(width: 480, height: 320)) {
        task?.cancel()
        let ids = Set(items.map(\.id))
        images = images.filter { ids.contains($0.key) }
        guard !Settings.isTesting, Permissions.shared.isGranted(.screenRecording), !items.isEmpty else { return }
        task = Task { [weak self] in
            let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            let windows = Dictionary((content?.windows ?? []).map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
            for item in items {
                if Task.isCancelled { return }
                var img: CGImage?
                if !item.minimized, !item.otherSpace, !item.hidden, let w = windows[item.id] { img = await Self.shot(w, maxSize) }
                if img == nil { img = await Self.fallback(item.id, maxSize) }
                if Task.isCancelled { return }
                if let img { self?.images[item.id] = img }
            }
        }
    }
    func cancel() { task?.cancel(); task = nil }
    func clear() { cancel(); images = [:] }

    private static func shot(_ w: SCWindow, _ maxSize: CGSize) async -> CGImage? {
        let s = SnapMath.fit(w.frame.size, in: maxSize)
        guard s.width >= 1, s.height >= 1 else { return nil }
        let c = SCStreamConfiguration()
        c.width = Int(s.width * 2); c.height = Int(s.height * 2); c.showsCursor = false; c.ignoreShadowsSingleWindow = true
        let image: CGImage? = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: c)
        return image
    }
    private static func fallback(_ id: CGWindowID, _ maxSize: CGSize) async -> CGImage? {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: WindowList.privateCapture(id).flatMap { scale($0, maxSize) }) }
        }
    }
    nonisolated private static func scale(_ i: CGImage, _ maxSize: CGSize) -> CGImage? {
        let s = SnapMath.fit(CGSize(width: i.width, height: i.height), in: CGSize(width: maxSize.width * 2, height: maxSize.height * 2))
        guard let c = CGContext(data: nil, width: max(1, Int(s.width)), height: max(1, Int(s.height)), bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.interpolationQuality = .medium
        c.draw(i, in: CGRect(x: 0, y: 0, width: c.width, height: c.height))
        return c.makeImage()
    }
}
