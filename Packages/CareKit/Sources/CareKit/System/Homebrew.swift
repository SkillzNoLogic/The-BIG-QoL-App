import SwiftUI
import QoLCore

struct BrewItem: Identifiable, Equatable, Sendable { let name: String, installed: String, current: String, cask: Bool, pinned: Bool; var id: String { (cask ? "cask/" : "formula/") + name } }

/// A formula or cask as `brew search` and `brew info --json=v2` describe it.
struct BrewPackage: Identifiable, Equatable, Sendable {
    var name: String, cask: Bool
    var title = "", desc = "", version = "", homepage = ""
    /// nil: not installed.
    var installed: String?
    var outdated = false, deprecated = false, disabled = false
    /// `brew info` could not describe it: only the name from the search is known.
    var described = true
    var id: String { (cask ? "cask/" : "formula/") + name }
    var kindFlag: String { cask ? "--cask" : "--formula" }
}

enum Brew {
    static let candidates = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
    static var path: String? { candidates.first(where: FileManager.default.isExecutableFile) }
    static let missing = "Homebrew is not installed: there is no /opt/homebrew/bin/brew (Apple silicon) or /usr/local/bin/brew (Intel). Install it from brew.sh, then turn this on again."
    /// Quiet, colourless, never waiting for input.
    static let environment = ["HOMEBREW_NO_ENV_HINTS": "1", "HOMEBREW_NO_COLOR": "1", "NONINTERACTIVE": "1"]

    static func parse(_ d: Data) -> [BrewItem]? {
        guard let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return nil }
        func l(_ k: String, _ cask: Bool) -> [BrewItem] { (j[k] as? [[String: Any]] ?? []).compactMap { i in guard let n = i["name"] as? String, let c = i["current_version"] as? String else { return nil }; let v = (i["installed_versions"] as? [String])?.last ?? i["installed_versions"] as? String ?? ""; return BrewItem(name: n, installed: v, current: c, cask: cask, pinned: i["pinned"] as? Bool ?? false) } }
        return l("formulae", false) + l("casks", true)
    }
    static func upgrade(_ i: [BrewItem]) -> [[String]] { [false, true].compactMap { c in let n = i.filter { $0.cask == c && !$0.pinned }.map(\.name); return n.isEmpty ? nil : ["upgrade", c ? "--cask" : "--formula"] + n } }

    /// A formula or cask name, optionally `tap/name` or `user/tap/name`. Never starts with `-`, so it cannot pass as an option.
    static func isName(_ s: String) -> Bool {
        let parts = s.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count), s.count <= 120 else { return false }
        return parts.allSatisfy { p in !p.isEmpty && p.first != "-" && p.first != "." && p.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "@+._-".contains($0)) } }
    }
    /// What the user typed, if it is fit to hand to `brew search`.
    static func query(_ s: String) -> String? {
        let q = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, q.count <= 100, !q.hasPrefix("-"), !q.contains(where: { $0.isNewline }) else { return nil }
        return q
    }
    /// Names from `brew search` output; headings, hints and errors are dropped.
    static func names(_ out: String) -> [String] {
        var seen = Set<String>()
        return out.split(whereSeparator: \.isNewline).compactMap { l in
            let n = l.replacingOccurrences(of: "✔", with: "").trimmingCharacters(in: .whitespaces)
            return isName(n) && seen.insert(n).inserted ? n : nil
        }
    }
    /// `brew info --json=v2` output → packages. nil if it is not that JSON.
    static func packages(_ d: Data) -> [BrewPackage]? {
        guard let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], j["formulae"] != nil || j["casks"] != nil else { return nil }
        let f: [BrewPackage] = (j["formulae"] as? [[String: Any]] ?? []).compactMap { i in
            guard let n = i["full_name"] as? String ?? i["name"] as? String else { return nil }
            let inst = (i["installed"] as? [[String: Any]])?.last?["version"] as? String
            return BrewPackage(name: n, cask: false, title: i["name"] as? String ?? n, desc: i["desc"] as? String ?? "", version: (i["versions"] as? [String: Any])?["stable"] as? String ?? "", homepage: i["homepage"] as? String ?? "",
                               installed: inst, outdated: i["outdated"] as? Bool ?? false, deprecated: i["deprecated"] as? Bool ?? false, disabled: i["disabled"] as? Bool ?? false)
        }
        let c: [BrewPackage] = (j["casks"] as? [[String: Any]] ?? []).compactMap { i in
            guard let n = i["full_token"] as? String ?? i["token"] as? String else { return nil }
            return BrewPackage(name: n, cask: true, title: (i["name"] as? [String])?.first ?? n, desc: i["desc"] as? String ?? "", version: i["version"] as? String ?? "", homepage: i["homepage"] as? String ?? "",
                               installed: i["installed"] as? String, outdated: i["outdated"] as? Bool ?? false, deprecated: i["deprecated"] as? Bool ?? false, disabled: i["disabled"] as? Bool ?? false)
        }
        return f + c
    }
    /// One list from the two searches: every name found, described where `brew info` knew it; exact match first, then names starting with the query.
    static func merge(formulae: [String], casks: [String], info: [BrewPackage], query: String) -> [BrewPackage] {
        var byID: [String: BrewPackage] = [:]
        for p in info { byID[p.id] = p; if p.title != p.name, !p.cask { byID["formula/" + p.title] = p } }
        var seen = Set<String>(), out: [BrewPackage] = []
        for (names, cask) in [(formulae, false), (casks, true)] {
            for n in names {
                let found = byID[(cask ? "cask/" : "formula/") + n] ?? BrewPackage(name: n, cask: cask, title: n, described: false)
                if seen.insert(found.id).inserted { out.append(found) }
            }
        }
        let q = query.lowercased()
        func rank(_ p: BrewPackage) -> Int { let n = p.name.lowercased(), short = n.split(separator: "/").last.map(String.init) ?? n; return short == q ? 0 : short.hasPrefix(q) ? 1 : short.contains(q) ? 2 : 3 }
        return out.sorted { a, b in (rank(a), a.name.count, a.name, a.cask ? 1 : 0) < (rank(b), b.name.count, b.name, b.cask ? 1 : 0) }
    }
    enum Kinds: String, Codable, CaseIterable, Identifiable, Sendable { case both = "Formulae and apps", formulae = "Formulae only", casks = "Apps only"; var id: String { rawValue } }
    /// What the Outdated list offers: ignored names (`wget` or `cask/firefox`-style ids) and unwanted kinds are left out.
    static func offered(_ items: [BrewItem], ignored: [String], kinds: Kinds) -> [BrewItem] {
        let ign = Set(ignored.map { $0.lowercased() })
        return items.filter { i in (kinds == .both || (kinds == .casks) == i.cask) && !ign.contains(i.name.lowercased()) && !ign.contains(i.id.lowercased()) }
    }
    static func outdatedArgs(greedy: Bool) -> [String] { ["outdated", "--json=v2"] + (greedy ? ["--greedy"] : []) }
    static func install(_ p: BrewPackage) -> [String] { ["install", p.kindFlag, p.name] }
    static func uninstall(_ p: BrewPackage) -> [String] { ["uninstall", p.kindFlag, p.name] }
    /// How many of these bytes end on a whole UTF-8 character (only the last character can be cut).
    static func utf8Boundary(_ b: [UInt8]) -> Int {
        var i = b.count - 1
        while i >= 0, b.count - i <= 4 {
            let c = b[i]
            if c & 0xC0 == 0x80 { i -= 1; continue }
            guard c >= 0xC0 else { return b.count }
            let need = c >= 0xF0 ? 4 : c >= 0xE0 ? 3 : 2
            return b.count - i >= need ? b.count : i
        }
        return b.count
    }
    /// Splits streamed output into lines; `\r` (progress bars) counts as a line end. Returns the unfinished rest.
    static func lines(_ buffer: String) -> (lines: [String], rest: String) {
        var parts = buffer.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }).map(String.init)
        let rest = parts.popLast() ?? ""
        return (parts.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }, rest)
    }
}

/// A subprocess whose output arrives as it is written and which can be stopped. Arguments are an array, never a shell string.
final class LiveProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?, stopped = false

    /// `line` is called off the main thread. Returns the exit status, or nil if it could not start.
    func run(_ path: String, _ args: [String], environment: [String: String] = [:], line: @escaping @Sendable (String) -> Void) async -> Int32? {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        p.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        p.standardOutput = pipe; p.standardError = pipe; p.standardInput = FileHandle.nullDevice
        let state = Buffer()
        return await withCheckedContinuation { (c: CheckedContinuation<Int32?, Never>) in
            let finish: @Sendable () -> Void = { if let s = state.finish() { for l in Brew.lines(s + "\n").lines { line(l) }; c.resume(returning: p.terminationStatus) } }
            pipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; state.eof(); finish(); return }
                for l in state.add(d) { line(l) }
            }
            p.terminationHandler = { _ in
                state.exited(); finish()
                // A child that keeps the pipe open must not hold us forever.
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) { pipe.fileHandleForReading.readabilityHandler = nil; state.eof(); finish() }
            }
            lock.lock(); let cancelled = stopped; if !cancelled { process = p }; lock.unlock()
            if cancelled { pipe.fileHandleForReading.readabilityHandler = nil; c.resume(returning: nil); return }
            do { try p.run() } catch { pipe.fileHandleForReading.readabilityHandler = nil; line(error.localizedDescription); c.resume(returning: nil) }
        }
    }
    /// Interrupt as with Control-C; if it is still running after 5 seconds, terminate it.
    func cancel() {
        lock.lock(); stopped = true; let p = process; lock.unlock()
        guard let p, p.isRunning else { return }
        p.interrupt()
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { if p.isRunning { p.terminate() } }
    }
    var wasCancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private final class Buffer: @unchecked Sendable {
        private let lock = NSLock(); private var data = Data(), text = "", ended = false, done = false, finished = false
        func add(_ d: Data) -> [String] {
            lock.lock(); defer { lock.unlock() }
            data.append(d)
            // An incomplete UTF-8 character waits for the next chunk.
            let cut = Brew.utf8Boundary([UInt8](data.suffix(4))) + max(0, data.count - 4)
            text += String(decoding: data.prefix(cut), as: UTF8.self); data = Data(data.dropFirst(cut))
            let r = Brew.lines(text); text = r.rest; return r.lines
        }
        func eof() { lock.lock(); ended = true; lock.unlock() }
        func exited() { lock.lock(); done = true; lock.unlock() }
        /// The rest of the output, once, when the process has ended and its output is read (or given up on).
        func finish() -> String? {
            lock.lock(); defer { lock.unlock() }
            guard ended, done, !finished else { return nil }
            finished = true; return text + String(decoding: data, as: UTF8.self)
        }
    }
}

@MainActor final class BrewUpdates: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["brew-updates.last-check"] }
    @Setting("brew-updates.greedy") var greedy = false
    @Setting("brew-updates.skip-update") var skipUpdate = false
    @Setting("brew-updates.ignored") var ignored: [String] = []
    @Setting("brew-updates.kinds") var kinds: Brew.Kinds = .both
    @Setting("brew-updates.search-limit") var searchLimit = 40.0
    @Setting("brew-updates.schedule") var schedule: CareSchedule = .off
    @Setting("brew-updates.notice") var notice: NoticeStyle = .toast
    @Setting("brew-updates.last-check") var lastCheck = Date.distantPast
    private let ticker = Ticker()
    /// Everything `brew outdated` reported; `items` is what is offered.
    @Published private(set) var all: [BrewItem] = []
    var items: [BrewItem] { Brew.offered(all, ignored: ignored, kinds: kinds) }
    @Published var selected: Set<String> = []
    @Published private(set) var busy: String?
    @Published var message: String?
    @Published private(set) var loaded = false
    @Published var query = ""
    @Published private(set) var results: [BrewPackage] = []
    @Published private(set) var searching = false
    @Published private(set) var searched: String?
    /// Output of the running or last install, uninstall or update.
    @Published private(set) var log: [String] = []
    private var task: Task<Void, Never>?, searchTask: Task<Void, Never>?
    private var job: LiveProcess?
    private lazy var window = CareWindow()
    init() { super.init(FeatureInfo(id: "brew-updates", title: "Homebrew", summary: "Searches, installs and removes Homebrew packages and apps, and updates outdated ones. Homebrew contacts its own servers.", icon: "mug", category: .system, risk: .caution, keywords: ["homebrew", "brew", "outdated", "upgrade", "install", "uninstall", "cask", "formula"],
        limitations: "Needs Homebrew. Casks whose installer asks for a password cannot be installed, updated or removed from here: Homebrew says so in the log, and you can run the command in Terminal. Homebrew may also install or update packages that the chosen ones depend on. Uninstalling is done by Homebrew itself: the files do not go to the Trash, but the package can be installed again.")) }
    override func start() throws { guard Brew.path != nil || Settings.isTesting else { throw FeatureError(Brew.missing) }; syncSchedule() }
    override func stop() {
        ticker.stop(); task?.cancel(); task = nil; searchTask?.cancel(); searchTask = nil; job?.cancel(); job = nil
        busy = nil; all = []; selected = []; loaded = false; results = []; searching = false; searched = nil; log = []; message = nil; window.close()
    }

    func setSchedule(_ c: CareSchedule) { schedule = c; if isRunning { syncSchedule() } }
    override func settingsDidReset() { if isRunning { syncSchedule() } }
    private func syncSchedule() {
        guard schedule != .off, !Settings.isTesting else { ticker.stop(); return }
        ticker.start(every: 3600) { [weak self] in self?.scheduledCheck() }
    }
    /// Only tells you; never updates anything by itself.
    func scheduledCheck(now: Date = Date()) {
        guard isRunning, busy == nil, schedule.due(last: lastCheck, now: now) else { return }
        check { [weak self] in
            guard let self, self.isRunning else { return }
            let n = self.items.filter { !$0.pinned }.count
            if n > 0 { self.notice.post(id: "brew-updates.outdated", title: "\(n) Homebrew update\(n == 1 ? "" : "s") available", body: "Review them in Homebrew.", icon: "mug") }
        }
    }
    func check(then: (@MainActor () -> Void)? = nil) { guard let b = Brew.path, busy == nil else { return }; busy = "Checking…"; message = nil
        let update = !skipUpdate, args = Brew.outdatedArgs(greedy: greedy)
        task = Task { [weak self] in
            if update { _ = await Shell.run(b, ["update", "--quiet"], timeout: 180) }
            let r = await Shell.run(b, args, timeout: 120)
            guard !Task.isCancelled, let self else { return }
            self.busy = nil; self.lastCheck = Date()
            if let l = Brew.parse(Data(r.stdout.utf8)) { self.all = l; self.loaded = true; self.selected = []; then?() } else { self.message = "Homebrew did not answer as expected: \(CareText.firstLine(r.stderr))" }
        } }
    func upgrade() { let c = items.filter { selected.contains($0.id) }; guard busy == nil, !c.isEmpty, confirm("Update \(c.count) Homebrew item\(c.count == 1 ? "" : "s")?", c.map { "\($0.name) \($0.installed) → \($0.current)" }.joined(separator: "\n") + "\n\nApps being updated may have to be reopened.", button: "Update", destructive: false) else { return }
        runBrew("Updating. This can take several minutes…", Brew.upgrade(c), done: "Updated.") { [weak self] in self?.check() } }

    // MARK: Search

    func search() {
        guard let b = Brew.path else { message = Brew.missing; return }
        guard let q = Brew.query(query) else { message = "Type a name to search for."; return }
        searchTask?.cancel(); searching = true; message = nil
        let limit = max(5, Int(searchLimit))
        searchTask = Task { [weak self] in
            async let fr = Shell.run(b, ["search", "--formula", q], timeout: 90)
            async let cr = Shell.run(b, ["search", "--cask", q], timeout: 90)
            let (f, c) = await (fr, cr)
            let fn = Array(Brew.names(f.stdout).prefix(limit)), cn = Array(Brew.names(c.stdout).prefix(limit))
            var info: [BrewPackage] = [], problems: [String] = []
            for (names, flag) in [(fn, "--formula"), (cn, "--cask")] where !names.isEmpty {
                guard !Task.isCancelled else { return }
                let r = await Shell.run(b, ["info", "--json=v2", flag] + names, timeout: 90)
                if let p = Brew.packages(Data(r.stdout.utf8)) { info += p } else { problems.append(CareText.firstLine(r.stderr)) }
            }
            guard !Task.isCancelled, let self else { return }
            self.searching = false; self.searched = q
            self.results = Brew.merge(formulae: fn, casks: cn, info: info, query: q)
            if fn.isEmpty, cn.isEmpty, !f.ok, !c.ok, !f.stderr.contains("No formulae or casks found"), !c.stderr.contains("No formulae or casks found") { self.message = "Homebrew could not search: \(CareText.firstLine(f.stderr + c.stderr))" }
            else if !problems.isEmpty { self.message = "Some details could not be read: \(problems[0])" }
        }
    }
    func cancelSearch() { searchTask?.cancel(); searchTask = nil; searching = false }

    func install(_ p: BrewPackage) {
        guard busy == nil, Brew.isName(p.name) else { return }
        guard confirm("Install \(p.title)?", "brew \(Brew.install(p).joined(separator: " "))\n\n\(p.desc.isEmpty ? "" : p.desc + "\n\n")Homebrew downloads it from its servers\(p.cask ? " or the developer's" : ""), and may install other packages it needs.", button: "Install", destructive: false) else { return }
        runBrew("Installing \(p.name)…", [Brew.install(p)], done: "Installed \(p.name).") { [weak self] in self?.refresh(p) }
    }
    func uninstall(_ p: BrewPackage) {
        guard busy == nil, Brew.isName(p.name), p.installed != nil else { return }
        guard confirm("Uninstall \(p.title)?", "brew \(Brew.uninstall(p).joined(separator: " "))\n\nHomebrew removes \(p.name) \(p.installed ?? "")\(p.cask ? ", including the app it installed," : "") itself. The files do not go to the Trash; you can install it again from here. Homebrew refuses if other installed packages need it.", button: "Uninstall") else { return }
        runBrew("Uninstalling \(p.name)…", [Brew.uninstall(p)], done: "Uninstalled \(p.name).") { [weak self] in self?.refresh(p) }
    }
    /// Reads one package again after it changed.
    private func refresh(_ p: BrewPackage) {
        guard let b = Brew.path else { return }
        Task { [weak self] in
            let r = await Shell.run(b, ["info", "--json=v2", p.kindFlag, p.name], timeout: 60)
            guard let n = Brew.packages(Data(r.stdout.utf8))?.first, let self, let i = self.results.firstIndex(where: { $0.id == p.id }) else { return }
            self.results[i] = n
        }
    }

    /// Runs brew commands one after another with live output; stops at the first failure.
    private func runBrew(_ label: String, _ commands: [[String]], done: String, then: @escaping @MainActor () -> Void) {
        guard let b = Brew.path, busy == nil, !commands.isEmpty else { return }
        let j = LiveProcess(); job = j; busy = label; message = nil; log = []
        task = Task { [weak self] in
            var failure: String?
            for a in commands {
                self?.append("$ brew " + a.joined(separator: " "))
                // The main queue keeps the lines in order.
                let status = await j.run(b, a, environment: Brew.environment) { l in DispatchQueue.main.async { MainActor.assumeIsolated { self?.append(l) } } }
                if j.wasCancelled { failure = "Cancelled. Homebrew may have finished part of the work."; break }
                if status != 0 { failure = status == nil ? "Homebrew could not be started." : "Homebrew stopped with an error; see the log."; break }
            }
            try? await Task.sleep(for: .milliseconds(200)) // let the last lines arrive
            guard let self, self.job === j else { return }
            self.job = nil; self.busy = nil
            let lastError = self.log.last { $0.hasPrefix("Error") }
            self.message = failure.map { f in lastError.map { "\(f) \($0)" } ?? f } ?? done
            then()
        }
    }
    private func append(_ l: String) { log.append(l); if log.count > 400 { log.removeFirst(log.count - 400) } }
    var progress: String? { log.last { $0.hasPrefix("==>") }.map { String($0.dropFirst(4)) } }
    var canCancel: Bool { job != nil }
    func cancel() { job?.cancel() }

    override var settingsView: AnyView? { AnyView(BrewView(f: self).careControls()) }
    override var commands: [QoLCommand] { [QoLCommand(id: "brew-updates.open", title: "Homebrew", subtitle: "Search, install, update", icon: "mug", keywords: ["brew install", "brew search", "cask"]) { [weak self] in guard let self else { return }; self.window.show("Homebrew", size: CGSize(width: 680, height: 680)) { BrewView(f: self) } }] }
}

struct BrewView: View {
    @ObservedObject var f: BrewUpdates
    var body: some View {
        SettingsGroup("Search", footer: "Finds formulae (command-line tools) and casks (apps) with brew search, and describes them with brew info.") {
            HStack {
                GlassSearchField("Name, e.g. wget or firefox", text: $f.query).onSubmit { f.search() }
                if f.searching { ProgressView().controlSize(.small); Button("Cancel") { f.cancelSearch() } } else { Button("Search") { f.search() }.primaryAction().disabled(!f.isRunning) }
            }
            if let q = f.searched, f.results.isEmpty, !f.searching { EmptyStateView("Nothing found", message: "Homebrew has no package called “\(q)”.", symbol: "magnifyingglass").streamIn() }
            if !f.results.isEmpty {
                ScrollView { LazyVStack(alignment: .leading, spacing: 6) { ForEach(f.results) { p in result(p).streamIn() } }.padding(.trailing, 8) }.frame(height: min(320, CGFloat(f.results.count) * 50))
            }
        }.springAnimation(value: f.results.map(\.id)).springAnimation(value: f.searching)
        if f.busy != nil || f.message != nil || !f.log.isEmpty { activity.streamIn() }
        outdated
        options
    }
    private var activity: some View {
        SettingsGroup("Activity") {
            if let b = f.busy { StatusStrip(f.progress ?? b, busy: true) { if f.canCancel { Button("Cancel") { f.cancel() } } } }
            if let m = f.message { Text(m).fixedSize(horizontal: false, vertical: true) }
            if !f.log.isEmpty {
                ScrollViewReader { r in
                    ScrollView { LazyVStack(alignment: .leading, spacing: 1) { ForEach(Array(f.log.enumerated()), id: \.offset) { i, l in Text(l).font(.system(.caption, design: .monospaced)).textSelection(.enabled).id(i) } }.frame(maxWidth: .infinity, alignment: .leading).padding(10) }
                        .frame(height: 140).glassCard(radius: GlassStyle.control).onChange(of: f.log.count) { _, n in r.scrollTo(n - 1, anchor: .bottom) }
                }
            }
        }.springAnimation(value: f.busy).springAnimation(value: f.message)
    }
    private var outdated: some View {
        SettingsGroup("Outdated", footer: f.all.count > f.items.count ? "\(f.all.count - f.items.count) more left out by your settings below." : nil) {
            if f.loaded, f.items.isEmpty { EmptyStateView("Everything is up to date", symbol: "checkmark.seal").bounceOnAppear().streamIn() }
            if !f.loaded, f.items.isEmpty, f.busy == nil { HelpText("Check to see which packages have newer versions. Nothing is updated until you choose.") }
            if !f.items.isEmpty { ScrollView { LazyVStack(spacing: 4) { ForEach(f.items) { i in HStack { Toggle("Select \(i.name)", isOn: Binding(get: { f.selected.contains(i.id) }, set: { if $0 { f.selected.insert(i.id) } else { f.selected.remove(i.id) } })).labelsHidden().disabled(i.pinned); IconTile(i.cask ? "app.fill" : "terminal.fill", color: i.cask ? .blue : .brown, size: 20); Text(i.name); if i.cask { GlassBadge("app", color: .blue) }; if i.pinned { GlassBadge("pinned", color: .orange) }; Spacer(); Text("\(i.installed) → \(i.current)").font(.callout).foregroundStyle(.secondary).lineLimit(1) }.padding(.trailing, 8).streamIn() } } }.frame(height: min(320, CGFloat(f.items.count) * 30)) }
            HStack { Button("Check", systemImage: "arrow.clockwise") { f.check() }; if f.lastCheck != .distantPast { Text("Last checked \(f.lastCheck.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary) }; Spacer(); Button("Select All") { Motion.animate { f.selected = Set(f.items.filter { !$0.pinned }.map(\.id)) } }.disabled(f.items.isEmpty); Button(f.selected.isEmpty ? "Update Selected…" : "Update \(f.selected.count)…", systemImage: "arrow.down.circle") { f.upgrade() }.primaryAction().disabled(f.selected.isEmpty) }.disabled(f.busy != nil || !f.isRunning)
        }.springAnimation(value: f.items.map(\.id)).springAnimation(value: f.selected)
    }
    @ViewBuilder var options: some View {
        SettingsGroup("Checking for updates", footer: "Homebrew contacts its own servers. The automatic check only tells you; nothing is updated until you choose.") {
            SettingsRow("Check automatically") { Picker("Check automatically", selection: Binding(get: { f.schedule }, set: f.setSchedule)) { ForEach(CareSchedule.allCases) { Text($0.title).tag($0) } }.fixedSize() }
            if f.schedule != .off { SettingsRow("Tell me with") { Picker("Tell me with", selection: $f.notice) { ForEach(NoticeStyle.allCases) { Text($0.rawValue).tag($0) } }.fixedSize() } }
            SettingsRow("Include apps that update themselves", detail: "brew outdated --greedy: also lists casks whose apps have their own updater.") { Toggle("Include apps that update themselves", isOn: $f.greedy).toggleStyle(.switch) }
            SettingsRow("Skip “brew update” first", detail: "Faster, but only finds what Homebrew already knew about.") { Toggle("Skip brew update first", isOn: $f.skipUpdate).toggleStyle(.switch) }
        }
        SettingsGroup("What to list", footer: "Ignored packages are never offered for updating. Use a name such as wget, or cask/firefox for one kind only.") {
            SettingsRow("Show") { GlassTabs(selection: $f.kinds, items: Brew.Kinds.allCases.map { ($0, $0.rawValue, nil) }).fixedSize() }
            ListEditor(items: $f.ignored, placeholder: "Package to ignore", label: { $0 })
            SliderRow("Search results per kind", value: Binding(get: { f.searchLimit }, set: { f.searchLimit = ($0 / 5).rounded() * 5 }), in: 5...100) { "\(Int($0))" }
        }
    }
    private func result(_ p: BrewPackage) -> some View {
        HStack(alignment: .top, spacing: 10) {
            IconTile(p.cask ? "app.fill" : "terminal.fill", color: p.cask ? .blue : .brown, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(p.name).bold(); GlassBadge(p.cask ? "app" : "formula", color: p.cask ? .blue : .brown)
                    if !p.version.isEmpty { Text(p.version).font(.caption).foregroundStyle(.secondary) }
                    if let i = p.installed { GlassBadge(p.outdated ? "installed \(i), outdated" : "installed", color: p.outdated ? .orange : .green) }
                    if p.deprecated || p.disabled { GlassBadge(p.disabled ? "disabled" : "deprecated", color: .orange) }
                }
                Text(p.described ? (p.desc.isEmpty ? p.title : p.desc) : "No details available.").font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            if let u = URL(string: p.homepage), u.scheme == "https" { Button { NSWorkspace.shared.open(u) } label: { Image(systemName: "safari") }.buttonStyle(.borderless).accessibilityLabel("Open the web page of \(p.name)") }
            if p.installed != nil { Button("Uninstall…") { f.uninstall(p) }.disabled(f.busy != nil || !f.isRunning) }
            else { Button("Install…") { f.install(p) }.disabled(f.busy != nil || !f.isRunning || p.disabled) }
        }
    }
}
