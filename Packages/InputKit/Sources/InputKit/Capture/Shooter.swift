import AppKit
import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers
import QoLCore

struct Shot: @unchecked Sendable { var image: CGImage; var scale: CGFloat; var date = Date() }

enum ShotMath {
    /// Where each display goes on one canvas (pixels, top-left origin) at the highest scale.
    static func stitch(_ displays: [(frame: CGRect, scale: CGFloat)]) -> (size: CGSize, rects: [CGRect]) {
        guard let k = displays.map(\.scale).max() else { return (.zero, []) }
        let u = displays.dropFirst().reduce(displays[0].frame) { $0.union($1.frame) }
        return (CGSize(width: u.width * k, height: u.height * k),
                displays.map { CGRect(x: ($0.frame.minX - u.minX) * k, y: ($0.frame.minY - u.minY) * k, width: $0.frame.width * k, height: $0.frame.height * k) })
    }
    /// Part of a display in its own points with the origin at the top left, snapped to whole pixels and clipped.
    static func sourceRect(_ cocoa: CGRect, screen: CGRect, scale: CGFloat) -> CGRect {
        let r = cocoa.intersection(screen)
        guard !r.isNull else { return .zero }
        func snap(_ v: CGFloat) -> CGFloat { (v * scale).rounded() / scale }
        let x = snap(r.minX - screen.minX), y = snap(screen.maxY - r.maxY)
        return CGRect(x: x, y: y, width: snap(r.maxX - screen.minX) - x, height: snap(screen.maxY - r.minY) - y)
    }
    /// The picture at one pixel per point, as on a non-Retina display. Unchanged when it already is.
    static func atOneX(_ s: Shot) -> Shot {
        guard s.scale > 1 else { return s }
        let w = max(1, Int((CGFloat(s.image.width) / s.scale).rounded())), h = max(1, Int((CGFloat(s.image.height) / s.scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: s.image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return s }
        ctx.interpolationQuality = .high
        ctx.draw(s.image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let i = ctx.makeImage() else { return s }
        return Shot(image: i, scale: 1, date: s.date)
    }
}

@MainActor enum Shooter {
    private static func content() async throws -> SCShareableContent { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
    private static func config(_ w: CGFloat, _ h: CGFloat, cursor: Bool) -> SCStreamConfiguration {
        let c = SCStreamConfiguration(); c.width = max(1, Int(w.rounded())); c.height = max(1, Int(h.rounded())); c.showsCursor = cursor; c.captureResolution = .best
        return c
    }
    static func area(_ cocoa: CGRect?, on s: NSScreen, cursor: Bool = false) async throws -> Shot {
        let id = s.displayID, frame = s.frame, k = s.backingScaleFactor
        guard let d = try await content().displays.first(where: { $0.displayID == id }) else { throw FeatureError("The display is no longer available.") }
        let r = ShotMath.sourceRect(cocoa ?? frame, screen: frame, scale: k)
        guard r.width >= 1, r.height >= 1 else { throw FeatureError("The selected area is not on a connected display.") }
        let c = config(r.width * k, r.height * k, cursor: cursor)
        if cocoa != nil { c.sourceRect = r }
        return Shot(image: try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: d, excludingWindows: []), configuration: c), scale: k)
    }
    static func window(_ id: CGWindowID, shadow: Bool) async throws -> Shot {
        guard let w = try await content().windows.first(where: { $0.windowID == id }) else { throw FeatureError("The window has closed.") }
        let f = SCContentFilter(desktopIndependentWindow: w), k = CGFloat(f.pointPixelScale)
        let c = config(f.contentRect.width * k, f.contentRect.height * k, cursor: false); c.ignoreShadowsSingleWindow = !shadow
        return Shot(image: try await SCScreenshotManager.captureImage(contentFilter: f, configuration: c), scale: k)
    }
    static func all() async throws -> Shot {
        let screens = NSScreen.screens
        var shots: [Shot] = []
        for s in screens { shots.append(try await area(nil, on: s)) }
        let (size, rects) = ShotMath.stitch(screens.map { (Screens.toQuartz($0.frame), $0.backingScaleFactor) })
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw FeatureError("Not enough memory for the picture.") }
        ctx.interpolationQuality = .high
        for (s, r) in zip(shots, rects) { ctx.draw(s.image, in: CGRect(x: r.minX, y: size.height - r.maxY, width: r.width, height: r.height)) }
        guard let i = ctx.makeImage() else { throw FeatureError("The picture could not be created.") }
        return Shot(image: i, scale: screens.map(\.backingScaleFactor).max() ?? 1)
    }
}

enum ImageFile {
    enum Format: String, Codable, CaseIterable {
        case png, jpg, heic
        var type: UTType { switch self { case .png: .png; case .jpg: .jpeg; case .heic: .heic } }
    }
    static func data(_ s: Shot, _ f: Format, quality: Double = 0.9) -> Data? {
        let d = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(d, f.type.identifier as CFString, 1, nil) else { return nil }
        // The resolution makes Retina pictures open at their real size.
        let p: [CFString: Any] = [kCGImagePropertyDPIWidth: 72 * s.scale, kCGImagePropertyDPIHeight: 72 * s.scale, kCGImageDestinationLossyCompressionQuality: min(max(quality, 0.1), 1)]
        CGImageDestinationAddImage(dest, s.image, p as CFDictionary)
        return CGImageDestinationFinalize(dest) ? d as Data : nil
    }
    static func name(_ prefix: String, _ date: Date, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = timeZone; f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let p = prefix.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return (p.isEmpty ? "Screenshot" : p) + " " + f.string(from: date)
    }
    static func write(_ s: Shot, _ f: Format, to folder: URL, prefix: String = "Screenshot", quality: Double = 0.9) throws -> URL {
        guard let d = data(s, f, quality: quality) else { throw FeatureError("The picture could not be encoded.") }
        let u = FinderFiles.uniqueURL(in: folder, base: name(prefix, s.date), ext: f.rawValue) { FileManager.default.fileExists(atPath: $0.path) }
        try d.write(to: u, options: .withoutOverwriting); return u
    }
    static func tempFolder() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("BigQoL-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u
    }
}
