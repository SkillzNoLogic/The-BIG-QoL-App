import AppKit
import SwiftUI
import Vision
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import QoLCore

enum ImageTools {
    static func thumbnail(_ u: URL, max side: CGFloat) -> CGImage? {
        guard let s = CGImageSourceCreateWithURL(u as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary)
    }
    /// Full size, turned upright.
    static func load(_ d: Data) -> CGImage? {
        guard let s = CGImageSourceCreateWithData(d as CFData, nil), let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any], let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: max(w, h)] as CFDictionary)
    }
    /// Vision finds the main subjects; everything else becomes transparent.
    static func removeBackground(_ image: CGImage, crop: Bool) throws -> CGImage {
        let r = VNGenerateForegroundInstanceMaskRequest(), h = VNImageRequestHandler(cgImage: image)
        try h.perform([r])
        guard let o = r.results?.first, !o.allInstances.isEmpty else { throw FeatureError("No clear subject found in this picture") }
        let px = try o.generateMaskedImage(ofInstances: o.allInstances, from: h, croppedToInstancesExtent: crop)
        let ci = CIImage(cvPixelBuffer: px)
        guard let out = CIContext().createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: image.colorSpace?.model == .rgb ? image.colorSpace : CGColorSpace(name: CGColorSpace.sRGB)) else { throw FeatureError("The picture could not be created") }
        return out
    }
    enum Format: String, CaseIterable { case png = "PNG", jpeg = "JPEG", heic = "HEIC", tiff = "TIFF"
        var type: UTType { switch self { case .png: .png; case .jpeg: .jpeg; case .heic: .heic; case .tiff: .tiff } } }
    /// Metadata such as location is dropped because only the pixels are written.
    static func encode(_ i: CGImage, _ f: Format, quality: Double = 0.85) throws -> Data {
        let d = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(d, f.type.identifier as CFString, 1, nil) else { throw FeatureError("\(f.rawValue) is not available on this Mac") }
        CGImageDestinationAddImage(dst, i, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { throw FeatureError("The picture could not be saved") }
        return d as Data
    }
    /// Puts a cut-out on a solid colour (r, g, b from 0 to 1). nil keeps it transparent.
    static func flatten(_ i: CGImage, on rgb: (Double, Double, Double)?) -> CGImage {
        guard let rgb, let c = CGContext(data: nil, width: i.width, height: i.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return i }
        c.setFillColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1); c.fill(CGRect(x: 0, y: 0, width: i.width, height: i.height))
        c.draw(i, in: CGRect(x: 0, y: 0, width: i.width, height: i.height)); return c.makeImage() ?? i
    }
    static func fit(_ w: Int, _ h: Int, longest: Int) -> (Int, Int) {
        guard longest > 0, max(w, h) > longest else { return (w, h) }
        let k = Double(longest) / Double(max(w, h)); return (max(1, Int((Double(w) * k).rounded())), max(1, Int((Double(h) * k).rounded())))
    }
    static func resize(_ i: CGImage, longest: Int) -> CGImage {
        let (w, h) = fit(i.width, i.height, longest: longest)
        guard w != i.width || h != i.height, let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return i }
        c.interpolationQuality = .high; c.draw(i, in: CGRect(x: 0, y: 0, width: w, height: h)); return c.makeImage() ?? i
    }
}

@MainActor final class BackgroundRemoverFeature: Feature {
    @Setting("bg-remove.crop") var crop = false
    @Setting("bg-remove.format") var format = "PNG"
    @Setting("bg-remove.longest") var longest = 0.0
    @Setting("bg-remove.quality") var quality = 0.85
    @Setting("bg-remove.fill") var fill = CutoutFill.transparent
    @Setting("bg-remove.suffix") var suffix = "no background"
    @Setting("bg-remove.outputFolder") var outputFolder = ""
    @Setting("bg-remove.reveal") var reveal = false
    @Setting("bg-remove.startInConvert") var startInConvert = false
    @Published private(set) var result: NSImage?
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    private var resultData: Data?
    private let panel = PanelHost(closesOnBlur: false)
    init() { super.init(FeatureInfo(id: "bg-remove", title: "Background Remover", summary: "Cuts out the subject of a picture and saves a transparent PNG, on this Mac. Also converts, shrinks and strips location data from pictures.", icon: "person.and.background.dotted", category: .productivity, keywords: ["image", "photo", "transparent", "convert", "heic", "resize"], limitations: "Works best with one clear subject. Originals are never changed; results are saved next to them.")) }
    override func stop() { panel.close(); result = nil; resultData = nil }
    func show() { panel.show(CGSize(width: 420, height: 400)) { ImageToolsPanel(f: self, convert: startInConvert, close: { [weak self] in self?.panel.close() }) } }

    func removeBackground(_ urls: [URL]) {
        let crop = crop, rgb = fill.rgb
        batch(urls, suffix: suffix.trimmed.nilIfEmpty ?? "no background", ext: "png") { try ImageTools.encode(ImageTools.flatten(ImageTools.removeBackground($0, crop: crop), on: rgb), .png) }
    }
    /// Results go next to the original unless the user chose a folder.
    nonisolated static func destination(for u: URL, folder: String) -> URL { folder.isEmpty ? u.deletingLastPathComponent() : URL(fileURLWithPath: folder, isDirectory: true) }
    func convert(_ urls: [URL]) { let f = ImageTools.Format(rawValue: format) ?? .png, l = Int(longest), q = quality; batch(urls, suffix: l > 0 ? "\(l) px" : "converted", ext: f.type.preferredFilenameExtension ?? "png") { try ImageTools.encode(ImageTools.resize($0, longest: l), f, quality: q) } }
    private func batch(_ urls: [URL], suffix: String, ext: String, _ work: @escaping @Sendable (CGImage) throws -> Data) {
        guard !busy, !urls.isEmpty else { return }
        busy = true; message = nil
        let folder = outputFolder
        Task {
            defer { busy = false }
            var saved: [URL] = [], errors: [String] = [], last: Data?
            for u in urls {
                let r: Result<(URL, Data), Error> = await Task.detached(priority: .userInitiated) {
                    Result {
                        guard let i = ImageTools.load(try Data(contentsOf: u)) else { throw FeatureError("“\(u.lastPathComponent)” is not a picture") }
                        let d = try work(i), out = NoteStore.unique("\(u.deletingPathExtension().lastPathComponent) (\(suffix))", in: Self.destination(for: u, folder: folder), ext: ext)
                        try d.write(to: out, options: .withoutOverwriting); return (out, d)
                    }
                }.value
                switch r { case .success(let (o, d)): saved.append(o); last = d; case .failure(let e): errors.append(e.localizedDescription) }
            }
            if let last { resultData = last; result = NSImage(data: last) }
            if reveal, !saved.isEmpty, !Settings.isTesting { NSWorkspace.shared.activateFileViewerSelecting(saved) }
            message = errors.first ?? "Saved \(saved.count == 1 ? saved[0].lastPathComponent : "\(saved.count) pictures")"
            if !panel.isOpen { Toast.show(message!, icon: errors.isEmpty ? "checkmark.circle" : "exclamationmark.triangle") }
        }
    }
    func fromClipboard() {
        let pb = NSPasteboard.general
        if let f = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !f.isEmpty { removeBackground(f); return }
        guard let d = pb.data(forType: .png) ?? pb.data(forType: .tiff) else { Toast.show("Copy a picture first", icon: "photo"); return }
        let crop = crop, rgb = fill.rgb; busy = true
        Task {
            defer { busy = false }
            let r: Result<Data, Error> = await Task.detached(priority: .userInitiated) { Result { guard let i = ImageTools.load(d) else { throw FeatureError("This is not a picture") }; return try ImageTools.encode(ImageTools.flatten(ImageTools.removeBackground(i, crop: crop), on: rgb), .png) } }.value
            switch r { case .success(let x): resultData = x; result = NSImage(data: x); copy(); case .failure(let e): message = e.localizedDescription; Toast.show(e.localizedDescription, icon: "exclamationmark.triangle") }
        }
    }
    func copy() { guard let resultData else { return }; NSPasteboard.general.clearContents(); NSPasteboard.general.setData(resultData, forType: .png); Toast.show("Picture copied") }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "bg-remove.open", title: "Remove Background…", icon: "person.and.background.dotted") { [weak self] in self?.show() },
         QoLCommand(id: "bg-remove.clipboard", title: "Remove Background From Clipboard Picture", icon: "doc.on.clipboard") { [weak self] in self?.fromClipboard() },
         QoLCommand(id: "bg-remove.selection", title: "Remove Background From Finder Selection", icon: "folder") { [weak self] in Task { do { self?.removeBackground(try await TextBridge.finderSelection()) } catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") } } }]
    }
    override var settingsView: AnyView? { AnyView(ImageToolsSettings(f: self)) }
}
struct ImageToolsSettings: View {
    @ObservedObject var f: BackgroundRemoverFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Background") {
                Toggle("Crop to the subject", isOn: $f.crop)
                SettingsRow("Behind the subject") { Picker("", selection: $f.fill) { ForEach(CutoutFill.allCases, id: \.self) { Text($0.rawValue) } }.frame(width: 130) }
                Button("Open Window", systemImage: "macwindow") { f.show() }.glassButtonStyle(prominent: true).disabled(!f.isRunning)
            }
            SettingsGroup("Saving", footer: "Originals are never changed. Existing files are never replaced.") {
                SettingsRow("Save to", detail: f.outputFolder.isEmpty ? "Next to the original" : f.outputFolder.replacingOccurrences(of: NSHomeDirectory(), with: "~")) {
                    HStack { Button("Choose…", systemImage: "folder") { if let u = pickFiles(folders: true, multiple: false).first { f.outputFolder = u.path } }.glassButtonStyle(); if !f.outputFolder.isEmpty { Button("Next to Original") { f.outputFolder = "" }.glassButtonStyle() } }.glassGroup()
                }
                SettingsRow("Name ending", detail: "“Photo (\(f.suffix)).png”") { TextField("no background", text: $f.suffix).textFieldStyle(.roundedBorder).frame(width: 150) }
                Toggle("Show results in Finder", isOn: $f.reveal)
                SettingsRow("Window opens on") { GlassTabs(items: [false, true], selection: $f.startInConvert, title: { $0 ? "Convert" : "Remove Background" }).accessibilityLabel("Window opens on") }
            }
            SettingsGroup("Convert") {
                SettingsRow("Format") { Picker("Format", selection: $f.format) { ForEach(ImageTools.Format.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) } }.frame(width: 110) }
                SliderRow("Longest side", value: $f.longest, in: 0...4000) { $0 < 1 ? "Keep" : "\(Int($0)) px" }
                SliderRow("Quality", value: $f.quality, in: 0.3...1) { "\(Int($0 * 100)) %" }
            }
        }
    }
}
struct ImageToolsPanel: View {
    @ObservedObject var f: BackgroundRemoverFeature
    @State var convert = false
    let close: () -> Void
    @State private var over = false
    private func go(_ u: [URL]) { convert ? f.convert(u) : f.removeBackground(u) }
    var body: some View {
        VStack(spacing: 10) {
            HStack { GlassTabs(items: [false, true], selection: $convert, title: { $0 ? "Convert to \(f.format)" : "Remove Background" }, icon: { $0 ? "arrow.triangle.2.circlepath" : "person.crop.rectangle" }); Spacer(minLength: 4); CloseButton(action: close).keyboardShortcut(.cancelAction) }
            ZStack {
                if let r = f.result { Image(nsImage: r).resizable().scaledToFit().padding(8).frame(maxWidth: .infinity, maxHeight: .infinity).background(Checkerboard().clipShape(.rect(cornerRadius: GlassStyle.card, style: .continuous))).transition(.scale(scale: 0.96).combined(with: .opacity)).onDrag { NSItemProvider(object: r) } }
                else { DropZone(text: "Drop pictures here or click to choose", icon: "photo.badge.arrow.down", over: over).onTapGesture { go(pickFiles()) } }
                if f.busy { ProgressView().padding().glassCard(radius: GlassStyle.control).transition(.scale(scale: 0.9).combined(with: .opacity)) }
            }.springAnimation(value: f.result).springAnimation(value: f.busy).onFileDrop($over, go)
            if let m = f.message { Text(m).font(.caption).foregroundStyle(.secondary).lineLimit(2).transition(.opacity) }
            HStack {
                HStack { Button("Choose…", systemImage: "folder") { go(pickFiles()) }.glassButtonStyle(); Button("From Clipboard", systemImage: "doc.on.clipboard") { f.fromClipboard() }.glassButtonStyle() }.glassGroup()
                Spacer(); Button("Copy", systemImage: "doc.on.doc") { f.copy() }.glassButtonStyle(prominent: true).disabled(f.result == nil)
            }
        }.padding(16).springAnimation(value: f.message)
    }
}
enum CutoutFill: String, Codable, CaseIterable { case transparent = "Transparent", white = "White", black = "Black", grey = "Light grey"
    var rgb: (Double, Double, Double)? { switch self { case .transparent: nil; case .white: (1, 1, 1); case .black: (0, 0, 0); case .grey: (0.93, 0.93, 0.93) } }
}
struct Checkerboard: View { var body: some View { Canvas { c, s in let n: CGFloat = 10; for y in 0...Int(s.height / n) { for x in 0...Int(s.width / n) where (x + y) % 2 == 0 { c.fill(Path(CGRect(x: CGFloat(x) * n, y: CGFloat(y) * n, width: n, height: n)), with: .color(.gray.opacity(0.25))) } } } } }
