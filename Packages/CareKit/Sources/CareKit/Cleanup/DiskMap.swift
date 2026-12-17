import SwiftUI
import QoLCore

/// One folder or file in the map. Small entries are merged into “other” to keep memory bounded.
final class DiskNode: Identifiable, @unchecked Sendable {
    let name: String, path: String?, isFolder: Bool
    fileprivate(set) var bytes: Int64 = 0
    fileprivate(set) var children: [DiskNode] = []
    init(_ name: String, path: String?, isFolder: Bool, bytes: Int64 = 0) { self.name = name; self.path = path; self.isFolder = isFolder; self.bytes = bytes }
    var id: ObjectIdentifier { ObjectIdentifier(self) }

    static func scan(_ root: URL, keep: Int = 40) -> (node: DiskNode, unreadable: Int)? {
        guard DiskScan.isDirectory(root) else { return nil }
        let top = DiskNode(root.lastPathComponent, path: root.path, isFolder: true)
        var stack = [top], links = Set<UInt64>(), blocked = 0
        DiskScan.walk(root.path) { e, info in
            if Task.isCancelled { return false }
            switch info {
            case FTS_D where e.pointee.fts_level > 0:
                let p = DiskScan.path(e); stack.append(DiskNode((p as NSString).lastPathComponent, path: p, isFolder: true))
            case FTS_DP where e.pointee.fts_level > 0: close(&stack, keep)
            case FTS_DNR:
                blocked += 1
                if e.pointee.fts_level > 0, stack.count > 1, stack.last?.path == DiskScan.path(e) { close(&stack, keep) } // no FTS_DP follows an unreadable folder
            case FTS_F, FTS_SL, FTS_DEFAULT:
                let s = e.pointee.fts_statp.pointee
                if s.st_nlink > 1, !links.insert(s.st_ino).inserted { return true }
                let b = Int64(s.st_blocks) * 512
                stack[stack.count - 1].bytes += b
                if b > 0 { let p = DiskScan.path(e); stack[stack.count - 1].children.append(DiskNode((p as NSString).lastPathComponent, path: p, isFolder: false, bytes: b)) }
                if stack[stack.count - 1].children.count > keep * 50 { trim(stack[stack.count - 1], keep * 10) }
            default: break
            }
            return true
        }
        if Task.isCancelled { return nil }
        trim(top, keep)
        return (top, blocked)
    }
    private static func close(_ stack: inout [DiskNode], _ keep: Int) {
        guard stack.count > 1 else { return }
        let n = stack.removeLast(); trim(n, keep)
        stack[stack.count - 1].bytes += n.bytes
        if n.bytes > 0 { stack[stack.count - 1].children.append(n) }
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
    @Setting("disk-map.folder") var folder = NSHomeDirectory()
    @Published var trail: [DiskNode] = []
    @Published var busy = false
    @Published var note: String?
    private var task: Task<Void, Never>?
    private let window = CareWindow()
    init() { super.init(FeatureInfo(id: "disk-map", title: "Disk Map", summary: "Shows what fills a folder as a map. Click a folder to go into it.", icon: "square.grid.3x3.square", category: .cleanup, keywords: ["treemap", "disk usage", "storage"],
        limitations: "Folders macOS protects are counted only with Full Disk Access. Copies that share storage are counted in full.")) }
    override func stop() { task?.cancel(); task = nil; trail = []; busy = false; window.close() }
    func scan(_ u: URL) {
        folder = u.path; task?.cancel(); busy = true; note = nil
        task = Task { [weak self] in
            let job = Task.detached(priority: .utility) { DiskNode.scan(u) }
            let r = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.busy = false
            if let r { self.trail = [r.node]; self.note = r.unreadable > 0 ? "\(r.unreadable) folders could not be read and are not counted." : nil } else { self.trail = []; self.note = "This folder could not be read." }
        }
    }
    func cancel() { task?.cancel(); busy = false }
    override var settingsView: AnyView? { AnyView(DiskMapView(f: self)) }
    override var commands: [QoLCommand] { [QoLCommand(id: "disk-map.open", title: "Show Disk Map", icon: "square.grid.3x3.square") { [weak self] in
        guard let self else { return }; self.window.show("Disk Map", size: CGSize(width: 860, height: 640)) { DiskMapView(f: self) }; if self.trail.isEmpty { self.scan(URL(fileURLWithPath: self.folder)) } }] }
}
struct DiskMapView: View {
    @ObservedObject var f: DiskMap
    private let colors: [Color] = [.blue, .teal, .indigo, .purple, .orange, .pink, .green, .brown]
    var body: some View {
        SettingsGroup {
            HStack {
                Button("Choose Folder…") { if let u = pickFolder() { f.scan(u) } }
                Button("Scan \((f.folder as NSString).lastPathComponent)") { f.scan(URL(fileURLWithPath: f.folder)) }
                if f.busy { ProgressView().controlSize(.small); Button("Cancel") { f.cancel() } }
                Spacer()
                if let d = DiskScan.freeSpace() { Text("\(d.free.fileSize) free of \(d.total.fileSize)").foregroundStyle(.secondary) }
            }.disabled(!f.isRunning)
            if let n = f.trail.last {
                HStack(spacing: 4) {
                    ForEach(Array(f.trail.enumerated()), id: \.offset) { i, t in
                        if i > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary) }
                        Button(t.name.isEmpty ? "/" : t.name) { f.trail = Array(f.trail.prefix(i + 1)) }.buttonStyle(.link).disabled(i == f.trail.count - 1).lineLimit(1)
                    }
                    Spacer(); Text(n.bytes.fileSize).bold().monospacedDigit()
                }
                map(n).frame(height: 380)
            } else if !f.busy { Text("Choose a folder to see what takes up space.").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 80) }
            if let n = f.note { Text(n).font(.caption).foregroundStyle(.secondary) }
        }
    }
    private func map(_ n: DiskNode) -> some View {
        GeometryReader { g in
            let r = Treemap.layout(n.children.map { Double($0.bytes) }, in: CGRect(origin: .zero, size: g.size))
            ZStack(alignment: .topLeading) {
                ForEach(Array(n.children.enumerated()), id: \.element.id) { i, c in
                    if r[i].width > 2, r[i].height > 2 {
                        Button { if c.isFolder, !c.children.isEmpty { f.trail.append(c) } } label: {
                            VStack(alignment: .leading, spacing: 0) {
                                if r[i].width > 60, r[i].height > 32 { Text(c.name).font(.caption.bold()).lineLimit(1); Text(c.bytes.fileSize).font(.caption2).lineLimit(1) }
                            }.padding(4).frame(width: r[i].width - 2, height: r[i].height - 2, alignment: .topLeading).foregroundStyle(.white)
                                .background(colors[i % colors.count].mix(with: .black, by: c.isFolder ? 0.3 : 0.5), in: .rect(cornerRadius: 3))
                        }.buttonStyle(.plain).help("\(c.name)\n\(c.bytes.fileSize)").accessibilityLabel("\(c.name), \(c.bytes.fileSize)")
                            .contextMenu { if let p = c.path { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) } } }
                            .offset(x: r[i].minX, y: r[i].minY)
                    }
                }
            }
        }
    }
}
