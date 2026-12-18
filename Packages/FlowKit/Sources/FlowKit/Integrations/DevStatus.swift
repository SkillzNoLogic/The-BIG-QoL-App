import AppKit
import SwiftUI
import QoLCore

// MARK: Xcode

struct XcodeBuild: Identifiable, Equatable, Sendable {
    enum Status: String, Sendable { case succeeded = "Succeeded", warnings = "Warnings", failed = "Failed", unknown = "Stopped" }
    let id: String, project: String, scheme: String, status: Status, errors: Int, warnings: Int, start: Date, end: Date
    var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }

    /// LogStoreManifest.plist, the index Xcode and xcodebuild keep next to their build logs.
    static func parse(_ d: Data, project: String) -> [XcodeBuild] {
        guard let p = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any], let logs = p["logs"] as? [String: [String: Any]] else { return [] }
        return logs.compactMap { id, l in
            guard let s = l["timeStartedRecording"] as? Double, let e = l["timeStoppedRecording"] as? Double else { return nil }
            let o = l["primaryObservable"] as? [String: Any] ?? [:], n = { (k: String) in (o[k] as? NSNumber)?.intValue ?? 0 }
            let st: Status = switch o["highLevelStatus"] as? String { case "S": .succeeded; case "W": .warnings; case "E": .failed; default: n("totalNumberOfErrors") > 0 ? .failed : .unknown }
            return XcodeBuild(id: id, project: project, scheme: l["schemeIdentifier-schemeName"] as? String ?? project, status: st, errors: n("totalNumberOfErrors"), warnings: n("totalNumberOfWarnings"), start: Date(timeIntervalSinceReferenceDate: s), end: Date(timeIntervalSinceReferenceDate: e))
        }
    }
    /// Changes when any build log changes; lets the poll skip parsing.
    static func stamp(_ root: URL) -> String {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).sorted().map { n in "\(n)\(NoteStore.modified(root.appendingPathComponent(n + "/Logs/Build/LogStoreManifest.plist"))?.timeIntervalSince1970 ?? 0)" }.joined()
    }
    static func scan(_ root: URL, limit: Int = 30) -> [XcodeBuild] {
        ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []).flatMap { d -> [XcodeBuild] in
            guard let m = try? Data(contentsOf: d.appendingPathComponent("Logs/Build/LogStoreManifest.plist")) else { return [] }
            return parse(m, project: d.lastPathComponent.replacingOccurrences(of: "-[a-z]{28}$", with: "", options: .regularExpression))
        }.sorted { $0.end > $1.end }.prefix(limit).map { $0 }
    }
}
@MainActor final class XcodeBuildsFeature: Feature {
    /// Where the build logs are: kept when the options are reset.
    override var keysKeptOnReset: Set<String> { ["xcode-builds.folder"] }
    @Setting("xcode-builds.notify") var notify = true
    @Setting("xcode-builds.folder") var folder = ""
    @Setting("xcode-builds.onlyFailures") var onlyFailures = false
    @Setting("xcode-builds.minDuration") var minDuration = 0.0
    @Setting("xcode-builds.failureSound") var failureSound = ""
    @Setting("xcode-builds.interval") var interval = 10.0
    @Setting("xcode-builds.widgetCount") var widgetCount = 4
    /// Whether a finished build is worth a message under the user's rules.
    static func announces(_ b: XcodeBuild, onlyFailures: Bool, minDuration: Double) -> Bool { (!onlyFailures || b.status == .failed) && b.duration >= minDuration }
    @Published private(set) var builds: [XcodeBuild] = []
    private var task: Task<Void, Never>?, first = true, stamp = ""
    init() { super.init(FeatureInfo(id: "xcode-builds", title: "Xcode Builds", summary: "Shows the result, duration and error count of your latest Xcode builds from the logs on this Mac.", icon: "hammer", category: .integrations, keywords: ["ci", "build", "developer"], limitations: "Builds appear when they finish; Xcode does not publish progress. Builds with a custom -derivedDataPath are not seen.")) }
    var root: URL { URL(fileURLWithPath: folder.isEmpty ? NSHomeDirectory() + "/Library/Developer/Xcode/DerivedData" : folder) }
    override func start() throws { first = true; stamp = ""; if !Settings.isTesting { task = poll(every: interval.clamped(to: 3...300)) { [weak self] in await self?.refresh() } } }
    override func stop() { task?.cancel(); task = nil; builds = [] }
    func refresh() async {
        let r = root, old = stamp
        let (s, b) = await Task.detached(priority: .utility) { () -> (String, [XcodeBuild]?) in let s = XcodeBuild.stamp(r); return (s, s == old ? nil : XcodeBuild.scan(r)) }.value
        guard let b, !Task.isCancelled else { return }; stamp = s
        guard b != builds else { return }
        if !first, let n = b.first, n.id != builds.first?.id, n.status == .failed, !failureSound.isEmpty { NSSound(named: failureSound)?.play() }
        if !first, notify, let n = b.first, n.id != builds.first?.id, Self.announces(n, onlyFailures: onlyFailures, minDuration: minDuration) { Toast.show("\(n.scheme): \(n.status.rawValue)\(n.errors > 0 ? ", \(n.errors) errors" : "") in \(Dates.duration(n.duration))", icon: n.status == .failed ? "xmark.octagon" : "hammer") }
        first = false; builds = b
    }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "xcode-builds.recent", title: "Builds", icon: "hammer", size: .medium) { BuildsView(f: self, limit: self.widgetCount.clamped(to: 1...4)) }] }
    override var commands: [QoLCommand] { [QoLCommand(id: "xcode-builds.last", title: "Show Last Xcode Build", icon: "hammer") { [weak self] in if let b = self?.builds.first { Toast.show("\(b.scheme): \(b.status.rawValue), \(b.errors) errors, \(Dates.ago(b.end))", icon: "hammer") } else { Toast.show("No builds found", icon: "hammer") } }] }
    override var settingsView: AnyView? { AnyView(VStack(alignment: .leading, spacing: 18) { XcodeSettings(f: self); SettingsGroup("Recent") { BuildsView(f: self, limit: 12).frame(minHeight: 60) } }) }
}
struct XcodeSettings: View { @ObservedObject var f: XcodeBuildsFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Messages") {
                Toggle("Show a message when a build finishes", isOn: $f.notify)
                Toggle("Only for failed builds", isOn: $f.onlyFailures).disabled(!f.notify)
                SliderRow("Only for builds longer than", value: $f.minDuration, in: 0...600) { $0 < 1 ? "Any" : Dates.duration($0) }.disabled(!f.notify)
                SettingsRow("Sound when a build fails") { Picker("", selection: $f.failureSound) { Text("None").tag(""); ForEach(["Basso", "Funk", "Sosumi", "Bottle"], id: \.self) { Text($0).tag($0) } }.frame(width: 120).onChange(of: f.failureSound) { if !f.failureSound.isEmpty { NSSound(named: f.failureSound)?.play() } } }
            }
            SettingsGroup("Logs") {
                SettingsRow("Derived data", detail: f.root.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")) { HStack { Button("Choose…", systemImage: "folder") { if let u = pickFiles(folders: true, multiple: false).first { f.folder = u.path } }.glassButtonStyle(); if !f.folder.isEmpty { Button("Reset") { f.folder = "" }.glassButtonStyle() } }.glassGroup() }
                SettingsRow("Check every", detail: "Applies the next time the feature starts.") { Picker("", selection: $f.interval) { ForEach([5.0, 10, 30, 60], id: \.self) { Text("\(Int($0)) s") } }.frame(width: 90) }
                SettingsRow("Builds in the notch") { CountStepper("\(f.widgetCount)", value: $f.widgetCount, in: 1...4) }
            }
        }
    }
}
struct BuildsView: View {
    @ObservedObject var f: XcodeBuildsFeature; let limit: Int
    var body: some View {
        if f.builds.isEmpty { EmptyStateView(f.isRunning ? "No builds found" : "Turn on to see builds", symbol: "hammer").frame(maxHeight: .infinity) }
        else { VStack(spacing: 4) { ForEach(f.builds.prefix(limit)) { b in
            HStack(spacing: 6) {
                Image(systemName: b.status == .failed ? "xmark.circle.fill" : b.status == .warnings ? "exclamationmark.triangle.fill" : b.status == .succeeded ? "checkmark.circle.fill" : "stop.circle").symbolRenderingMode(.hierarchical).foregroundStyle(b.status == .failed ? .red : b.status == .warnings ? .yellow : b.status == .succeeded ? .green : .secondary).accessibilityLabel(b.status.rawValue)
                Text(b.scheme).lineLimit(1); Spacer(minLength: 4)
                if b.errors > 0 { Text("\(b.errors) errors").foregroundStyle(.red) }
                Text("\(Dates.duration(b.duration)) · \(Dates.ago(b.end))").foregroundStyle(.secondary).lineLimit(1)
            }.font(.caption).rowTransition()
        }; Spacer(minLength: 0) }.padding(6).springAnimation(value: f.builds.prefix(limit).map(\.id)) }
    }
}

// MARK: GitHub

enum GitHubAPI {
    struct PR: Identifiable, Equatable { let id: String; let title: String; let repo: String; let number: Int; let url: URL?; let checks: String?; let mine: Bool; let draft: Bool }
    struct Note: Identifiable, Equatable { let id: String; let title: String; let repo: String; let reason: String; let url: URL?; let date: Date? }
    struct Run: Identifiable, Equatable { let id: String; let name: String; let repo: String; let status: String; let url: URL?; let date: Date? }
    static let query = """
    query { mine: search(query: "is:open is:pr author:@me archived:false", type: ISSUE, first: 20) { nodes { ...p } } review: search(query: "is:open is:pr review-requested:@me archived:false", type: ISSUE, first: 20) { nodes { ...p } } }
    fragment p on PullRequest { id title number url isDraft repository { nameWithOwner } commits(last: 1) { nodes { commit { statusCheckRollup { state } } } } }
    """
    static func headers(_ t: String) -> [String: String] { ["Authorization": "Bearer \(t)", "Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"] }
    static func prs(_ v: JSONValue) throws -> [PR] {
        if v["data"]?.isNull != false, let e = v["errors"]?[0]?["message"]?.string { throw FeatureError("GitHub: \(e)") }
        return ["mine", "review"].flatMap { k in (v["data"]?[k]?["nodes"]?.array ?? []).compactMap { n in
            guard let id = n["id"]?.string, let t = n["title"]?.string else { return nil }
            return PR(id: "\(k)-\(id)", title: t, repo: n["repository"]?["nameWithOwner"]?.string ?? "", number: n["number"]?.int ?? 0, url: n["url"]?.string.flatMap(URL.init), checks: n["commits"]?["nodes"]?[0]?["commit"]?["statusCheckRollup"]?["state"]?.string, mine: k == "mine", draft: n["isDraft"]?.bool ?? false)
        } }
    }
    static func notes(_ v: JSONValue) -> [Note] {
        (v.array ?? []).compactMap { n in
            guard let id = n["id"]?.string, let t = n["subject"]?["title"]?.string else { return nil }
            let repo = n["repository"]?["full_name"]?.string ?? "", type = n["subject"]?["type"]?.string
            // The API gives an API address; the page for people is built from its number.
            let num = n["subject"]?["url"]?.string?.split(separator: "/").last.flatMap { Int($0) }
            let path = num.map { type == "PullRequest" ? "/pull/\($0)" : type == "Issue" ? "/issues/\($0)" : "" } ?? (type == "Release" ? "/releases" : type == "CheckSuite" ? "/actions" : "")
            return Note(id: id, title: t, repo: repo, reason: (n["reason"]?.string ?? "").replacingOccurrences(of: "_", with: " "), url: URL(string: "https://github.com/\(repo)\(path)"), date: Dates.iso(n["updated_at"]?.string))
        }
    }
    static func runs(_ v: JSONValue, repo: String) -> [Run] {
        (v["workflow_runs"]?.array ?? []).compactMap { r in r["id"]?.int.map { Run(id: "\($0)", name: r["display_title"]?.string ?? r["name"]?.string ?? "", repo: repo, status: r["conclusion"]?.string ?? r["status"]?.string ?? "", url: r["html_url"]?.string.flatMap(URL.init), date: Dates.iso(r["updated_at"]?.string)) } }
    }
    static func validRepo(_ s: String) -> Bool { s.wholeMatch(of: /[A-Za-z0-9-]+\/[A-Za-z0-9._-]+/) != nil }
}
@MainActor final class GitHubFeature: Feature {
    /// The user's repositories: kept when the options are reset.
    override var keysKeptOnReset: Set<String> { ["github.repos"] }
    static let key = "github.token"
    @Setting("github.repos") var repos: [String] = []
    @Setting("github.interval") var interval = 5.0
    @Setting("github.showMine") var showMine = true
    @Setting("github.showReviews") var showReviews = true
    @Setting("github.showDrafts") var showDrafts = true
    @Setting("github.runsPerRepo") var runsPerRepo = 5
    @Setting("github.notifyReviews") var notifyReviews = false
    private var seenReviews: Set<String>?
    /// Pull requests the user wants to see.
    var shownPRs: [GitHubAPI.PR] { prs.filter { ($0.mine ? showMine : showReviews) && (showDrafts || !$0.draft) } }
    /// Review requests not seen before; nothing on the first load.
    static func newReviews(_ prs: [GitHubAPI.PR], seen: Set<String>?) -> [GitHubAPI.PR] { guard let seen else { return [] }; return prs.filter { !$0.mine && !seen.contains($0.id) } }
    @Published private(set) var prs: [GitHubAPI.PR] = []
    @Published private(set) var notes: [GitHubAPI.Note] = []
    @Published private(set) var runs: [GitHubAPI.Run] = []
    @Published private(set) var error: String?
    @Published private(set) var noteProblem: String?
    @Published private(set) var loaded = false
    private var task: Task<Void, Never>?
    init() { super.init(FeatureInfo(id: "github", title: "GitHub", summary: "Your pull requests with their checks, review requests, notifications and workflow runs. Contacts api.github.com.", icon: "arrow.triangle.pull", category: .integrations, keywords: ["pull request", "ci", "actions"], limitations: "Needs a personal access token. GitHub offers notifications only to classic tokens with the notifications scope; fine-grained tokens show everything else.")) }
    override func start() throws { if !Settings.isTesting { task = Task { [weak self] in while !Task.isCancelled, let self { await self.refresh(); try? await Task.sleep(for: .seconds(max(1, self.interval) * 60)) } } } }
    override func stop() { task?.cancel(); task = nil; prs = []; notes = []; runs = []; loaded = false; seenReviews = nil }
    func refresh() async {
        guard let t = Keychain.get(Self.key) else { error = "Add an access token in settings"; return }
        let h = GitHubAPI.headers(t)
        do { prs = try GitHubAPI.prs(await API.value(URL(string: "https://api.github.com/graphql")!, method: "POST", headers: h, json: ["query": .string(GitHubAPI.query)])); error = nil
            if notifyReviews { for p in Self.newReviews(prs, seen: seenReviews) { Toast.show("Review requested: \(p.title)", icon: "arrow.triangle.pull") } }
            seenReviews = Set(prs.filter { !$0.mine }.map(\.id)) } catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
        do { notes = GitHubAPI.notes(try await API.value(URL(string: "https://api.github.com/notifications?per_page=30")!, headers: h)); noteProblem = nil } catch { notes = []; noteProblem = "Notifications need a classic token with the notifications scope" }
        var all: [GitHubAPI.Run] = []
        for r in repos where GitHubAPI.validRepo(r) { if let v = try? await API.value(URL(string: "https://api.github.com/repos/\(r)/actions/runs?per_page=\(runsPerRepo.clamped(to: 1...20))")!, headers: h) { all += GitHubAPI.runs(v, repo: r) } }
        if !Task.isCancelled { runs = all.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }; loaded = true }
    }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "github.overview", title: "GitHub", icon: "arrow.triangle.pull", size: .page) { GitHubView(f: self) }] }
    override var commands: [QoLCommand] { [QoLCommand(id: "github.refresh", title: "Refresh GitHub", icon: "arrow.clockwise") { [weak self] in Task { await self?.refresh() } }] }
    override var settingsView: AnyView? { AnyView(GitHubSettings(f: self)) }
}
struct StatusDot: View { let s: String?
    var body: some View {
        let x = s?.lowercased()
        let (c, i): (Color, String) = switch x { case "success": (.green, "checkmark.circle.fill"); case "failure", "error", "startup_failure", "timed_out": (.red, "xmark.circle.fill"); case "pending", "expected", "in_progress", "queued", "waiting": (.orange, "clock.fill"); default: (.secondary, "circle") }
        Image(systemName: i).symbolRenderingMode(.hierarchical).foregroundStyle(c).accessibilityLabel(x ?? "no checks")
    } }
struct GitHubView: View {
    @ObservedObject var f: GitHubFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let e = f.error { ErrorLine(e) }
            HStack(alignment: .top, spacing: 12) {
                column("Pull requests", f.shownPRs.map { p in (p.id, AnyView(StatusDot(s: p.checks)), "\(p.mine ? "" : "Review: ")\(p.title)", "\(p.repo) #\(p.number)\(p.draft ? " draft" : "")", p.url) }, f.error != nil ? "Not available" : f.loaded ? "No open pull requests" : "Loading…")
                column("Notifications", f.notes.map { n in (n.id, AnyView(Image(systemName: "bell.fill").symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)), n.title, "\(n.repo) · \(n.reason)", n.url) }, f.noteProblem ?? (f.error != nil ? "Not available" : f.loaded ? "All read" : "Loading…"))
                if !f.repos.isEmpty { column("Workflows", f.runs.map { r in (r.id, AnyView(StatusDot(s: r.status)), r.name, r.repo, r.url) }, "No runs") }
            }
        }.padding(8)
    }
    private func column(_ t: String, _ rows: [(String, AnyView, String, String, URL?)], _ empty: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(t).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if rows.isEmpty { Text(empty).font(.caption).foregroundStyle(.secondary) }
            ScrollView { VStack(alignment: .leading, spacing: 5) { ForEach(rows, id: \.0) { r in
                Button { if let u = r.4 { NSWorkspace.shared.open(u) } } label: { HStack(alignment: .firstTextBaseline, spacing: 5) { r.1.font(.caption2); VStack(alignment: .leading, spacing: 0) { Text(r.2).font(.caption).lineLimit(1); Text(r.3).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }; Spacer(minLength: 0) }.contentShape(.rect) }.buttonStyle(.plain)
            } } }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
struct GitHubSettings: View {
    @ObservedObject var f: GitHubFeature
    @State private var repo = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Account") { KeyField(title: "Access token", key: GitHubFeature.key, detail: "Scopes: repo (or public_repo) and notifications") { Task { await f.refresh() } }; SliderRow("Refresh", value: $f.interval, in: 1...60) { "\(Int($0)) min" }; if let e = f.error { ErrorLine(e) } }
            SettingsGroup("Pull requests") {
                Toggle("Show my pull requests", isOn: $f.showMine)
                Toggle("Show review requests", isOn: $f.showReviews)
                Toggle("Show drafts", isOn: $f.showDrafts)
                Toggle("Show a message for each new review request", isOn: $f.notifyReviews)
            }
            SettingsGroup("Workflow runs", footer: "Repositories as owner/name.") {
                SettingsRow("Runs per repository") { CountStepper("\(f.runsPerRepo)", value: $f.runsPerRepo, in: 1...20) }
                ForEach(f.repos, id: \.self) { r in SettingsRow(r) { Button { f.repos.removeAll { $0 == r } } label: { RemoveIcon() }.buttonStyle(.plain).accessibilityLabel("Remove \(r)") } }
                HStack { TextField("owner/name", text: $repo).textFieldStyle(.roundedBorder); Button("Add", systemImage: "plus") { f.repos.append(repo); repo = ""; Task { await f.refresh() } }.disabled(!GitHubAPI.validRepo(repo) || f.repos.contains(repo)) }
            }
        }
    }
}

// MARK: Linear

enum LinearAPI {
    static let url = URL(string: "https://api.linear.app/graphql")!
    static func query(first n: Int) -> String { query.replacingOccurrences(of: "assignedIssues(first: 50,", with: "assignedIssues(first: \(min(max(n, 1), 250)),") }
    static let query = """
    query { viewer { assignedIssues(first: 50, orderBy: updatedAt, filter: { state: { type: { nin: ["completed", "canceled"] } } }) { nodes { id identifier title url priorityLabel state { name } } } } notifications(first: 30) { nodes { id type readAt createdAt ... on IssueNotification { issue { identifier title url } } } } teams(first: 50) { nodes { id name key states { nodes { id type position } } } } }
    """
    struct Team: Equatable, Identifiable { let id: String; let name: String; let key: String; let done: String? }
    static func check(_ v: JSONValue) throws { if let e = v["errors"]?[0]?["message"]?.string { throw FeatureError("Linear: \(e)") } }
    static func issues(_ v: JSONValue) -> [TaskRow] { (v["data"]?["viewer"]?["assignedIssues"]?["nodes"]?.array ?? []).compactMap { n in n["id"]?.string.map { TaskRow(id: $0, title: n["title"]?.string ?? "", detail: [n["identifier"]?.string, n["state"]?["name"]?.string].compactMap { $0 }.joined(separator: " · "), url: n["url"]?.string.flatMap(URL.init)) } } }
    static func unread(_ v: JSONValue) -> [TaskRow] { (v["data"]?["notifications"]?["nodes"]?.array ?? []).filter { $0["readAt"]?.string == nil && $0["issue"] != nil }.compactMap { n in n["id"]?.string.map { TaskRow(id: $0, title: n["issue"]?["title"]?.string ?? "", detail: n["issue"]?["identifier"]?.string ?? "", url: n["issue"]?["url"]?.string.flatMap(URL.init)) } } }
    static func teams(_ v: JSONValue) -> [Team] { (v["data"]?["teams"]?["nodes"]?.array ?? []).compactMap { t in t["id"]?.string.map { id in Team(id: id, name: t["name"]?.string ?? "", key: t["key"]?.string ?? "", done: (t["states"]?["nodes"]?.array ?? []).filter { $0["type"]?.string == "completed" }.min { ($0["position"]?.double ?? 0) < ($1["position"]?.double ?? 0) }?["id"]?.string) } } }
    static func create(_ t: QuickTask, team: String) -> JSONValue {
        var i: [String: JSONValue] = ["title": .string(t.title), "teamId": .string(team)]
        if let d = t.due { i["dueDate"] = .string(Dates.dayKey(d)) }
        if let p = t.priority { i["priority"] = .int(["urgent": 1, "high": 2, "medium": 3, "low": 4][p] ?? 0) }
        return ["query": "mutation($input: IssueCreateInput!) { issueCreate(input: $input) { success } }", "variables": ["input": .object(i)]]
    }
    static func complete(_ id: String, state: String) -> JSONValue { ["query": "mutation($id: String!, $state: String!) { issueUpdate(id: $id, input: { stateId: $state }) { success } }", "variables": ["id": .string(id), "state": .string(state)]] }
}
@MainActor final class LinearFeature: Feature {
    /// Account connection: kept when the options are reset.
    override var keysKeptOnReset: Set<String> { ["linear.team"] }
    static let key = "linear.key"
    @Setting("linear.team") var team = ""
    @Setting("linear.interval") var interval = 300.0
    @Setting("linear.showNotifications") var showNotifications = true
    @Setting("linear.maxIssues") var maxIssues = 50
    @Setting("linear.defaultPriority") var defaultPriority = ""
    @Published private(set) var issues: [TaskRow] = []
    @Published private(set) var unread: [TaskRow] = []
    @Published private(set) var teams: [LinearAPI.Team] = []
    @Published private(set) var loaded = false
    @Published private(set) var error: String?
    private var task: Task<Void, Never>?
    init() { super.init(FeatureInfo(id: "linear", title: "Linear", summary: "Your assigned issues and unread notifications; adds and completes issues. Contacts api.linear.app.", icon: "line.3.horizontal.decrease.circle", category: .integrations, keywords: ["issues", "tasks"], limitations: "Needs a personal API key from Linear → Settings → Security & access.")) }
    override func start() throws { if !Settings.isTesting { task = poll(every: interval.clamped(to: 60...3600)) { [weak self] in await self?.refresh() } } }
    override func stop() { task?.cancel(); task = nil; issues = []; unread = []; loaded = false }
    private func call(_ j: JSONValue) async throws -> JSONValue {
        guard let k = Keychain.get(Self.key) else { throw FeatureError("Add an API key in settings") }
        let v = try await API.value(LinearAPI.url, method: "POST", headers: ["Authorization": k], json: j); try LinearAPI.check(v); return v
    }
    func refresh() async { do { let v = try await call(["query": .string(LinearAPI.query(first: maxIssues))]); issues = LinearAPI.issues(v); unread = LinearAPI.unread(v); teams = LinearAPI.teams(v); if !teams.contains(where: { $0.id == team }) { team = teams.first?.id ?? "" }; error = nil; loaded = true } catch { if !(error is CancellationError) { self.error = error.localizedDescription } } }
    func add(_ s: String) { let t = team; guard !t.isEmpty else { error = "Choose a team in settings"; return }; var q = QuickTask(s); if q.priority == nil, !defaultPriority.isEmpty { q.priority = defaultPriority }; let item = q
        Task { do { _ = try await call(LinearAPI.create(item, team: t)); Toast.show("Added to Linear"); await refresh() } catch { self.error = error.localizedDescription } } }
    func complete(_ r: TaskRow) {
        let key = r.detail.split(separator: "-").first.map(String.init)
        guard let s = teams.first(where: { $0.key == key })?.done else { error = "This team has no completed state"; return }
        Task { do { _ = try await call(LinearAPI.complete(r.id, state: s)); issues.removeAll { $0.id == r.id } } catch { self.error = error.localizedDescription } }
    }
    override var commands: [QoLCommand] { [QoLCommand(id: "linear.add", title: "Add Issue to Linear", icon: "plus.circle") { [weak self] in quickAdd("Linear") { self?.add($0) } }] }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "linear.issues", title: "Linear", icon: "line.3.horizontal.decrease.circle", size: .medium) { LinearWidget(f: self) }] }
    override var settingsView: AnyView? { AnyView(LinearSettings(f: self)) }
}
struct LinearWidget: View { @ObservedObject var f: LinearFeature; var body: some View { TaskList(rows: (f.showNotifications ? f.unread : []).map { TaskRow(id: "n" + $0.id, title: "● " + $0.title, detail: $0.detail, url: $0.url) } + f.issues, error: f.error, empty: "No open issues", loaded: f.loaded, complete: { if !$0.id.hasPrefix("n") || f.issues.contains($0) { f.complete($0) } else if let u = $0.url { NSWorkspace.shared.open(u) } }, add: f.add) } }
struct LinearSettings: View { @ObservedObject var f: LinearFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Account") { KeyField(title: "API key", key: LinearFeature.key) { Task { await f.refresh() } }
                if !f.teams.isEmpty { SettingsRow("New issues go to") { Picker("Team", selection: $f.team) { ForEach(f.teams) { Text($0.name).tag($0.id) } }.frame(width: 180) } }
                if let e = f.error { ErrorLine(e) } }
            SettingsGroup("Issues", footer: "Type !high or similar in a new issue to choose its priority yourself.") {
                SettingsRow("Priority of new issues") { Picker("", selection: $f.defaultPriority) { Text("None").tag(""); ForEach(["low", "medium", "high", "urgent"], id: \.self) { Text($0.capitalized).tag($0) } }.frame(width: 120) }
                SettingsRow("Assigned issues listed") { CountStepper("\(f.maxIssues)", value: $f.maxIssues, in: 10...250, step: 10) }
                Toggle("Show unread notifications", isOn: $f.showNotifications)
                SettingsRow("Check every", detail: "Applies the next time the feature starts.") { Picker("", selection: $f.interval) { Text("1 minute").tag(60.0); Text("5 minutes").tag(300.0); Text("15 minutes").tag(900.0); Text("1 hour").tag(3600.0) }.frame(width: 120) }
            }
        }
    }
}
