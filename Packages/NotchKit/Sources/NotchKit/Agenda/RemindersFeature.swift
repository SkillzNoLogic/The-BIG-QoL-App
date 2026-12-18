import SwiftUI
import EventKit
import QoLCore

struct AgendaReminder: Identifiable, Equatable {
    var id: String
    var title: String
    var due: Date?
    var hasTime = false
    var list = ""
    var color = Color.orange
    var priority = 0
    var done = false
    func overdue(_ now: Date = .now) -> Bool { due.map { hasTime ? $0 < now : $0 < Calendar.current.startOfDay(for: now) } ?? false }

    static func sorted(_ r: [AgendaReminder], by order: ReminderSort) -> [AgendaReminder] {
        switch order {
        case .due: sorted(r)
        case .priority: r.sorted { ($0.priority == 0 ? 10 : $0.priority, $0.due ?? .distantFuture, $0.title) < ($1.priority == 0 ? 10 : $1.priority, $1.due ?? .distantFuture, $1.title) }
        case .title: r.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
    }
    static func sorted(_ r: [AgendaReminder]) -> [AgendaReminder] {
        // EventKit: 1 is highest, 0 is none
        r.sorted { (($0.due ?? .distantFuture), $0.priority == 0 ? 10 : $0.priority, $0.title) < (($1.due ?? .distantFuture), $1.priority == 0 ? 10 : $1.priority, $1.title) }
    }
}

@MainActor
final class RemindersFeature: Feature {
    @Published private(set) var items: [AgendaReminder] = []
    @Published private(set) var lists: [(id: String, title: String, color: Color)] = []
    @Setting("reminders-widget.list") var target = ""
    @Setting("reminders-widget.onlyDue") var onlyDue = false
    @Setting("reminders-widget.sort") var sort = ReminderSort.due
    @Setting("reminders-widget.tileCount") var tileCount = 3
    @Setting("reminders-widget.showList") var showList = false
    @Setting("reminders-widget.showDates") var showDates = true
    @Setting("reminders-widget.clock") var clock = ClockFormat.system
    private var store: EKEventStore?
    private var token: NSObjectProtocol?

    init() {
        super.init(FeatureInfo(id: "reminders-widget", title: "Reminders", summary: "See, add and complete reminders from the notch.",
                               icon: "checklist", category: .notch, permissions: [.reminders], keywords: ["todo", "tasks"]))
    }
    override func start() throws {
        store = EKEventStore()
        token = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.reload() } }
        reload()
    }
    override func stop() {
        if let token { NotificationCenter.default.removeObserver(token) }
        token = nil; store = nil; items = []; lists = []
    }
    func reload() {
        guard let store, !Settings.isTesting else { return }
        lists = store.calendars(for: .reminder).map { ($0.calendarIdentifier, $0.title, Color(cgColor: $0.cgColor)) }
        store.fetchReminders(matching: store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)) { [weak self] found in
            let r = AgendaReminder.sorted((found ?? []).map { r in
                let c = r.dueDateComponents
                return AgendaReminder(id: r.calendarItemIdentifier, title: r.title ?? "Untitled", due: c.flatMap { Calendar.current.date(from: $0) }, hasTime: c?.hour != nil,
                                      list: r.calendar?.title ?? "", color: r.calendar.map { Color(cgColor: $0.cgColor) } ?? .orange, priority: r.priority)
            })
            DispatchQueue.main.async { MainActor.assumeIsolated { if self?.store === store { self?.items = r } } }
        }
    }
    func complete(_ r: AgendaReminder) {
        guard let i = items.firstIndex(where: { $0.id == r.id }) else { return }
        items[i].done.toggle()
        let done = items[i].done
        guard let store, let e = store.calendarItem(withIdentifier: r.id) as? EKReminder else { return }
        e.isCompleted = done
        do { try store.save(e, commit: true) } catch { items[i].done = !done; Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") }
    }
    /// Returns an error text, or nil when saved.
    func add(_ text: String) -> String? {
        let p = NaturalDate.parse(text)
        guard !p.title.isEmpty else { return "Type a reminder" }
        guard let store, let cal = store.calendar(withIdentifier: target) ?? store.defaultCalendarForNewReminders() else { return "No list accepts new reminders" }
        let r = EKReminder(eventStore: store); r.title = p.title; r.calendar = cal
        if let d = p.date {
            r.dueDateComponents = Calendar.current.dateComponents(p.hasTime ? [.year, .month, .day, .hour, .minute] : [.year, .month, .day], from: d)
            if p.hasTime { r.addAlarm(EKAlarm(absoluteDate: d)) }
        }
        do { try store.save(r, commit: true); reload(); return nil } catch { return error.localizedDescription }
    }
    /// Items arrive sorted by due date already.
    var shown: [AgendaReminder] { let r = onlyDue ? items.filter { $0.due != nil } : items; return sort == .due ? r : AgendaReminder.sorted(r, by: sort) }
    func inject(_ r: [AgendaReminder]) { items = r }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "reminders-widget.show", title: "Show Reminders in Notch", icon: "checklist") { NotchFeature.show(tab: "reminders-widget.page") }]
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "reminders-widget.tile", title: "Reminders", icon: "checklist", size: .medium) { RemindersTile(f: self) },
         NotchWidget(id: "reminders-widget.page", title: "Reminders", icon: "checklist", size: .page) { RemindersPage(f: self) }]
    }
    override var settingsView: AnyView? { AnyView(RemindersSettings(f: self)) }
}

enum ReminderSort: String, Codable, CaseIterable, Identifiable {
    case due, priority, title
    var id: String { rawValue }
    var title: String { switch self { case .due: "Due date"; case .priority: "Priority"; case .title: "Title" } }
}

private struct RemindersSettings: View {
    @ObservedObject var f: RemindersFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Content") {
                ChoiceRow("Order", ReminderSort.allCases, selection: $f.sort) { $0.title }
                StepperRow("Reminders on the Home widget", value: $f.tileCount, in: 1...3)
                SwitchRow("Only show reminders with a date", isOn: $f.onlyDue)
                SwitchRow("Due dates", isOn: $f.showDates)
                SwitchRow("Name of the list", isOn: $f.showList)
            }
            SettingsGroup("Appearance") {
                ChoiceRow("Times", ClockFormat.allCases, selection: $f.clock) { $0.title }
            }
            SettingsGroup("Adding") {
                SettingsRow("Add new reminders to") {
                    Picker("List", selection: $f.target) { Text("Default list").tag(""); ForEach(f.lists, id: \.id) { Text($0.title).tag($0.id) } }.fixedSize()
                }
            }
        }
    }
}

struct ReminderRow: View {
    @ObservedObject var f: RemindersFeature
    let r: AgendaReminder
    var body: some View {
        HStack(spacing: 8) {
            Button { withAnimation(Motion.content) { f.complete(r) } } label: {
                Image(systemName: r.done ? "checkmark.circle.fill" : "circle").font(.system(size: 15, weight: .medium)).foregroundStyle(r.color).contentTransition(.symbolEffect(.replace)).symbolEffect(.bounce, value: r.done)
            }.buttonStyle(PressStyle()).accessibilityLabel(r.done ? "Mark \(r.title) as not done" : "Complete \(r.title)")
            Text(r.title).font(.system(size: 12.5, weight: .medium)).lineLimit(1).strikethrough(r.done).foregroundStyle(r.done ? Ink.tertiary : Ink.primary)
            if f.showList, !r.list.isEmpty { GlassBadge(r.list, color: r.color) }
            Spacer(minLength: 4)
            if f.showDates, let d = r.due {
                Text(Calendar.current.isDateInToday(d) ? (r.hasTime ? f.clock.time(d) : "Today") : Calendar.current.isDateInTomorrow(d) ? "Tomorrow" : d.formatted(.dateTime.day().month(.abbreviated)))
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(r.overdue() && !r.done ? Ink.red : Ink.secondary)
            }
        }.frame(height: 24)
    }
}

struct RemindersTile: View {
    @ObservedObject var f: RemindersFeature
    var body: some View {
        if f.shown.isEmpty { EmptyHint(icon: "checkmark.circle", title: "All done") }
        else {
            VStack(spacing: 8) {
                ForEach(f.shown.prefix(f.tileCount.clamped(1...3))) { ReminderRow(f: f, r: $0).transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .move(edge: .leading).combined(with: .opacity))) }
            }.frame(maxHeight: .infinity)
        }
    }
}

struct RemindersPage: View {
    @ObservedObject var f: RemindersFeature
    @State private var text = ""
    @State private var error: String?
    var body: some View {
        VStack(spacing: 10) {
            NotchField("New reminder, for example “Water plants tomorrow at 9”", text: $text, icon: "plus") { error = f.add(text); if error == nil { text = "" } }
                .overlay(alignment: .trailing) { if let error { Text(error).font(.system(size: 11)).foregroundStyle(Ink.red).padding(.trailing, 10).transition(.opacity) } }
                .springAnimation(value: error)
            if f.shown.isEmpty { EmptyHint(icon: "checkmark.circle", title: "All done") }
            else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(f.shown) {
                            ReminderRow(f: f, r: $0).padding(.horizontal, 10).frame(height: 32).notchCard(10).hoverLift(1.01)
                                .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity), removal: .move(edge: .leading).combined(with: .opacity)))
                        }
                    }.glassGroup(spacing: 3)
                }.scrollIndicators(.never)
            }
        }
    }
}
