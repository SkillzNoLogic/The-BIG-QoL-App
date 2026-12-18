import SwiftUI
import CoreWLAN
import SystemConfiguration
import QoLCore

enum NetInfo {
    struct Address: Identifiable, Equatable, Sendable { let interface: String, ip: String; var id: String { interface + ip } }
    static func addresses() -> [Address] {
        var p: UnsafeMutablePointer<ifaddrs>?; guard getifaddrs(&p) == 0 else { return [] }; defer { freeifaddrs(p) }
        var out: [Address] = [], c = p
        while let i = c {
            c = i.pointee.ifa_next
            guard let a = i.pointee.ifa_addr, i.pointee.ifa_flags & UInt32(IFF_UP) != 0, i.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0, [AF_INET, AF_INET6].contains(Int32(a.pointee.sa_family)) else { continue }
            var h = [CChar](repeating: 0, count: Int(NI_MAXHOST)); guard getnameinfo(a, socklen_t(a.pointee.sa_len), &h, socklen_t(h.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: h); if !ip.hasPrefix("fe80") { out.append(.init(interface: String(cString: i.pointee.ifa_name), ip: ip)) }
        }
        return out
    }
    static func primaryInterface() -> String? { (SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any])?["PrimaryInterface"] as? String }
    /// `networksetup -listnetworkserviceorder`: device → service name.
    static func parseServices(_ s: String) -> [String: String] {
        var out: [String: String] = [:], name: String?
        for l in s.split(separator: "\n").map(String.init) {
            if l.hasPrefix("(Hardware Port:") { if let r = l.range(of: "Device: "), let n = name { let d = l[r.upperBound...].dropLast(l.hasSuffix(")") ? 1 : 0); if !d.isEmpty { out[String(d)] = n } }; name = nil }
            else if l.hasPrefix("("), let e = l.range(of: ") ") { name = String(l[e.upperBound...]) }
        }
        return out
    }
    static func isIP(_ s: String) -> Bool { var a = in_addr(), b = in6_addr(); return inet_pton(AF_INET, s, &a) == 1 || inet_pton(AF_INET6, s, &b) == 1 }
    static func isHost(_ s: String) -> Bool { !s.isEmpty && s.count < 254 && !s.hasPrefix("-") && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-:".contains($0)) } }
    struct Speed: Equatable { let down: Double, up: Double, responsiveness: Double?, latency: Double? }
    /// `networkQuality -c`
    static func parseSpeed(_ s: String) -> Speed? {
        guard let j = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any], let d = (j["dl_throughput"] as? NSNumber)?.doubleValue, let u = (j["ul_throughput"] as? NSNumber)?.doubleValue else { return nil }
        return Speed(down: d / 1e6, up: u / 1e6, responsiveness: (j["responsiveness"] as? NSNumber)?.doubleValue, latency: (j["base_rtt"] as? NSNumber)?.doubleValue)
    }
    static let dnsPresets: [(name: String, servers: [String])] = [("Automatic (from the network)", []), ("Cloudflare", ["1.1.1.1", "1.0.0.1", "2606:4700:4700::1111"]), ("Cloudflare, blocks malware", ["1.1.1.2", "1.0.0.2"]), ("Google", ["8.8.8.8", "8.8.4.4", "2001:4860:4860::8888"]), ("Quad9, blocks malware", ["9.9.9.9", "149.112.112.112"]), ("AdGuard, blocks ads", ["94.140.14.14", "94.140.15.15"])]
    enum SpeedMode: String, Codable, CaseIterable, Identifiable, Sendable { case parallel = "Upload and download together", sequential = "One after the other"
        var id: String { rawValue }; var flag: String { self == .parallel ? "-c" : "-s" } }
    enum SpeedUnit: String, Codable, CaseIterable, Identifiable, Sendable { case megabits = "Mbit/s", megabytes = "MB/s"
        var id: String { rawValue }; func text(_ mbit: Double) -> String { String(format: "%.0f %@", self == .megabits ? mbit : mbit / 8, rawValue) } }
    static func speedText(_ s: Speed, unit: SpeedUnit) -> String {
        "Down \(unit.text(s.down)), up \(unit.text(s.up))" + (s.latency.map { String(format: ", latency %.0f ms", $0) } ?? "") + (s.responsiveness.map { String(format: ", %.0f round trips per minute under load", $0) } ?? "")
    }
    /// `networkQuality -c` and `-s` print the same JSON; `-c` is always passed for JSON.
    static func speedArgs(_ m: SpeedMode) -> [String] { m == .parallel ? ["-c"] : ["-c", "-s"] }
    static func pingArgs(_ host: String, count: Int) -> [String] { let c = min(50, max(1, count)); return ["-c", String(c), "-t", String(min(60, c * 2 + 5)), host] }
    /// IP addresses from what the user typed; nil when anything is not an address.
    static func servers(_ list: [String]) -> [String]? { let l = list.compactMap(PathRules.normalized); return !l.isEmpty && l.allSatisfy(isIP) ? l : nil }
    static func shown(_ a: [Address], ipv6: Bool) -> [Address] { ipv6 ? a : a.filter { !$0.ip.contains(":") } }
    static func dnsCommand(_ service: String, _ servers: [String]) -> [String]? { servers.allSatisfy(isIP) ? ["/usr/sbin/networksetup", "-setdnsservers", service] + (servers.isEmpty ? ["empty"] : servers) : nil }
}
@MainActor final class NetworkTools: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["network-tools.old-dns"] }
    struct OldDNS: Codable { let service: String, servers: [String] }
    @Setting("network-tools.old-dns") var oldDNS: OldDNS? = nil
    @Setting("network-tools.host") var host = "apple.com"
    @Setting("network-tools.ping-count") var pingCount = 5.0
    @Setting("network-tools.speed-mode") var speedMode: NetInfo.SpeedMode = .parallel
    @Setting("network-tools.speed-unit") var speedUnit: NetInfo.SpeedUnit = .megabits
    @Setting("network-tools.custom-dns") var customDNS: [String] = []
    @Setting("network-tools.ipv6") var ipv6 = true
    @Published private(set) var addresses: [NetInfo.Address] = []
    @Published private(set) var publicIP: String?
    @Published private(set) var wifi: String?
    @Published private(set) var service: String?
    @Published private(set) var dns: [String] = []
    @Published private(set) var busy: String?
    @Published var result: String?
    private var task: Task<Void, Never>?
    private lazy var window = CareWindow()
    init() { super.init(FeatureInfo(id: "network-tools", title: "Network Tools", summary: "Addresses, Wi-Fi quality, speed test, ping and DNS. Your public address is fetched from ipify.org only when you click; the speed test uses Apple's servers.", icon: "wifi", category: .system, risk: .caution, keywords: ["ip address", "dns", "speed test", "ping", "flush dns"], limitations: "macOS hides the Wi-Fi name from apps without location access, so it is not shown. Changing DNS and clearing its cache need your password. VPNs and private DNS profiles can override the DNS set here.")) }
    override func stop() { task?.cancel(); task = nil; busy = nil; publicIP = nil; result = nil; window.close() }
    func refresh() {
        Task { [weak self] in
            let r = await Task.detached { () -> ([NetInfo.Address], String?, [String], String?) in
                let dev = NetInfo.primaryInterface(), map = NetInfo.parseServices(Shell.runSync("/usr/sbin/networksetup", ["-listnetworkserviceorder"], timeout: 10).stdout), sv = dev.flatMap { map[$0] }
                let d = sv.map { Shell.runSync("/usr/sbin/networksetup", ["-getdnsservers", $0], timeout: 10).stdout.split(separator: "\n").map(String.init).filter(NetInfo.isIP) } ?? []
                var w: String?
                if let i = CWWiFiClient.shared().interface(), i.powerOn(), i.rssiValue() != 0 { let q = i.rssiValue() > -60 ? "strong" : i.rssiValue() > -72 ? "fair" : "weak"; w = "Signal \(q) (\(i.rssiValue()) dBm) · \(Int(i.transmitRate())) Mbit/s" + (i.wlanChannel().map { " · channel \($0.channelNumber)" } ?? "") }
                return (NetInfo.addresses(), sv, d, w)
            }.value
            guard let self else { return }; self.addresses = r.0; self.service = r.1; self.dns = r.2; self.wifi = r.3
        }
    }
    private func run(_ label: String, _ work: @escaping () async -> String) { guard busy == nil, isRunning else { return }; busy = label; result = nil; task = Task { [weak self] in let r = await work(); guard !Task.isCancelled, let self else { return }; self.busy = nil; self.result = r } }
    func fetchPublic() { run("Asking ipify.org…") { [weak self] in do { let d = try await HTTP.data(URL(string: "https://api64.ipify.org")!), s = String(decoding: d.prefix(64), as: UTF8.self); guard NetInfo.isIP(s) else { return "The service returned something unexpected." }; self?.publicIP = s; return "Public address: \(s)" } catch { return "Could not get the public address: \(error.localizedDescription)" } } }
    func speed() { let m = speedMode, u = speedUnit; run(m == .parallel ? "Measuring speed (about 20 seconds)…" : "Measuring speed (about 40 seconds)…") { let r = await Shell.run("/usr/bin/networkQuality", NetInfo.speedArgs(m), timeout: 120); guard let s = NetInfo.parseSpeed(r.stdout) else { return "The speed test did not finish. Are you online?" }; return NetInfo.speedText(s, unit: u) } }
    func ping() { let h = host.trimmingCharacters(in: .whitespaces); guard NetInfo.isHost(h) else { result = "That is not a valid address."; return }; let a = NetInfo.pingArgs(h, count: Int(pingCount)); run("Pinging \(h)…") { let r = await Shell.run("/sbin/ping", a, timeout: 70), l = r.stdout.split(separator: "\n"); return l.suffix(2).isEmpty ? CareText.firstLine(r.stderr) : l.filter { $0.contains("packet loss") || $0.contains("round-trip") }.joined(separator: "\n") } }
    func setDNS(_ name: String, _ servers: [String]) {
        guard let sv = service, let c = NetInfo.dnsCommand(sv, servers), confirm("Use \(name) for “\(sv)”?", servers.isEmpty ? "Uses the DNS servers your network provides." : "The operator of these servers can see which sites you look up: \(servers.joined(separator: ", ")). Company networks may stop working.", button: "Change DNS", destructive: false) else { return }
        let old = OldDNS(service: sv, servers: dns)
        run("Changing DNS…") { [weak self] in let r = await Shell.runAsAdmin([c], prompt: "BIG QoL wants to change the DNS servers of \(sv)."); guard r.ok else { return "Not changed: \(CareText.firstLine(r.stderr))" }; if self?.oldDNS == nil { self?.oldDNS = old }; self?.refresh(); return "DNS changed to \(name)." }
    }
    func restoreDNS() { guard let o = oldDNS, let c = NetInfo.dnsCommand(o.service, o.servers) else { return }; run("Restoring DNS…") { [weak self] in let r = await Shell.runAsAdmin([c], prompt: "BIG QoL wants to restore your DNS servers."); guard r.ok else { return "Not changed: \(CareText.firstLine(r.stderr))" }; self?.oldDNS = nil; self?.refresh(); return "Your old DNS setting is back." } }
    func flush() { run("Clearing the DNS cache…") { let r = await Shell.runAsAdmin([["/usr/bin/dscacheutil", "-flushcache"], ["/usr/bin/killall", "-HUP", "mDNSResponder"]], prompt: "BIG QoL wants to clear the DNS cache."); return r.ok ? "DNS cache cleared." : "Not done: \(CareText.firstLine(r.stderr))" } }
    override var settingsView: AnyView? { AnyView(NetworkView(f: self).careControls()) }
    private func open() { window.show("Network Tools") { NetworkView(f: self) }; refresh() }
    override var commands: [QoLCommand] { [QoLCommand(id: "network-tools.open", title: "Network Tools", icon: "wifi") { [weak self] in self?.open() }, QoLCommand(id: "network-tools.speed", title: "Test Internet Speed", icon: "speedometer") { [weak self] in self?.open(); self?.speed() }, QoLCommand(id: "network-tools.flush", title: "Clear DNS Cache…", icon: "arrow.clockwise") { [weak self] in self?.open(); self?.flush() }] }
}
struct NetworkView: View {
    @ObservedObject var f: NetworkTools
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MainActionCard("Test your internet speed", detail: "Measures download and upload with Apple's own servers.", symbol: "speedometer", color: .teal, busy: f.busy != nil) {
                Button("Speed Test", systemImage: "speedometer") { f.speed() }.primaryAction().disabled(f.busy != nil)
            }
            if let b = f.busy { StatusStrip(b, busy: true) }
            if let r = f.result {
                Label { Text(r).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "info.circle.fill").foregroundStyle(.teal) }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12).glassCard(radius: GlassStyle.control).bounceOnAppear().streamIn()
            }
        }.springAnimation(value: f.busy).springAnimation(value: f.result).disabled(!f.isRunning)
        SettingsGroup("Connection") {
            ForEach(NetInfo.shown(f.addresses, ipv6: f.ipv6)) { a in SettingsRow(a.interface, detail: nil) { Text(a.ip).textSelection(.enabled).font(.body.monospaced()) }.streamIn() }
            if let w = f.wifi { SettingsRow("Wi-Fi") { Text(w) } }
            HStack { Button("Public Address", systemImage: "globe") { f.fetchPublic() }; Button("Refresh", systemImage: "arrow.clockwise") { f.refresh() }; Spacer(); TextField("Host", text: $f.host).frame(width: 140).textFieldStyle(.roundedBorder).onSubmit { f.ping() }; Button("Ping") { f.ping() } }.disabled(f.busy != nil)
        }.springAnimation(value: f.addresses.count).disabled(!f.isRunning).onAppear { if f.isRunning { f.refresh() } }
        SettingsGroup("DNS", footer: f.service.map { "Applies to “\($0)”, the connection in use." }) {
            SettingsRow("Now", detail: f.dns.isEmpty ? "From the network" : f.dns.joined(separator: ", ")) { Menu("Change…") { ForEach(NetInfo.dnsPresets, id: \.name) { p in Button(p.name) { f.setDNS(p.name, p.servers) } }; if let c = NetInfo.servers(f.customDNS) { Divider(); Button("Custom (\(c.joined(separator: ", ")))") { f.setDNS("your custom servers", c) } } }.fixedSize().disabled(f.service == nil) }
            HStack { Button("Clear DNS Cache…", systemImage: "arrow.clockwise") { f.flush() }; if f.oldDNS != nil { Button("Restore My Old DNS…", systemImage: "arrow.uturn.backward") { f.restoreDNS() } } }
            HelpText("Custom servers")
            ListEditor(items: $f.customDNS, placeholder: "IP address, e.g. 9.9.9.9", label: { $0 })
            if !f.customDNS.isEmpty, NetInfo.servers(f.customDNS) == nil { Label("Only IP addresses can be used. The Custom choice appears when every entry is one.", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
        }.disabled(!f.isRunning || f.busy != nil)
        SettingsGroup("Tests", footer: "Sequential speed tests measure download and upload separately: slower, but closer to what one transfer gets.") {
            SettingsRow("Speed test") { Picker("Speed test", selection: $f.speedMode) { ForEach(NetInfo.SpeedMode.allCases) { Text($0.rawValue).tag($0) } }.fixedSize() }
            SettingsRow("Show speeds in") { GlassTabs(selection: $f.speedUnit, items: NetInfo.SpeedUnit.allCases.map { ($0, $0.rawValue, nil) }).fixedSize() }
            SliderRow("Ping packets", value: Binding(get: { f.pingCount }, set: { f.pingCount = $0.rounded() }), in: 1...30) { "\(Int($0))" }
        }
        SettingsGroup("Display") {
            SettingsRow("Show IPv6 addresses") { Toggle("Show IPv6 addresses", isOn: $f.ipv6).toggleStyle(.switch) }
        }
    }
}
