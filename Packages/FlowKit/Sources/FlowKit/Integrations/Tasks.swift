import AppKit
import SwiftUI
import EventKit
import QoLCore

/// "Call Ana tomorrow at 5pm #work !high" → title, date, tags, priority.
struct QuickTask: Equatable {
    var title = "", due: Date?, hasTime = false, tags: [String] = [], priority: String?
    init(_ s: String, now: Date = Date(), calendar cal: Calendar = .current) {
        var words = s.split(separator: " ").map(String.init)
        words.removeAll { w in
            if w.hasPrefix("#"), w.count > 1, w.dropFirst().contains(where: \.isLetter) { tags.append(String(w.dropFirst())); return true }
            if w.hasPrefix("!"), ["low", "medium", "high", "urgent"].contains(w.dropFirst().lowercased()) { priority = w.dropFirst().lowercased(); return true }
            return false
        }
        var clock: (Int, Int)?
        if let l = words.last, let t = Self.time(l, strict: !(words.count > 1 && words[words.count - 2].lowercased() == "at")) { clock = t; words.removeLast(); if words.last?.lowercased() == "at" { words.removeLast() } }
        for n in stride(from: min(4, words.count - 1), through: 1, by: -1) {
            var tail: [String] = Array(words.suffix(n)), used = n
            if ["on", "by", "due"].contains(tail[0].lowercased()) { tail.removeFirst() }
            let phrase = tail.joined(separator: " ")
            guard !phrase.isEmpty else { continue }
            var d = phrase.contains(where: \.isLetter) || phrase.contains("-") ? DateCalculator.date(phrase, now: now, cal, prefer: .future) : nil
            if d == nil, let m = phrase.lowercased().wholeMatch(of: /in (\d{1,3}) (day|week|month)s?/) { d = cal.date(byAdding: m.2 == "day" ? .day : m.2 == "week" ? .weekOfYear : .month, value: Int(m.1)!, to: cal.startOfDay(for: now)) }
            // A lone short word such as "sun" or "may" at the end is more likely part of the sentence.
            if n == 1, let w = tail.first, ["sun", "mon", "sat", "wed", "now"].contains(w.lowercased()) { d = nil }
            guard let d else { continue }
            if words.count > used, ["on", "by"].contains(words[words.count - used - 1].lowercased()) { used += 1 }
            guard words.count > used else { continue }
            due = d; words.removeLast(used); break
        }
        if let (h, m) = clock {
            let base = due ?? now
            var d = cal.date(bySettingHour: h, minute: m, second: 0, of: base)
            if due == nil, let x = d, x < now { d = cal.date(byAdding: .day, value: 1, to: x) }
            due = d; hasTime = true
        }
        title = words.joined(separator: " ")
    }
    private static func time(_ s: String, strict: Bool) -> (Int, Int)? {
        guard let m = s.lowercased().wholeMatch(of: /(\d{1,2})(?::(\d{2}))?(am|pm)?/), var h = Int(m.1) else { return nil }
        if strict, m.2 == nil, m.3 == nil { return nil }
        if let p = m.3 { guard (1...12).contains(h) else { return nil }; h = h % 12 + (p == "pm" ? 12 : 0) }
        let min = m.2.flatMap { Int($0) } ?? 0
        return h < 24 && min < 60 ? (h, min) : nil
    }
}

struct TaskRow: Identifiable, Equatable { let id: String; let title: String; var detail = ""; var url: URL? }
struct TaskList: View {
    let rows: [TaskRow], error: String?, empty: String
    var loaded = true
    var complete: ((TaskRow) -> Void)?
    var add: ((String) -> Void)?
    @State private var text = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let add { HStack(spacing: 6) { Image(systemName: "plus.circle.fill").symbolRenderingMode(.hierarchical).foregroundStyle(Color.accentColor); TextField("Add task", text: $text).textFieldStyle(.plain).onSubmit { if !text.trimmed.isEmpty { add(text.trimmed); text = "" } } }.font(.caption).glassField(radius: 10, height: 26) }
            if let error { ErrorLine(error) } else if rows.isEmpty { Text(loaded ? empty : "Loading…").font(.caption).foregroundStyle(.secondary) }
            ScrollView {
                VStack(spacing: 3) {
                    ForEach(rows) { r in
                        HStack(spacing: 6) {
                            if let complete { Button { complete(r) } label: { Image(systemName: "circle").symbolRenderingMode(.hierarchical).foregroundStyle(.secondary) }.buttonStyle(.plain).accessibilityLabel("Complete \(r.title)") }
                            Button { if let u = r.url { NSWorkspace.shared.open(u) } } label: { Text(r.title).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading) }.buttonStyle(.plain).disabled(r.url == nil)
                            Text(r.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }.font(.caption).rowTransition()
                    }
                }
                // Completed tasks fade out and new ones slide in.
                .springAnimation(value: rows.map(\.id))
            }
        }.padding(6)
    }
}
@MainActor func quickAdd(_ where_: String, _ go: (String) -> Void) { if let s = askText("New Task in \(where_)", "For example: Call Ana tomorrow at 5pm #work", button: "Add")?.trimmed, !s.isEmpty { go(s) } }

// MARK: Things

enum Things {
    /// `when` is used for tasks without a date ("today", "evening", "someday"); `tags` are added to every task.
    static func addURL(_ t: QuickTask, calendar: Calendar = .current, when: String = "", tags extra: [String] = [], reveal: Bool = false) -> URL? {
        var q = [("title", t.title)]
        if let d = t.due { let c = calendar.dateComponents([.hour, .minute], from: d); q.append(("when", Dates.dayKey(d, calendar) + (t.hasTime ? String(format: "@%02d:%02d", c.hour ?? 0, c.minute ?? 0) : ""))) }
        else if !when.isEmpty { q.append(("when", when)) }
        var tags = t.tags; for x in extra where !tags.contains(x) { tags.append(x) }
        if !tags.isEmpty { q.append(("tags", tags.joined(separator: ","))) }
        if reveal { q.append(("reveal", "true")) }
        return API.url("things:///add", q)
    }
    static let lists = ["Today", "Inbox", "Upcoming", "Anytime", "Someday"]
}
@MainActor final class ThingsFeature: Feature {
    @Setting("things3.list") var list = "Today"
    @Setting("things3.interval") var interval = 120.0
    @Setting("things3.when") var when = ""
    @Setting("things3.tags") var tags = ""
    @Setting("things3.reveal") var reveal = false
    @Published private(set) var rows: [TaskRow] = []
    @Published private(set) var error: String?
    private var task: Task<Void, Never>?
    init() { super.init(FeatureInfo(id: "things3", title: "Things", summary: "Adds tasks to Things and shows your Today list.", icon: "checkmark.square", category: .integrations, keywords: ["todo", "tasks", "cultured code"], limitations: "Needs Things 3 for Mac. Reading the Today list asks for permission to control Things. The list is refreshed only while Things is open, so that BigQoL never starts it by itself.")) }
    static var installed: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.culturedcode.ThingsMac") != nil }
    private var appRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: "com.culturedcode.ThingsMac").isEmpty }
    override func start() throws { guard Self.installed || Settings.isTesting else { throw FeatureError("Things is not installed") }; if !Settings.isTesting { task = poll(every: interval.clamped(to: 30...3600)) { [weak self] in await self?.refresh() } } }
    override func stop() { task?.cancel(); task = nil; rows = [] }
    var extraTags: [String] { tags.split(separator: ",").map { String($0).trimmed.replacingOccurrences(of: "#", with: "") }.filter { !$0.isEmpty } }
    func add(_ s: String) { if let u = Things.addURL(QuickTask(s), when: when, tags: extraTags, reveal: reveal), NSWorkspace.shared.open(u) { Toast.show("Added to Things") } else { Toast.show("Things could not be opened", icon: "exclamationmark.triangle") } }
    private func jxa(_ s: String) async -> ShellResult { await Shell.run("/usr/bin/osascript", ["-l", "JavaScript", "-"], input: s, timeout: 30) }
    func refresh() async {
        guard appRunning else { error = "Open Things to see the \(list) list"; rows = []; return }
        let name = Things.lists.contains(list) ? list : "Today"
        let r = await jxa("JSON.stringify(Application('Things3').lists.byName(\(JSONValue.string(name).text)).toDos().filter(t => t.status() === 'open').slice(0, 50).map(t => ({id: t.id(), name: t.name()})))")
        guard r.ok, let v = JSONValue(text: r.stdout.trimmed)?.array else { error = r.stderr.contains("-1743") ? "Allow control of Things in Privacy & Security → Automation" : "Things did not answer"; return }
        error = nil; rows = v.compactMap { t in t["id"]?.string.map { TaskRow(id: $0, title: t["name"]?.string ?? "", url: API.url("things:///show", [("id", $0)])) } }
    }
    func complete(_ r: TaskRow) { rows.removeAll { $0.id == r.id }; Task { let x = await jxa("Application('Things3').toDos.byId(\(JSONValue.string(r.id).text)).status = 'completed'"); if !x.ok { error = x.stderr.trimmed }; await refresh() } }
    override var commands: [QoLCommand] { [QoLCommand(id: "things3.add", title: "Add Task to Things", icon: "checkmark.square") { [weak self] in quickAdd("Things") { self?.add($0) } }] }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "things3.today", title: "Things", icon: "checkmark.square", size: .medium) { ThingsWidget(f: self) }] }
    override var settingsView: AnyView? { AnyView(ThingsSettings(f: self)) }
}
struct ThingsSettings: View {
    @ObservedObject var f: ThingsFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("List", footer: "Read only while Things is open, so that BigQoL never starts it by itself.") {
                SettingsRow("Show") { Picker("", selection: $f.list) { ForEach(Things.lists, id: \.self) { Text($0) } }.frame(width: 140).onChange(of: f.list) { Task { await f.refresh() } } }
                SettingsRow("Check every", detail: "Applies the next time the feature starts.") { Picker("", selection: $f.interval) { Text("1 minute").tag(60.0); Text("2 minutes").tag(120.0); Text("5 minutes").tag(300.0); Text("15 minutes").tag(900.0) }.frame(width: 120) }
            }
            SettingsGroup("New tasks", footer: "A date typed in the task always wins, for example “Call Ana friday”.") {
                SettingsRow("Without a date, put in") { Picker("", selection: $f.when) { Text("Inbox").tag(""); Text("Today").tag("today"); Text("This Evening").tag("evening"); Text("Anytime").tag("anytime"); Text("Someday").tag("someday") }.frame(width: 140) }
                SettingsRow("Always add tags", detail: "Separated by commas") { TextField("None", text: $f.tags).textFieldStyle(.roundedBorder).frame(width: 160) }
                Toggle("Show the new task in Things", isOn: $f.reveal)
            }
        }
    }
}
struct ThingsWidget: View { @ObservedObject var f: ThingsFeature; var body: some View { TaskList(rows: f.rows, error: f.error, empty: "Nothing left for today", complete: f.complete, add: f.add) } }

// MARK: Reminders

@MainActor final class RemindersFeature: Feature {
    /// The chosen account list: kept when the options are reset.
    override var keysKeptOnReset: Set<String> { ["reminders-add.list"] }
    @Setting("reminders-add.list") var listID = ""
    @Setting("reminders-add.daysAhead") var daysAhead = 0
    @Setting("reminders-add.showOverdue") var showOverdue = true
    @Setting("reminders-add.onlyThisList") var onlyThisList = false
    @Setting("reminders-add.alarm") var alarm = true
    @Published private(set) var rows: [TaskRow] = []
    @Published private(set) var lists: [(id: String, title: String)] = []
    @Published private(set) var error: String?
    private var store: EKEventStore?, observer: NSObjectProtocol?
    init() { super.init(FeatureInfo(id: "reminders-add", title: "Reminders", summary: "Adds reminders in plain words, such as “Pay rent 1 feb at 9am”, and shows what is due today.", icon: "list.bullet.circle", category: .integrations, permissions: [.reminders], keywords: ["todo", "task", "apple"])) }
    override func start() throws {
        guard !Settings.isTesting else { return }
        let s = EKEventStore(); store = s
        lists = s.calendars(for: .reminder).map { ($0.calendarIdentifier, $0.title) }
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: s, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        refresh()
    }
    override func stop() { if let observer { NotificationCenter.default.removeObserver(observer) }; observer = nil; store = nil; rows = []; lists = [] }
    func refresh() {
        guard let store else { return }
        let today = Calendar.current.startOfDay(for: Date())
        let end = Calendar.current.date(byAdding: .day, value: 1 + max(0, daysAhead), to: today)
        let only = onlyThisList ? store.calendar(withIdentifier: listID).map { [$0] } : nil, overdue = showOverdue
        store.fetchReminders(matching: store.predicateForIncompleteReminders(withDueDateStarting: overdue ? nil : today, ending: end, calendars: only)) { [weak self] r in
            let out = (r ?? []).prefix(50).map { x -> TaskRow in
                let d = x.dueDateComponents.flatMap { Calendar.current.date(from: $0) }
                return TaskRow(id: x.calendarItemIdentifier, title: x.title ?? "", detail: d.map { $0 < today ? "Overdue" : !Calendar.current.isDateInToday($0) ? $0.formatted(.dateTime.weekday(.abbreviated)) : x.dueDateComponents?.hour == nil ? "Today" : $0.formatted(date: .omitted, time: .shortened) } ?? "")
            }
            // A fetch that finishes after stop() must not bring the rows back.
            Task { @MainActor in guard let self, self.store != nil else { return }; self.rows = out }
        }
    }
    func add(_ s: String) {
        guard let store else { return }
        let t = QuickTask(s), r = EKReminder(eventStore: store)
        r.title = t.title + t.tags.map { " #\($0)" }.joined()
        guard let cal = store.calendar(withIdentifier: listID) ?? store.defaultCalendarForNewReminders() else { error = "There is no list to add to"; return }
        r.calendar = cal
        if let d = t.due { r.dueDateComponents = Calendar.current.dateComponents(t.hasTime ? [.year, .month, .day, .hour, .minute] : [.year, .month, .day], from: d); if t.hasTime, alarm { r.addAlarm(EKAlarm(absoluteDate: d)) } }
        r.priority = switch t.priority { case "urgent", "high": 1; case "medium": 5; case "low": 9; default: 0 }
        do { try store.save(r, commit: true); Toast.show("Added to \(cal.title)"); refresh() } catch { self.error = error.localizedDescription }
    }
    func complete(_ r: TaskRow) {
        guard let x = store?.calendarItem(withIdentifier: r.id) as? EKReminder else { return }
        x.isCompleted = true
        do { try store?.save(x, commit: true); rows.removeAll { $0.id == r.id } } catch { self.error = error.localizedDescription }
    }
    override var commands: [QoLCommand] { [QoLCommand(id: "reminders-add.add", title: "Add Reminder", icon: "list.bullet.circle") { [weak self] in quickAdd("Reminders") { self?.add($0) } }] }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "reminders-add.today", title: "Reminders", icon: "list.bullet.circle", size: .medium) { RemindersWidget(f: self) }] }
    override var settingsView: AnyView? { AnyView(RemindersSettings(f: self)) }
}
struct RemindersWidget: View { @ObservedObject var f: RemindersFeature; var body: some View { TaskList(rows: f.rows, error: f.error, empty: "Nothing due today", complete: f.complete, add: f.add) } }
struct RemindersSettings: View { @ObservedObject var f: RemindersFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Adding") {
                SettingsRow("Add to list") { Picker("List", selection: $f.listID) { Text("Default").tag(""); ForEach(f.lists, id: \.id) { Text($0.title).tag($0.id) } }.frame(width: 180) }
                SettingsRow("Alert at the time given", detail: "“Pay rent 1 feb at 9am” also rings at 9:00.") { Toggle("", isOn: $f.alarm) }
            }
            SettingsGroup("Showing") {
                SettingsRow("Due within") { Picker("", selection: $f.daysAhead) { Text("Today").tag(0); Text("Tomorrow").tag(1); Text("3 days").tag(2); Text("A week").tag(6) }.frame(width: 120).onChange(of: f.daysAhead) { f.refresh() } }
                Toggle("Include overdue reminders", isOn: $f.showOverdue).onChange(of: f.showOverdue) { f.refresh() }
                Toggle("Only the list above", isOn: $f.onlyThisList).onChange(of: f.onlyThisList) { f.refresh() }.disabled(f.listID.isEmpty)
            }
        }
    }
}

// MARK: Plane

struct PlaneAPI {
    var base: String, workspace: String, token: String
    struct Named: Equatable, Identifiable, Codable, Sendable { let id: String; let name: String; var group: String?; var identifier: String? }
    struct Item: Equatable { let id: String; let name: String; let number: Int; let priority: String; let state: String? }
    static func validBase(_ s: String) -> Bool { guard let u = URL(string: s), let h = u.host else { return false }; return u.scheme == "https" || (u.scheme == "http" && ["localhost", "127.0.0.1"].contains(h)) }
    private func url(_ path: String, _ q: [(String, String)] = []) throws -> URL {
        guard Self.validBase(base), !workspace.isEmpty, let w = workspace.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-_"))),
              let u = API.url(base.trimmingCharacters(in: .init(charactersIn: "/")) + "/api/v1/workspaces/\(w)/" + path, q) else { throw FeatureError("Check the Plane address (https) and workspace") }
        return u
    }
    private var headers: [String: String] { ["X-API-Key": token] }
    static func rows(_ v: JSONValue) -> [JSONValue] { v["results"]?.array ?? v.array ?? [] }
    static func named(_ v: JSONValue) -> [Named] { rows(v).compactMap { r in r["id"]?.string.map { Named(id: $0, name: r["name"]?.string ?? "", group: r["group"]?.string, identifier: r["identifier"]?.string) } } }
    /// `state` is an id, or an object when the server expands it.
    static func items(_ v: JSONValue) -> [Item] { rows(v).compactMap { r in r["id"]?.string.map { Item(id: $0, name: r["name"]?.string ?? "", number: r["sequence_id"]?.int ?? 0, priority: r["priority"]?.string ?? "none", state: r["state"]?.string ?? r["state"]?["id"]?.string) } } }
    func projects() async throws -> [Named] { Self.named(try await API.value(url("projects/"), headers: headers)) }
    func states(_ p: String) async throws -> [Named] { Self.named(try await API.value(url("projects/\(p)/states/"), headers: headers)) }
    func items(_ p: String) async throws -> [Item] {
        var out: [Item] = [], cursor: String?
        for _ in 0..<5 {
            let v = try await API.value(url("projects/\(p)/work-items/", [("per_page", "100"), ("order_by", "-created_at")] + (cursor.map { [("cursor", $0)] } ?? [])), headers: headers)
            out += Self.items(v)
            guard v["next_page_results"]?.bool == true, let c = v["next_cursor"]?.string else { break }; cursor = c
        }
        return out
    }
    static func body(_ t: QuickTask) -> JSONValue {
        var o: [String: JSONValue] = ["name": .string(t.title)]
        if let p = t.priority { o["priority"] = .string(p) }
        if let d = t.due { o["target_date"] = .string(Dates.dayKey(d)) }
        return .object(o)
    }
    func create(_ p: String, _ t: QuickTask) async throws { _ = try await API.send(url("projects/\(p)/work-items/"), method: "POST", headers: headers, json: Self.body(t)) }
    func setState(_ p: String, _ id: String, _ state: String) async throws { _ = try await API.send(url("projects/\(p)/work-items/\(id)/"), method: "PATCH", headers: headers, json: ["state": .string(state)]) }
}
@MainActor final class PlaneFeature: Feature {
    /// Account connection: kept when the options are reset.
    override var keysKeptOnReset: Set<String> { ["plane-tasks.base", "plane-tasks.workspace", "plane-tasks.project"] }
    static let key = "plane.token"
    @Setting("plane-tasks.base") var base = "https://api.plane.so"
    @Setting("plane-tasks.workspace") var workspace = ""
    @Setting("plane-tasks.project") var project = ""
    @Setting("plane-tasks.interval") var interval = 300.0
    @Setting("plane-tasks.defaultPriority") var defaultPriority = ""
    @Setting("plane-tasks.minPriority") var minPriority = "none"
    @Setting("plane-tasks.byPriority") var byPriority = false
    static let priorities = ["none", "low", "medium", "high", "urgent"]
    /// Hides items below `min` and, if asked, puts the most urgent first. Otherwise the server's order (newest first) stays.
    static func arrange(_ items: [PlaneAPI.Item], min: String, byPriority: Bool) -> [PlaneAPI.Item] {
        let rank = { (p: String) in priorities.firstIndex(of: p) ?? 0 }, floor = rank(min)
        let kept = items.filter { rank($0.priority) >= floor }
        return byPriority ? kept.enumerated().sorted { rank($0.element.priority) == rank($1.element.priority) ? $0.offset < $1.offset : rank($0.element.priority) > rank($1.element.priority) }.map(\.element) : kept
    }
    @Published private(set) var projects: [PlaneAPI.Named] = []
    @Published private(set) var rows: [TaskRow] = []
    @Published private(set) var error: String?
    @Published private(set) var loaded = false
    private var states: [PlaneAPI.Named] = [], task: Task<Void, Never>?
    init() { super.init(FeatureInfo(id: "plane-tasks", title: "Plane", summary: "Lists, adds and completes work items of a Plane project. Contacts the Plane server you enter.", icon: "airplane", category: .integrations, keywords: ["issues", "tasks", "project"], limitations: "Needs an API token from Plane → Profile settings. Uses the current work-items API; self-hosted servers older than that API are not supported.")) }
    private var api: PlaneAPI? { guard !workspace.isEmpty, let t = Keychain.get(Self.key) else { return nil }; return PlaneAPI(base: base, workspace: workspace, token: t) }
    override func start() throws { if !Settings.isTesting { task = poll(every: interval.clamped(to: 60...3600)) { [weak self] in await self?.refresh() } } }
    override func stop() { task?.cancel(); task = nil; rows = []; projects = []; states = []; loaded = false }
    func refresh() async {
        guard let api else { error = "Enter workspace and API token in settings"; return }
        do {
            projects = try await api.projects()
            if !projects.contains(where: { $0.id == project }) { project = projects.first?.id ?? "" }
            guard let p = projects.first(where: { $0.id == project }) else { rows = []; error = "This workspace has no projects"; return }
            states = try await api.states(p.id)
            let closed = Set(states.filter { ["completed", "cancelled"].contains($0.group) }.map(\.id)), names = Dictionary(states.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
            let web = base == "https://api.plane.so" ? "https://app.plane.so" : base
            rows = Self.arrange(try await api.items(p.id).filter { !closed.contains($0.state ?? "") }, min: minPriority, byPriority: byPriority).map { i in
                TaskRow(id: i.id, title: i.name, detail: [p.identifier.map { "\($0)-\(i.number)" }, i.state.flatMap { names[$0] }].compactMap { $0 }.joined(separator: " · "), url: URL(string: "\(web)/\(workspace)/projects/\(p.id)/issues/\(i.id)"))
            }
            error = nil; loaded = true
        } catch is CancellationError {} catch { self.error = error.localizedDescription }
    }
    func add(_ s: String) { guard let api, !project.isEmpty else { Toast.show("Plane: add your token and choose a project first; “\(s.prefix(40))” was not added", icon: "exclamationmark.triangle"); return }; let p = project; var t = QuickTask(s); if t.priority == nil, !defaultPriority.isEmpty { t.priority = defaultPriority }; let item = t
        Task { do { try await api.create(p, item); Toast.show("Added to Plane"); await refresh() } catch { self.error = error.localizedDescription } } }
    func complete(_ r: TaskRow) {
        guard let api, let done = states.first(where: { $0.group == "completed" }) else { error = "This project has no “completed” state to move the item to"; return }; let p = project
        Task { do { try await api.setState(p, r.id, done.id); rows.removeAll { $0.id == r.id } } catch { self.error = error.localizedDescription } }
    }
    override var commands: [QoLCommand] { [QoLCommand(id: "plane-tasks.add", title: "Add Work Item to Plane", icon: "airplane") { [weak self] in quickAdd("Plane") { self?.add($0) } }] }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "plane-tasks.list", title: "Plane", icon: "airplane", size: .medium) { PlaneWidget(f: self) }] }
    override var settingsView: AnyView? { AnyView(PlaneSettings(f: self)) }
}
struct PlaneWidget: View { @ObservedObject var f: PlaneFeature; var body: some View { TaskList(rows: f.rows, error: f.error, empty: "No open work items", loaded: f.loaded, complete: f.complete, add: f.add) } }
struct PlaneSettings: View { @ObservedObject var f: PlaneFeature
    var body: some View { VStack(alignment: .leading, spacing: 18) { SettingsGroup("Account") {
        SettingsRow("Server") { TextField("Server", text: $f.base).textFieldStyle(.roundedBorder).frame(width: 220) }
        SettingsRow("Workspace", detail: "The name in your Plane web address") { TextField("Workspace", text: $f.workspace).textFieldStyle(.roundedBorder).frame(width: 220) }
        KeyField(title: "API token", key: PlaneFeature.key) { Task { await f.refresh() } }
        if !f.projects.isEmpty { SettingsRow("Project") { Picker("Project", selection: $f.project) { ForEach(f.projects) { Text($0.name).tag($0.id) } }.frame(width: 180).onChange(of: f.project) { Task { await f.refresh() } } } }
        if let e = f.error { ErrorLine(e) }
        Button("Check") { Task { await f.refresh() } }
    }
    SettingsGroup("Work items", footer: "Type !high or similar in a new item to choose its priority yourself.") {
        SettingsRow("Priority of new items") { Picker("", selection: $f.defaultPriority) { Text("None").tag(""); ForEach(PlaneFeature.priorities.dropFirst(), id: \.self) { Text($0.capitalized).tag($0) } }.frame(width: 120) }
        SettingsRow("Show items from priority") { Picker("", selection: $f.minPriority) { ForEach(PlaneFeature.priorities, id: \.self) { Text($0 == "none" ? "All" : $0.capitalized).tag($0) } }.frame(width: 120).onChange(of: f.minPriority) { Task { await f.refresh() } } }
        Toggle("Most urgent first", isOn: $f.byPriority).onChange(of: f.byPriority) { Task { await f.refresh() } }
        SettingsRow("Check every", detail: "Applies the next time the feature starts.") { Picker("", selection: $f.interval) { Text("1 minute").tag(60.0); Text("5 minutes").tag(300.0); Text("15 minutes").tag(900.0); Text("1 hour").tag(3600.0) }.frame(width: 120) }
    }
    } } }
