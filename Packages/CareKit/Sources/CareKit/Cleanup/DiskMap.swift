import SwiftUI
import QoLCore

/// One folder or file in the map. Small entries are merged into “other” to keep memory bounded.
final class DiskNode: Identifiable, @unchecked Sendable {
    let name: String, path: String?, isFolder: Bool
    fileprivate(set) var bytes: Int64 = 0
    fileprivate(set) var children: [DiskNode] = []
    /// Bytes of files that are not shown one by one.
    fileprivate var loose: Int64 = 0
    init(_ name: String, path: String?, isFolder: Bool, bytes: Int64 = 0) { self.name = name; self.path = path; self.isFolder = isFolder; self.bytes = bytes }
    var id: ObjectIdentifier { ObjectIdentifier(self) }

    /// `files`: list files one by one (otherwise one “Files” entry per folder). `hidden`: count items whose name starts with a dot.
    static func scan(_ root: URL, keep: Int = 40, files: Bool = true, hidden: Bool = true) -> (node: DiskNode, unreadable: Int)? {
        guard DiskScan.isDirectory(root) else { return nil }
        let top = DiskNode(root.lastPathComponent, path: root.path, isFolder: true)
        var stack = [top], links = Set<UInt64>(), blocked = 0
        DiskScan.walk(root.path) { e, info in
            if Task.isCancelled { return false }
            switch info {
            case FTS_D where e.pointee.fts_level > 0:
                let p = DiskScan.path(e), n = (p as NSString).lastPathComponent; stack.append(DiskNode(n, path: p, isFolder: true))
                if !hidden, n.hasPrefix(".") { DiskScan.skip(e) } // fts still reports leaving it, with nothing counted
            case FTS_DP where e.pointee.fts_level > 0: close(&stack, keep)
            case FTS_DNR:
                blocked += 1
                if e.pointee.fts_level > 0, stack.count > 1, stack.last?.path == DiskScan.path(e) { close(&stack, keep) } // no FTS_DP follows an unreadable folder
            case FTS_F, FTS_SL, FTS_DEFAULT:
                if !hidden, (DiskScan.path(e) as NSString).lastPathComponent.hasPrefix(".") { return true }
                let s = e.pointee.fts_statp.pointee
                if s.st_nlink > 1, !links.insert(s.st_ino).inserted { return true }
                let b = Int64(s.st_blocks) * 512
                stack[stack.count - 1].bytes += b
                if b > 0, files { let p = DiskScan.path(e); stack[stack.count - 1].children.append(DiskNode((p as NSString).lastPathComponent, path: p, isFolder: false, bytes: b)) }
                else { stack[stack.count - 1].loose += b }
                if stack[stack.count - 1].children.count > keep * 50 { trim(stack[stack.count - 1], keep * 10) }
            default: break
            }
            return true
        }
        if Task.isCancelled { return nil }
        addLoose(top); trim(top, keep)
        return (top, blocked)
    }
    private static func close(_ stack: inout [DiskNode], _ keep: Int) {
        guard stack.count > 1 else { return }
        let n = stack.removeLast(); addLoose(n); trim(n, keep)
        stack[stack.count - 1].bytes += n.bytes
        if n.bytes > 0 { stack[stack.count - 1].children.append(n) }
    }
    private static func addLoose(_ n: DiskNode) {
        if n.loose > 0 { n.children.append(DiskNode("Files", path: nil, isFolder: false, bytes: n.loose)); n.loose = 0 }
    }
    private static func trim(_ n: DiskNode, _ keep: Int) {
        n.children.sort { $0.bytes > $1.bytes }
        guard n.children.count > keep else { return }
        let rest = n.children[keep...].reduce(Int64(0)) { $0 + $1.bytes }
        n.children = Array(n.children.prefix(keep)) + [DiskNode("Smaller items", path: nil, isFolder: false, bytes: rest)]
    }
}

enum Treemap {
    /// Squarified layout: areas proportional to values, shapes close to squares. Rects are in input order.
    static func layout(_ values: [Double], in rect: CGRect) -> [CGRect] {
        let total = values.reduce(0) { $0 + max(0, $1) }
        guard total > 0, rect.width > 0, rect.height > 0 else { return values.map { _ in .zero } }
        let scale = rect.width * rect.height / total
        let order = values.indices.sorted { values[$0] > values[$1] }
        var out = [CGRect](repeating: .zero, count: values.count), free = rect, row: [Int] = [], i = 0
        func area(_ k: Int) -> Double { max(0, values[k]) * scale }
        func worst(_ r: [Int], _ side: Double) -> Double {
            let s = r.reduce(0) { $0 + area($1) }; guard s > 0, side > 0 else { return .infinity }
            let mx = r.map(area).max() ?? 0, mn = r.map(area).min() ?? 0
            return mn > 0 ? max(side * side * mx / (s * s), s * s / (side * side * mn)) : .infinity
        }
        func flush() {
            let s = row.reduce(0) { $0 + area($1) }; guard s > 0 else { row = []; return }
            if free.width >= free.height {
                let w = s / free.height; var y = free.minY
                for k in row { let h = area(k) / w; out[k] = CGRect(x: free.minX, y: y, width: w, height: h); y += h }
                free = CGRect(x: free.minX + w, y: free.minY, width: max(0, free.width - w), height: free.height)
            } else {
                let h = s / free.width; var x = free.minX
                for k in row { let w = area(k) / h; out[k] = CGRect(x: x, y: free.minY, width: w, height: h); x += w }
                free = CGRect(x: free.minX, y: free.minY + h, width: free.width, height: max(0, free.height - h))
            }
            row = []
        }
        while i < order.count, values[order[i]] > 0 {
            let side = min(free.width, free.height)
            if row.isEmpty || worst(row + [order[i]], side) <= worst(row, side) { row.append(order[i]); i += 1 } else { flush() }
        }
        flush()
        return out
    }
}

@MainActor final class DiskMap: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["disk-map.folder"] }
    enum Colors: String, Codable, CaseIterable, Identifiable { case position = "Varied", kind = "Folders and files"; var id: String { rawValue } }
    @Setting("disk-map.folder") var folder = NSHomeDirectory()
    @Setting("disk-map.detail") var detail = 40.0
    @Setting("disk-map.files") var showFiles = true
    @Setting("disk-map.hidden") var countHidden = true
    @Setting("disk-map.labels") var labels = true
    @Setting("disk-map.height") var height = 380.0
    @Setting("disk-map.colors") var colors: Colors = .position
    /// The scan options of what is on screen, so that a change can say “scan again”.
    @Published private(set) var scannedWith: [String]?
    var scanOptions: [String] { ["\(Int(detail))", "\(showFiles)", "\(countHidden)"] }
    @Published var trail: [DiskNode] = []
    @Published var busy = false
    @Published var note: String?
    private var task: Task<Void, Never>?
    private let window = CareWindow()
    init() { super.init(FeatureInfo(id: "disk-map", title: "Disk Map", summary: "Shows what fills a folder as a map. Click a folder to go into it.", icon: "square.grid.3x3.square", category: .cleanup, keywords: ["treemap", "disk usage", "storage"],
        limitations: "Folders macOS protects are counted only with Full Disk Access. Copies that share storage are counted in full.")) }
    override func stop() { task?.cancel(); task = nil; trail = []; busy = false; scannedWith = nil; window.close() }
    func scan(_ u: URL) {
        folder = u.path; task?.cancel(); busy = true; note = nil
        let keep = Int(detail), files = showFiles, hidden = countHidden, opts = scanOptions
        task = Task { [weak self] in
            let job = Task.detached(priority: .utility) { DiskNode.scan(u, keep: keep, files: files, hidden: hidden) }
            let r = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.busy = false; self.scannedWith = opts
            if let r { self.trail = [r.node]; self.note = r.unreadable > 0 ? "\(r.unreadable) folders could not be read and are not counted." : nil } else { self.trail = []; self.note = "This folder could not be read." }
        }
    }
    func cancel() { task?.cancel(); busy = false }
    override func settingsDidReset() { scannedWith = nil }
    override var settingsView: AnyView? { AnyView(DiskMapView(f: self).careControls()) }
    override var commands: [QoLCommand] { [QoLCommand(id: "disk-map.open", title: "Show Disk Map", icon: "square.grid.3x3.square") { [weak self] in
        guard let self else { return }; self.window.show("Disk Map", size: CGSize(width: 860, height: 640)) { DiskMapView(f: self) }; if self.trail.isEmpty { self.scan(URL(fileURLWithPath: self.folder)) } }] }
}
struct DiskMapView: View {
    @ObservedObject var f: DiskMap
    private let colors: [Color] = [.blue, .teal, .indigo, .purple, .orange, .pink, .green, .brown]
    var body: some View {
        SettingsGroup {
            HStack {
                Button("Scan \((f.folder as NSString).lastPathComponent)", systemImage: "square.grid.3x3.square") { f.scan(URL(fileURLWithPath: f.folder)) }.primaryAction()
                Button("Choose Folder…", systemImage: "folder") { if let u = pickFolder() { f.scan(u) } }
                Spacer()
            }.disabled(!f.isRunning || f.busy)
            if f.busy { StatusStrip("Measuring folders…", busy: true) { Button("Cancel") { f.cancel() }.glassButtonStyle() } }
            HStack(spacing: 10) {
                if let d = DiskScan.freeSpace() {
                    SummaryTile("Free on this disk of \(d.total.fileSize)", value: d.free.fileSize, symbol: "internaldrive.fill", color: .gray)
                }
                if let n = f.trail.last {
                    SummaryTile("\(n.name.isEmpty ? "/" : n.name) · \(n.children.count) items shown", value: n.bytes.fileSize, symbol: "folder.fill", color: .blue)
                }
            }.glassGroup(spacing: 10)
            if let n = f.trail.last {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(f.trail.enumerated()), id: \.offset) { i, t in
                            if i > 0 { Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary) }
                            Button(t.name.isEmpty ? "/" : t.name) { Motion.animate { f.trail = Array(f.trail.prefix(i + 1)) } }.controlSize(.small).disabled(i == f.trail.count - 1).lineLimit(1)
                        }
                    }.glassGroup(spacing: 4)
                }
                map(n).frame(height: f.height).clipShape(.rect(cornerRadius: GlassStyle.control, style: .continuous))
                    .id(n.id).transition(.opacity.combined(with: .scale(scale: 0.97)))
            } else if !f.busy { EmptyStateView("No map yet", message: "Scan a folder to see what takes up space. Click a block to go inside.", symbol: "square.grid.3x3.square").streamIn() }
            if let n = f.note { HelpText(n) }
            if let w = f.scannedWith, w != f.scanOptions, !f.trail.isEmpty { Label("Scan again to apply the changed options.", systemImage: "arrow.clockwise").font(.caption).foregroundStyle(.orange).streamIn() }
        }
        .springAnimation(value: f.trail.map(\.id))
        .springAnimation(value: f.busy)
        SettingsGroup("What to count", footer: "These apply to the next scan.") {
            SliderRow("Items per folder", value: $f.detail, in: 20...200) { "\(Int($0))" }
            SettingsRow("Show files one by one", detail: "Off: each folder's own files appear as one “Files” block.") { Toggle("Show files one by one", isOn: $f.showFiles).toggleStyle(.switch) }
            SettingsRow("Count hidden items", detail: "Files and folders whose names start with a dot, such as .git or .npm.") { Toggle("Count hidden items", isOn: $f.countHidden).toggleStyle(.switch) }
        }
        SettingsGroup("Display") {
            SettingsRow("Names and sizes on blocks", detail: "Shown where a block is big enough. Hover for details either way.") { Toggle("Names and sizes on blocks", isOn: $f.labels).toggleStyle(.switch) }
            SettingsRow("Colours") { Picker("Colours", selection: $f.colors) { ForEach(DiskMap.Colors.allCases) { Text($0.rawValue).tag($0) } }.fixedSize() }
            SliderRow("Map height", value: $f.height, in: 200...800) { "\(Int($0)) pt" }
        }
    }
    private func color(_ i: Int, _ c: DiskNode) -> Color {
        switch f.colors {
        case .position: colors[i % colors.count].mix(with: .black, by: c.isFolder ? 0.12 : 0.35)
        case .kind: c.path == nil ? Color.gray.mix(with: .black, by: 0.2) : c.isFolder ? Color.blue.mix(with: .black, by: 0.12) : Color.orange.mix(with: .black, by: 0.2)
        }
    }
    /// One treemap block: the colour with a soft top-light, like Apple's storage bars.
    private func block(_ c: Color, small: Bool) -> some View {
        let s = RoundedRectangle(cornerRadius: small ? 3 : 7, style: .continuous)
        return s.fill(c.gradient).overlay(s.strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
    }
    private func map(_ n: DiskNode) -> some View {
        GeometryReader { g in
            let r = Treemap.layout(n.children.map { Double($0.bytes) }, in: CGRect(origin: .zero, size: g.size))
            ZStack(alignment: .topLeading) {
                ForEach(Array(n.children.enumerated()), id: \.element.id) { i, c in
                    if r[i].width > 2, r[i].height > 2 {
                        Button { if c.isFolder, !c.children.isEmpty { Motion.animate { f.trail.append(c) } } } label: {
                            VStack(alignment: .leading, spacing: 0) {
                                if f.labels, r[i].width > 60, r[i].height > 32 { Text(c.name).font(.caption.bold()).lineLimit(1); Text(c.bytes.fileSize).font(.caption2).lineLimit(1) }
                            }.padding(5).frame(width: r[i].width - 2, height: r[i].height - 2, alignment: .topLeading).foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
                                .background { block(color(i, c), small: min(r[i].width, r[i].height) < 24) }
                        }.buttonStyle(.pressable).hoverLift(1).help("\(c.name)\n\(c.bytes.fileSize)").accessibilityLabel("\(c.name), \(c.bytes.fileSize)")
                            .contextMenu { if let p = c.path { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) } } }
                            .offset(x: r[i].minX, y: r[i].minY)
                    }
                }
            }
        }
    }
}
