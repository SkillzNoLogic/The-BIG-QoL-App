import AppKit
import SwiftUI
import CryptoKit
import UniformTypeIdentifiers
import QoLCore

/// HTTPS peers use self-signed certificates whose SHA-256 is the fingerprint they announce. Anything else is refused.
final class LocalSendTrust: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    let fingerprint: String?; let progress: @Sendable (Int64) -> Void
    init(_ f: String?, progress: @escaping @Sendable (Int64) -> Void = { _ in }) { fingerprint = f; self.progress = progress }
    static func matches(_ der: Data, _ f: String) -> Bool { SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined() == f.lowercased().replacingOccurrences(of: ":", with: "") }
    func urlSession(_ s: URLSession, didReceive c: URLAuthenticationChallenge, completionHandler done: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard c.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust, let t = c.protectionSpace.serverTrust else { done(.performDefaultHandling, nil); return }
        guard let cert = (SecTrustCopyCertificateChain(t) as? [SecCertificate])?.first, let fingerprint, Self.matches(SecCertificateCopyData(cert) as Data, fingerprint) else { done(.cancelAuthenticationChallenge, nil); return }
        done(.useCredential, URLCredential(trust: t))
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, didSendBodyData n: Int64, totalBytesSent t: Int64, totalBytesExpectedToSend e: Int64) { progress(t) }
}

enum LocalSendClient {
    struct PinNeeded: Error {}
    private static func call(_ peer: LocalSend.Peer, _ path: String, _ q: [(String, String)] = [], body: Data?, timeout: TimeInterval = 10) async throws -> (Int, Data) {
        guard let u = peer.url(path, q) else { throw FeatureError("Invalid address") }
        var r = URLRequest(url: u); r.httpMethod = "POST"; r.httpBody = body ?? Data(); r.timeoutInterval = timeout
        if body != nil { r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let s = URLSession(configuration: .ephemeral, delegate: LocalSendTrust(peer.device.fingerprint), delegateQueue: nil); defer { s.finishTasksAndInvalidate() }
        let (d, resp) = try await s.data(for: r); return ((resp as? HTTPURLResponse)?.statusCode ?? 0, d)
    }
    static func register(_ me: LocalSend.Device, at p: LocalSend.Peer) async throws -> LocalSend.Device {
        let (c, d) = try await call(p, "/register", body: JSONEncoder().encode(me), timeout: 4)
        guard c == 200 else { throw FeatureError("HTTP \(c)") }; return try JSONDecoder().decode(LocalSend.Device.self, from: d)
    }
    /// Returns nil when the receiver says nothing needs to be transferred.
    static func prepare(_ me: LocalSend.Device, _ files: [LocalSend.File], to p: LocalSend.Peer, pin: String?) async throws -> LocalSend.Prepared? {
        let body = try JSONEncoder().encode(LocalSend.Prepare(info: me, files: Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })))
        let (c, d) = try await call(p, "/prepare-upload", pin.map { [("pin", $0)] } ?? [], body: body, timeout: 300)
        switch c {
        case 200: return try JSONDecoder().decode(LocalSend.Prepared.self, from: d)
        case 204: return nil
        case 401: throw PinNeeded()
        case 403: throw FeatureError("\(p.device.alias) declined")
        case 409: throw FeatureError("\(p.device.alias) is busy with another transfer")
        case 429: throw FeatureError("Too many attempts; try again later")
        default: throw FeatureError("\(p.device.alias) answered HTTP \(c)")
        }
    }
    static func upload(_ u: URL, _ f: LocalSend.File, _ s: LocalSend.Prepared, to p: LocalSend.Peer, progress: @escaping @Sendable (Int64) -> Void) async throws {
        guard let token = s.files[f.id] else { return }   // the receiver did not want this one
        guard let url = p.url("/upload", [("sessionId", s.sessionId), ("fileId", f.id), ("token", token)]) else { throw FeatureError("Invalid address") }
        var r = URLRequest(url: url); r.httpMethod = "POST"; r.timeoutInterval = 60; r.setValue(f.fileType, forHTTPHeaderField: "Content-Type")
        let c = URLSessionConfiguration.ephemeral; c.timeoutIntervalForResource = 6 * 3600
        let ses = URLSession(configuration: c, delegate: LocalSendTrust(p.device.fingerprint, progress: progress), delegateQueue: nil); defer { ses.finishTasksAndInvalidate() }
        let (_, resp) = try await ses.upload(for: r, fromFile: u)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw FeatureError("“\(f.fileName)” was not accepted (HTTP \(code))") }
    }
    static func cancel(_ id: String, at p: LocalSend.Peer) async { _ = try? await call(p, "/cancel", [("sessionId", id)], body: nil, timeout: 5) }
}

@MainActor final class LocalSendFeature: Feature {
    /// This Mac's identity towards paired devices: kept when the options are reset.
    override var keysKeptOnReset: Set<String> { ["localsend.fingerprint"] }
    @Setting("localsend.alias") var alias = Host.current().localizedName ?? "Mac"
    @Setting("localsend.receive") var receive = true
    @Setting("localsend.folder") var folder = NSHomeDirectory() + "/Downloads"
    @Setting("localsend.fingerprint") var fingerprint = LocalSendReceiver.random()
    @Setting("localsend.reveal") var reveal = false
    @Setting("localsend.notify") var notify = true
    @Setting("localsend.maxIncomingMB") var maxIncomingMB = 0.0
    @Setting("localsend.encryptedOnly") var encryptedOnly = false
    private var arrived: [URL] = []
    /// Devices offered for sending.
    var shownPeers: [LocalSend.Peer] { encryptedOnly ? peers.filter(\.isHTTPS) : peers }
    @Published private(set) var peers: [LocalSend.Peer] = []
    @Published private(set) var status: String?
    @Published private(set) var progress: Double?
    @Published var files: [URL] = []
    static let pinKey = "localsend.pin"
    private var server: LocalSendServer?, discovery: LocalSendDiscovery?, task: Task<Void, Never>?, sending: Task<Void, Never>?
    private let panel = PanelHost(closesOnBlur: false)

    init() {
        super.init(FeatureInfo(id: "localsend", title: "LocalSend", summary: "Sends files to and receives files from LocalSend apps on phones and computers in the same network. Every incoming transfer asks first.", icon: "wifi", category: .integrations, risk: .caution, maturity: .beta, keywords: ["share", "airdrop", "android", "windows", "transfer"],
            limitations: "Receiving uses plain HTTP, so use it only in networks you trust; sending to devices which offer HTTPS is encrypted and checked against their fingerprint. macOS asks for access to the local network. The LocalSend app itself cannot run at the same time on this Mac."))
    }
    private var me: LocalSend.Device { .init(alias: alias, version: LocalSend.version, deviceModel: "Mac", deviceType: "desktop", fingerprint: fingerprint, port: Int(LocalSend.port), protocol: "http", download: false) }

    override func start() throws {
        guard !Settings.isTesting else { return }
        Settings.save(fingerprint, "localsend.fingerprint")   // keep the generated identity
        let d = LocalSendDiscovery(); d.heard = { [weak self] x, ip in Task { @MainActor in self?.heard(x, ip) } }
        try d.start(); discovery = d
        let s = LocalSendServer(device: me, directory: URL(fileURLWithPath: folder), events: .init(
            accept: { [weak self] p, ip in await self?.ask(p, ip) ?? false },
            registered: { [weak self] x, ip in Task { @MainActor in self?.add(x, ip) } },
            progress: { [weak self] _, n, t in Task { @MainActor in self?.progress = t > 0 ? Double(n) / Double(t) : nil } },
            received: { [weak self] u in Task { @MainActor in self?.status = "Received \(u.lastPathComponent)"; self?.arrived.append(u) } },
            failed: { [weak self] m in Task { @MainActor in self?.status = m; self?.progress = nil } },
            ended: { [weak self] ok in Task { @MainActor in self?.finished(ok) } }))
        s.receiver.enabled = receive; s.receiver.pin = Keychain.get(Self.pinKey) ?? ""
        server = s
        task = Task { [weak self] in
            // After a restart the old listener may need a moment to release the port.
            do { do { _ = try await s.start(port: LocalSend.port) } catch is CancellationError { return } catch { try await Task.sleep(for: .seconds(1)); _ = try await s.start(port: LocalSend.port) } } catch is CancellationError { return } catch { self?.fail("\(error.localizedDescription). Is the LocalSend app open?"); return }
            while !Task.isCancelled { guard let self else { return }; self.discovery?.announce(self.me); self.peers.removeAll { Date().timeIntervalSince($0.seen) > 180 }; try? await Task.sleep(for: .seconds(60)) }
        }
    }
    private func finished(_ ok: Bool) {
        progress = nil
        let got = arrived; arrived = []
        if notify { Toast.show(ok ? "Files received in \((folder as NSString).lastPathComponent)" : "The sender cancelled", icon: "wifi") }
        if ok, reveal, !got.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(got) }
    }
    /// Incoming transfers above the limit (in MB; 0 = none) are declined without asking.
    static func tooLarge(_ bytes: Int64, limitMB: Double) -> Bool { limitMB > 0 && Double(bytes) > limitMB * 1_000_000 }
    override func stop() { task?.cancel(); task = nil; sending?.cancel(); server?.stop(); server = nil; discovery?.stop(); discovery = nil; panel.close(); peers = []; progress = nil; status = nil }
    func restart() { if isRunning { stop(); do { try start() } catch { fail(error.localizedDescription) } } }

    private func add(_ d: LocalSend.Device, _ ip: String) {
        guard d.fingerprint != fingerprint else { return }
        let p = LocalSend.Peer(device: d, host: ip)
        if let i = peers.firstIndex(where: { $0.id == p.id }) { peers[i] = p } else { peers.append(p) }
    }
    private func heard(_ d: LocalSend.Device, _ ip: String) {
        guard d.fingerprint != fingerprint else { return }
        add(d, ip); guard d.announce == true else { return }
        let m = me, p = LocalSend.Peer(device: d, host: ip), disc = discovery
        Task { do { _ = try await LocalSendClient.register(m, at: p) } catch { disc?.announce(m, reply: true) } }
    }
    private func ask(_ p: LocalSend.Prepare, _ ip: String) async -> Bool {
        let names = p.files.values.map { LocalSend.safeFileName($0.fileName) }.sorted(), size = p.files.values.reduce(Int64(0)) { $0.addingReportingOverflow($1.size).partialValue }
        let free = (try? URL(fileURLWithPath: folder).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? .max
        if Self.tooLarge(size, limitMB: maxIncomingMB) { Toast.show("Declined \(size.fileSize) from \(p.info.alias.prefix(40)): over your limit", icon: "wifi.exclamationmark"); return false }
        guard size < free else { Toast.show("Not enough space to receive files from \(p.info.alias.prefix(40))", icon: "externaldrive.badge.exclamationmark"); return false }
        return confirm("Receive \(names.count == 1 ? "“\(names[0])”" : "\(names.count) files") from \(p.info.alias.prefix(60))?", "\(names.prefix(6).joined(separator: "\n"))\(names.count > 6 ? "\n…" : "")\n\n\(size.fileSize), from \(ip). Saved in \(folder.replacingOccurrences(of: NSHomeDirectory(), with: "~")).", button: "Accept", destructive: false)
    }

    func send(_ urls: [URL], to p: LocalSend.Peer) {
        guard sending == nil else { return }
        let m = me
        let report: @MainActor (Double) -> Void = { [weak self] in if self?.sending != nil { self?.progress = $0 } }
        sending = Task {
            defer { sending = nil; progress = nil }
            let list = await Task.detached { LocalSend.expand(urls) }.value
            let pairs = list.enumerated().compactMap { i, u in LocalSend.describe(u, id: "f\(i)").map { (u, $0) } }
            guard !pairs.isEmpty else { status = "Nothing to send"; return }
            let total = max(1, pairs.reduce(Int64(0)) { $0 + $1.1.size })
            var session: LocalSend.Prepared?
            do {
                status = "Waiting for \(p.device.alias)…"
                var pin: String?
                while true {
                    do { session = try await LocalSendClient.prepare(m, pairs.map(\.1), to: p, pin: pin); break }
                    catch is LocalSendClient.PinNeeded { guard let x = askText("PIN for \(p.device.alias)", pin == nil ? "This device asks for a PIN." : "That PIN was not accepted.", secure: true, button: "Send"), !x.isEmpty else { status = "Cancelled"; return }; pin = x }
                }
                guard let s = session else { status = "\(p.device.alias) already has these files"; return }
                var before: Int64 = 0
                for (u, f) in pairs {
                    status = "Sending \(f.fileName)"; let b = before
                    try await LocalSendClient.upload(u, f, s, to: p) { n in Task { @MainActor in report(Double(b + n) / Double(total)) } }
                    before += f.size
                }
                status = "Sent \(pairs.count) file\(pairs.count == 1 ? "" : "s") to \(p.device.alias)"; files = []
            } catch {
                if let s = session { await LocalSendClient.cancel(s.sessionId, at: p) }
                status = Task.isCancelled ? "Cancelled" : error.localizedDescription
            }
        }
    }
    func cancelSending() { sending?.cancel() }
    var isSending: Bool { sending != nil }
    func addManually() {
        guard let h = askText("Address of the Device", "The IP address shown in LocalSend, for example 192.168.1.20", button: "Add")?.trimmed, !h.isEmpty else { return }
        Task {
            // Without an announcement only HTTP can be tried: an HTTPS certificate could not be checked against anything.
            let p = LocalSend.Peer(device: .init(alias: h, port: Int(LocalSend.port), protocol: "http"), host: h)
            do { add(try await LocalSendClient.register(me, at: p), h) } catch { status = "No answer over HTTP at \(h). Devices with encryption on appear by themselves." }
        }
    }
    func show(_ urls: [URL] = []) { if !urls.isEmpty { files = urls }; discovery?.announce(me); panel.show(CGSize(width: 420, height: 380)) { LocalSendPanel(f: self, close: { [weak self] in self?.panel.close() }) } }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "localsend.send", title: "Send Files With LocalSend", icon: "wifi") { [weak self] in self?.show() },
         QoLCommand(id: "localsend.send-selection", title: "Send Finder Selection With LocalSend", icon: "wifi") { [weak self] in Task { do { self?.show(try await TextBridge.finderSelection()) } catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") } } }]
    }
    override var settingsView: AnyView? { AnyView(LocalSendSettings(f: self)) }
}

/// Accepts files dropped from Finder and other apps.
struct FileDrop: ViewModifier {
    @Binding var over: Bool; let done: ([URL]) -> Void
    func body(content: Content) -> some View {
        content.onDrop(of: [.fileURL], isTargeted: $over) { items in
            let g = DispatchGroup(); let box = Collected()
            for i in items { g.enter(); _ = i.loadObject(ofClass: URL.self) { u, _ in if let u, u.isFileURL { box.add(u) }; g.leave() } }
            g.notify(queue: .main) { if !box.urls.isEmpty { done(box.urls) } }
            return !items.isEmpty
        }
    }
    private final class Collected: @unchecked Sendable { private let l = NSLock(); private(set) var urls: [URL] = []; func add(_ u: URL) { l.withLock { urls.append(u) } } }
}
extension View { func onFileDrop(_ over: Binding<Bool>, _ done: @escaping ([URL]) -> Void) -> some View { modifier(FileDrop(over: over, done: done)) } }

struct DropZone: View {
    let text: String, icon: String; let over: Bool
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: GlassStyle.card, style: .continuous)
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 26, weight: .regular)).symbolRenderingMode(.hierarchical)
                .symbolEffect(.bounce, value: over)
            Text(text).font(.callout).multilineTextAlignment(.center)
        }
        .foregroundStyle(over ? Color.accentColor : .secondary).padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassSurface(shape, tint: over ? .accentColor : nil, interactive: true)
        .overlay(shape.strokeBorder(style: .init(lineWidth: 1.2, dash: [6, 4])).foregroundStyle(over ? Color.accentColor : .secondary.opacity(0.35)).padding(5))
        .scaleEffect(over && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1.02 : 1)
        .springAnimation(value: over)
        .contentShape(shape)
    }
}
struct LocalSendPanel: View {
    @ObservedObject var f: LocalSendFeature; let close: () -> Void
    @State private var over = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader(title: "LocalSend", symbol: "paperplane.fill", color: .teal) { CloseButton(action: close).keyboardShortcut(.cancelAction) }
            DropZone(text: f.files.isEmpty ? "Drop files here" : f.files.count == 1 ? f.files[0].lastPathComponent : "\(f.files.count) items", icon: "arrow.up.doc", over: over).frame(height: 90).onFileDrop($over) { f.files = $0 }.onTapGesture { f.files = pickFiles() }
            HStack { Text("Devices").font(.subheadline.weight(.semibold)); Spacer(); Button("Add by Address…", systemImage: "plus") { f.addManually() }.glassButtonStyle().controlSize(.small) }
            if f.shownPeers.isEmpty {
                Group {
                    if f.peers.isEmpty { EmptyStateView("Looking for devices…", message: "Open LocalSend on the other device.", symbol: "wifi").symbolEffect(.variableColor.iterative, options: .repeating) }
                    else { EmptyStateView("No encrypted devices", message: "Only unencrypted devices were found. Turn off “Only offer encrypted devices” in settings to see them.", symbol: "lock.slash") }
                }.frame(maxHeight: .infinity).transition(.opacity)
            }
            else { ScrollView { VStack(spacing: 6) { ForEach(f.shownPeers) { p in HStack(spacing: 10) {
                IconTile(p.device.deviceType == "mobile" ? "iphone" : "desktopcomputer", color: p.isHTTPS ? .teal : .orange, size: 28)
                VStack(alignment: .leading) { Text(p.device.alias); Text("\(p.host)\(p.isHTTPS ? "" : " · not encrypted")").font(.caption).foregroundStyle(.secondary) }; Spacer()
                Button("Send", systemImage: "paperplane.fill") { f.send(f.files, to: p) }.glassButtonStyle(prominent: true).disabled(f.files.isEmpty || f.isSending)
            }.padding(.horizontal, 10).padding(.vertical, 7).glassCard(radius: GlassStyle.control).rowTransition() } }.glassGroup(spacing: 6) } }
            if let p = f.progress { HStack { ProgressView(value: min(1, p)).springAnimation(value: p); if f.isSending { Button("Cancel") { f.cancelSending() }.glassButtonStyle().controlSize(.small) } }.transition(.opacity) }
            if let s = f.status { Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(2).contentTransition(.opacity) }
        }.padding(16)
        .springAnimation(value: f.shownPeers.map(\.id))
        .springAnimation(value: f.progress == nil)
        .springAnimation(value: f.status)
    }
}
struct LocalSendSettings: View {
    @ObservedObject var f: LocalSendFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("This Mac", footer: "The PIN is asked from everyone who sends files to this Mac. You are asked before anything is saved.") {
                SettingsRow("Name shown to others") { TextField("Name", text: $f.alias).textFieldStyle(.roundedBorder).frame(width: 200).onSubmit { f.restart() } }
                Toggle("Receive files", isOn: $f.receive).onChange(of: f.receive) { f.restart() }
                SettingsRow("Save to", detail: f.folder.replacingOccurrences(of: NSHomeDirectory(), with: "~")) { Button("Choose…", systemImage: "folder") { if let u = pickFiles(folders: true, multiple: false).first { f.folder = u.path; f.restart() } }.glassButtonStyle() }
                KeyField(title: "PIN", key: LocalSendFeature.pinKey, detail: "Optional", prompt: "None") { f.restart() }
                Button("Open LocalSend Window", systemImage: "paperplane") { f.show() }.glassButtonStyle(prominent: true).disabled(!f.isRunning)
            }
            SettingsGroup("Sending") {
                SettingsRow("Only offer encrypted devices", detail: "Hides devices that accept files over plain HTTP.") { Toggle("", isOn: $f.encryptedOnly) }
            }
            SettingsGroup("Receiving") {
                SliderRow("Decline transfers over", value: $f.maxIncomingMB, in: 0...10000) { $0 < 1 ? "No limit" : Int64($0 * 1_000_000).fileSize }
                Toggle("Show a message when files arrive", isOn: $f.notify)
                Toggle("Show received files in Finder", isOn: $f.reveal)
            }.disabled(!f.receive)
        }
    }
}

// MARK: AirDrop

@MainActor enum AirDrop {
    static func send(_ items: [Any]) {
        guard !items.isEmpty else { return }
        guard let s = NSSharingService(named: .sendViaAirDrop), s.canPerform(withItems: items) else { Toast.show("AirDrop cannot send this. Check that Wi-Fi and Bluetooth are on.", icon: "exclamationmark.triangle"); return }
        NSApp.activate(); s.perform(withItems: items)
    }
}
@MainActor final class AirDropFeature: Feature {
    @Setting("quick-airdrop.closeAfterSend") var closeAfterSend = false
    @Setting("quick-airdrop.windowSize") var windowSize = 1.0
    @Setting("quick-airdrop.inNotch") var inNotch = true
    @Setting("quick-airdrop.localPaths") var localPaths = false
    @Setting("quick-airdrop.linksAsLinks") var linksAsLinks = true
    private let panel = PanelHost(closesOnBlur: false)
    init() { super.init(FeatureInfo(id: "quick-airdrop", title: "Quick AirDrop", summary: "Send the Finder selection, dropped files or the clipboard with AirDrop.", icon: "dot.radiowaves.left.and.right", category: .integrations, keywords: ["share", "send", "iphone"], limitations: "macOS always shows its own window to choose the receiver. Reading the Finder selection asks for permission to control Finder.")) }
    override func stop() { panel.close(); anchor?.orderOut(nil); anchor = nil }
    func selection(_ go: @escaping @MainActor ([URL]) -> Void) { Task { do { let u = try await TextBridge.finderSelection(); u.isEmpty ? Toast.show("Select files in Finder first", icon: "folder") : go(u) } catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") } } }
    private func clipboard() {
        let pb = NSPasteboard.general
        if let f = pb.readObjects(forClasses: [NSURL.self]) as? [URL], !f.isEmpty { AirDrop.send(f) } else if let i = NSImage(pasteboard: pb) { AirDrop.send([i]) }
        else if let s = pb.string(forType: .string), !s.isEmpty { if linksAsLinks, ClipContent.isLink(s), let u = URL(string: s.trimmed) { AirDrop.send([u]) } else { AirDrop.send([s]) } } else { Toast.show("The clipboard is empty", icon: "doc.on.clipboard") }
    }
    /// A public link for iCloud Drive files; otherwise the local address, and the message says so.
    private func copyLink(_ u: URL) {
        let paths = localPaths
        Task {
            let link: URL? = await Task.detached { FileManager.default.isUbiquitousItem(at: u) ? try? FileManager.default.url(forPublishingUbiquitousItemAt: u, expiration: nil) : nil }.value
            if link == nil, paths { LauncherSources.copy(u.path, "Path copied. It works only on this Mac."); return }
            LauncherSources.copy((link ?? u).absoluteString, link != nil ? "iCloud link copied" : "Link copied. It works only on this Mac.")
        }
    }
    override var settingsView: AnyView? { AnyView(AirDropSettings(f: self)) }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "quick-airdrop.selection", title: "AirDrop Finder Selection", icon: "dot.radiowaves.left.and.right") { [weak self] in self?.selection { AirDrop.send($0) } },
         QoLCommand(id: "quick-airdrop.window", title: "AirDrop Drop Window", icon: "tray.and.arrow.up") { [weak self] in guard let self else { return }; if self.panel.isOpen { self.panel.close(); return }; let k = self.windowSize.clamped(to: 0.7...2); self.panel.show(CGSize(width: 260 * k, height: 190 * k), key: false) { AirDropZone(close: { [weak self] in self?.panel.close() }, sent: { [weak self] in if self?.closeAfterSend == true { self?.panel.close() } }).padding(10) } },
         QoLCommand(id: "quick-airdrop.clipboard", title: "AirDrop Clipboard", icon: "doc.on.clipboard") { [weak self] in self?.clipboard() },
         QoLCommand(id: "quick-airdrop.copy-link", title: "Copy Link to Selected File", icon: "link") { [weak self] in self?.selection { if let u = $0.first { self?.copyLink(u) } } },
         QoLCommand(id: "quick-airdrop.share", title: "Share Finder Selection…", icon: "square.and.arrow.up") { [weak self] in self?.selection { self?.share($0) } }]
    }
    private var anchor: NSWindow?
    private func share(_ u: [URL]) {
        let w = anchor ?? NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1, height: 1), styleMask: .borderless, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false; w.alphaValue = 0.01; w.setFrameOrigin(NSEvent.mouseLocation); w.orderFrontRegardless(); anchor = w; NSApp.activate()
        if let v = w.contentView { NSSharingServicePicker(items: u).show(relativeTo: v.bounds, of: v, preferredEdge: .minY) }
    }
    override var notchWidgets: [NotchWidget] { !inNotch ? [] : [NotchWidget(id: "quick-airdrop.drop", title: "AirDrop", icon: "dot.radiowaves.left.and.right", size: .small) { AirDropZone(close: nil) }] }
}
struct AirDropSettings: View {
    @ObservedObject var f: AirDropFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Drop window", footer: "The notch tile appears while the notch is on.") {
                Toggle("Show a drop tile in the notch", isOn: $f.inNotch)
                SliderRow("Size", value: $f.windowSize, in: 0.7...2) { "\(Int($0 * 100)) %" }
                Toggle("Close it after sending", isOn: $f.closeAfterSend)
            }
            SettingsGroup("Clipboard") { Toggle("Send a copied web address as a link, not as text", isOn: $f.linksAsLinks) }
            SettingsGroup("Links to files", footer: "Applies to files in iCloud Drive; other files get a link that works only on this Mac.") {
                SettingsRow("For other files, copy", detail: "“Copy Link to Selected File”") { GlassTabs(items: [false, true], selection: $f.localPaths, title: { $0 ? "Plain path" : "file:// link" }).accessibilityLabel("For other files, copy") }
            }
        }
    }
}
struct AirDropZone: View {
    let close: (() -> Void)?
    var sent: () -> Void = {}
    @State private var over = false
    var body: some View {
        DropZone(text: "Drop to AirDrop", icon: "dot.radiowaves.left.and.right", over: over).onFileDrop($over) { AirDrop.send($0); sent() }.onTapGesture { let u = pickFiles(prompt: "AirDrop"); if !u.isEmpty { AirDrop.send(u); sent() } }
            .overlay(alignment: .topTrailing) { if let close { CloseButton(action: close).controlSize(.small).padding(8) } }
    }
}
