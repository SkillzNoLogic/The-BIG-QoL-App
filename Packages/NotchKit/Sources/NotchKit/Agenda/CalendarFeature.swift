import SwiftUI
import EventKit
import Combine
import QoLCore

/// Plain copy of an EventKit event; views and tests never touch EventKit.
struct AgendaEvent: Identifiable, Equatable {
    var id: String
    var title: String
    var start: Date
    var end: Date
    var allDay = false
    var color = Color.blue
    var location = ""
    var join: URL?
    var service: MeetingLink.Service?
    var declined = false

    static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.title == b.title && a.start == b.start && a.end == b.end && a.join == b.join && a.color == b.color && a.location == b.location }

    /// The event to show: running or next, preferring one that starts within ten minutes over one already going on.
    static func next(_ e: [AgendaEvent], now: Date) -> AgendaEvent? {
        let c = e.filter { !$0.allDay && !$0.declined && $0.end > now }.sorted { $0.start < $1.start }
        return c.first { $0.start > now && $0.start.timeIntervalSince(now) <= 600 } ?? c.first
    }
    static func on(_ day: Date, _ e: [AgendaEvent], _ cal: Calendar = .current) -> [AgendaEvent] {
        guard let d = cal.dateInterval(of: .day, for: day) else { return [] }
        return e.filter { $0.start < d.end && ($0.end > d.start || $0.start == d.start) }.sorted { ($0.allDay ? 0 : 1, $0.start) < ($1.allDay ? 0 : 1, $1.start) }
    }
}

@MainActor
final class CalendarFeature: Feature {
    @Published private(set) var events: [AgendaEvent] = []
    @Published private(set) var calendars: [(id: String, title: String, color: Color, account: String)] = []
    @Published var day = Date()
    @Setting("calendar-widget.hidden") var hiddenCalendars: Set<String> = []
    @Setting("calendar-widget.lead") var lead = 10.0
    @Setting("calendar-widget.declined") var showDeclined = false
    @Setting("calendar-widget.clock") var clock = ClockFormat.system
    @Setting("calendar-widget.location") var showLocation = true
    @Setting("calendar-widget.joinButton") var showJoin = true
    /// All-day events on the Home widget too.
    @Setting("calendar-widget.tileAllDay") var tileAllDay = false
    @Setting("calendar-widget.badge") var badge = Accent.automatic
    /// Days before today in the strip on the Calendar tab.
    @Setting("calendar-widget.pastDays") var pastDays = 3
    private var store: EKEventStore?
    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    private var timer: Timer?
    private var dismissed = Set<String>()

    init() {
        super.init(FeatureInfo(id: "calendar-widget", title: "Calendar", summary: "Your next events in the notch, with a button to join video calls.",
                               icon: "calendar", category: .notch, permissions: [.calendar], keywords: ["events", "meeting", "agenda", "zoom", "icloud", "google"],
                               limitations: "Shows every account added to macOS under Internet Accounts, including iCloud and Google."))
    }
    override func start() throws {
        store = EKEventStore()
        tokens.append((.default, NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.reload() } }))
        for n in [NSWorkspace.didWakeNotification] {
            tokens.append((NSWorkspace.shared.notificationCenter, NSWorkspace.shared.notificationCenter.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.reload() } }))
        }
        let t = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        t.tolerance = 5; timer = t
        reload()
    }
    override func stop() {
        tokens.forEach { $0.0.removeObserver($0.1) }; tokens = []
        timer?.invalidate(); timer = nil; store = nil; events = []; calendars = []
        LiveActivities.shared.end("calendar")
    }

    private var loadedDay = Date.distantPast
    func reload() {
        guard let store, !Settings.isTesting else { return }
        loadedDay = Calendar.current.startOfDay(for: .now)
        let hidden = hiddenCalendars, showDeclined = showDeclined
        let from = Calendar.current.date(byAdding: .day, value: -7, to: loadedDay) ?? .now, to = Calendar.current.date(byAdding: .day, value: 30, to: loadedDay) ?? .now
        Task.detached(priority: .userInitiated) {
            let cals = store.calendars(for: .event)
            let shown = cals.filter { !hidden.contains($0.calendarIdentifier) }
            let found = shown.isEmpty ? [] : store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: shown)).map(Self.convert).filter { showDeclined || !$0.declined }
            let list = cals.map { (id: $0.calendarIdentifier, title: $0.title, color: Color(cgColor: $0.cgColor), account: $0.source?.title ?? "") }.sorted { ($0.account, $0.title) < ($1.account, $1.title) }
            await MainActor.run { [weak self] in
                guard let self, self.store === store else { return }
                self.events = found; self.calendars = list; self.tick()
            }
        }
    }
    nonisolated static func convert(_ e: EKEvent) -> AgendaEvent {
        let link = MeetingLink.find(in: [e.url?.absoluteString, e.location, e.notes])
        let no = e.attendees?.first(where: \.isCurrentUser)?.participantStatus == .declined || e.status == .canceled
        return AgendaEvent(id: "\(e.calendarItemIdentifier)@\(e.startDate.timeIntervalSince1970)", title: e.title ?? "Untitled", start: e.startDate, end: e.endDate, allDay: e.isAllDay,
                           color: e.calendar.map { Color(cgColor: $0.cgColor) } ?? .blue, location: e.location ?? "", join: link?.url, service: link?.service, declined: no)
    }

    private func tick() {
        if Calendar.current.startOfDay(for: .now) != loadedDay { reload(); return }
        objectWillChange.send()
        // Shown from a few minutes before until five minutes after the start.
        guard let e = AgendaEvent.next(events, now: .now), !dismissed.contains(e.id), e.start.timeIntervalSinceNow <= lead * 60, e.start.timeIntervalSinceNow > -300 else { LiveActivities.shared.end("calendar"); return }
        LiveActivities.shared.post(Self.activity(e, clock: clock))
    }
    static func activity(_ e: AgendaEvent, clock: ClockFormat = .system) -> LiveActivity {
        LiveActivity(id: "calendar", kind: .calendar, title: e.title, subtitle: e.start <= .now ? "Started at " + clock.time(e.start) : "Starts " + e.start.relativeShort(clock: clock), leadingWidth: 22, trailingWidth: 58, tab: "calendar-widget.page", tint: e.color) {
            Image(systemName: e.join != nil ? "video.fill" : "calendar").font(.system(size: 12, weight: .semibold)).foregroundStyle(e.color)
        } trailing: { Text(e.start.relativeShort(clock: clock)).foregroundStyle(e.color).lineLimit(1).fixedSize() }
    }
    /// What the Home widget lists: the next two that have not ended.
    static func upcoming(_ events: [AgendaEvent], now: Date, allDay: Bool) -> [AgendaEvent] {
        Array(events.filter { !$0.declined && $0.end > now && (allDay || !$0.allDay) }.sorted { ($0.allDay ? 0 : 1, $0.start) < ($1.allDay ? 0 : 1, $1.start) }.prefix(2))
    }
    /// Days shown in the strip on the Calendar tab, relative to today.
    static func stripDays(past: Int) -> Range<Int> { let p = past.clamped(0...7); return -p..<(14 - p) }
    var next: AgendaEvent? { AgendaEvent.next(events, now: .now) }
    func join(_ e: AgendaEvent) {
        guard let u = e.join, let s = e.service else { return }
        dismissed.insert(e.id); LiveActivities.shared.end("calendar")
        MeetingLink.open(u, s)
    }
    func joinNext() {
        let soon = events.filter { $0.join != nil && !$0.declined && $0.end > .now && $0.start.timeIntervalSinceNow < 3600 }
        if let e = AgendaEvent.next(soon, now: .now) { join(e) } else { Toast.show("No call in the next hour", icon: "video.slash") }
    }
    func quickAdd(_ text: String) -> String? {
        let p = NaturalDate.parse(text)
        guard !p.title.isEmpty else { return "Type a title" }
        guard let store, let cal = store.defaultCalendarForNewEvents else { return "No calendar accepts new events" }
        let e = EKEvent(eventStore: store)
        e.title = p.title; e.calendar = cal
        let start = p.date ?? day
        if p.hasTime { e.startDate = start; e.endDate = start.addingTimeInterval(3600) }
        else { e.isAllDay = true; e.startDate = Calendar.current.startOfDay(for: start); e.endDate = e.startDate }
        do { try store.save(e, span: .thisEvent); day = start; reload(); return nil } catch { return error.localizedDescription }
    }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "calendar-widget.join", title: "Join Next Meeting", icon: "video", keywords: ["zoom", "meet", "teams"]) { [weak self] in self?.joinNext() },
         QoLCommand(id: "calendar-widget.show", title: "Show Calendar in Notch", icon: "calendar") { NotchFeature.show(tab: "calendar-widget.page") }]
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "calendar-widget.tile", title: "Next Events", icon: "calendar", size: .medium) { CalendarTile(f: self) },
         NotchWidget(id: "calendar-widget.page", title: "Calendar", icon: "calendar", size: .page) { CalendarPage(f: self) }]
    }
    override var settingsView: AnyView? { AnyView(CalendarSettings(f: self)) }
    /// Tests and previews.
    func inject(_ e: [AgendaEvent]) { events = e }
}

private struct CalendarSettings: View {
    @ObservedObject var f: CalendarFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Calendars") {
                if f.calendars.isEmpty { EmptyStateView("No calendars yet", message: "Turn this on to choose calendars.", symbol: "calendar").padding(-20) }
                ForEach(f.calendars, id: \.id) { c in
                    HStack {
                        Circle().fill(c.color).frame(width: 9, height: 9); Text(c.title); Text(c.account).font(.caption).foregroundStyle(.secondary); Spacer()
                        Toggle(c.title, isOn: Binding(get: { !f.hiddenCalendars.contains(c.id) }, set: { on in
                            if on { f.hiddenCalendars.remove(c.id) } else { f.hiddenCalendars.insert(c.id) }; f.reload()
                        })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                }
            }
            SettingsGroup("Behaviour") {
                SliderRow("Announce before", value: $f.lead, in: 1...60) { "\(Int($0)) min" }
                SwitchRow("Join buttons for video calls", isOn: $f.showJoin)
                StepperRow("Past days on the Calendar tab", value: $f.pastDays, in: 0...7)
            }
            SettingsGroup("Content") {
                SwitchRow("Locations", isOn: $f.showLocation)
                SwitchRow("All-day events on the Home widget", isOn: $f.tileAllDay)
                SettingsRow("Show declined events") { Toggle("", isOn: $f.showDeclined).toggleStyle(.switch).onChange(of: f.showDeclined) { f.reload() } }
            }
            SettingsGroup("Appearance") {
                ChoiceRow("Times", ClockFormat.allCases, selection: $f.clock) { $0.title }
                AccentRow("Today", detail: "Colour of today's date on the widget and the tab.", selection: $f.badge, automatic: Ink.red, automaticHelp: "Red")
            }
        }
    }
}

struct EventRow: View {
    let e: AgendaEvent
    var showDay = false
    var clock = ClockFormat.system
    var showLocation = true
    var showJoin = true
    let join: () -> Void
    var body: some View {
        let running = e.start <= .now && e.end > .now && !e.allDay
        HStack(spacing: 9) {
            Capsule().fill(e.color).frame(width: 3.5)
            VStack(alignment: .leading, spacing: 1) {
                Text(e.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1).strikethrough(e.declined)
                HStack(spacing: 4) {
                    Text(e.allDay ? "All day" : (showDay && !Calendar.current.isDateInToday(e.start) ? e.start.formatted(.dateTime.weekday(.abbreviated)) + " " : "") + clock.time(e.start) + " – " + clock.time(e.end))
                    if running { GlassBadge("Now", color: e.color) }
                    if showLocation, !e.location.isEmpty, e.join == nil || !showJoin { Text("· " + e.location).lineLimit(1) }
                }.font(.system(size: 11)).foregroundStyle(Ink.secondary)
            }
            Spacer(minLength: 4)
            if showJoin, e.join != nil, e.end > .now { Button("Join", action: join).buttonStyle(PillButtonStyle(tint: Ink.green, prominent: e.start.timeIntervalSinceNow < 900)).help("Join with \(e.service?.rawValue ?? "browser")") }
        }.frame(height: 34).opacity(e.end < .now ? 0.5 : 1)
    }
}

struct CalendarTile: View {
    @ObservedObject var f: CalendarFeature
    var body: some View {
        let up = CalendarFeature.upcoming(f.events, now: .now, allDay: f.tileAllDay)
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 0) {
                Text(.now, format: .dateTime.weekday(.abbreviated)).font(.system(size: 11, weight: .bold)).textCase(.uppercase).foregroundStyle(f.badge.color(Ink.red))
                Text(.now, format: .dateTime.day()).notchNumber(34)
                Text(.now, format: .dateTime.month(.abbreviated)).notchCaption()
            }.frame(width: 48).frame(maxHeight: .infinity)
            if up.isEmpty { EmptyHint(icon: "checkmark.circle", title: "Nothing coming up") }
            else {
                VStack(spacing: 10) {
                    ForEach(up) { e in EventRow(e: e, showDay: true, clock: f.clock, showLocation: f.showLocation, showJoin: f.showJoin) { f.join(e) }.transition(.move(edge: .bottom).combined(with: .opacity)) }
                }.frame(maxHeight: .infinity).springAnimation(value: up.map(\.id))
            }
        }
    }
}

struct CalendarPage: View {
    @ObservedObject var f: CalendarFeature
    @State private var text = ""
    @State private var error: String?
    @Namespace private var ns
    var body: some View {
        let cal = Calendar.current, today = cal.startOfDay(for: .now), list = AgendaEvent.on(f.day, f.events)
        VStack(spacing: 10) {
            HStack(spacing: 4) {
                ForEach(CalendarFeature.stripDays(past: f.pastDays), id: \.self) { i in
                    let d = cal.date(byAdding: .day, value: i, to: today) ?? today, on = cal.isDate(d, inSameDayAs: f.day)
                    Button { withAnimation(Motion.content) { f.day = d } } label: {
                        VStack(spacing: 2) {
                            Text(d, format: .dateTime.weekday(.narrow)).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(on ? Color.black.opacity(0.6) : Ink.tertiary)
                            Text(d, format: .dateTime.day()).font(.system(size: 14, weight: .semibold, design: .rounded)).foregroundStyle(on ? .black : i == 0 ? f.badge.color(Ink.red) : i < 0 ? Ink.tertiary : Ink.primary)
                            Circle().fill(on ? .black.opacity(0.5) : Ink.secondary).frame(width: 3.5, height: 3.5).opacity(AgendaEvent.on(d, f.events).isEmpty ? 0 : 1)
                        }.frame(maxWidth: .infinity).frame(height: 44)
                            // The highlight slides to the picked day.
                            .background { if on { Color.clear.notchCard(11, tint: .white.opacity(0.95)).matchedGeometryEffect(id: "day", in: ns) } }.contentShape(.rect)
                    }.buttonStyle(PressStyle()).accessibilityLabel(d.formatted(date: .complete, time: .omitted)).accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            Group {
                if list.isEmpty { EmptyHint(icon: "sun.max", title: cal.isDateInToday(f.day) ? "Nothing today" : "Nothing planned") }
                else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(list) { e in EventRow(e: e, clock: f.clock, showLocation: f.showLocation, showJoin: f.showJoin) { f.join(e) }.padding(.leading, 8).padding(.trailing, 6).padding(.vertical, 3).notchCard(11).hoverLift(1.01) }
                        }.glassGroup(spacing: 3)
                    }.scrollIndicators(.never)
                }
            }
            // Each day's list cross-fades into the next.
            .id(f.day).transition(.opacity.combined(with: .offset(y: 6)))
            NotchField("New event, for example “Lunch with Sam Friday at 12:30”", text: $text, icon: "plus") { error = f.quickAdd(text); if error == nil { text = "" } }
                .overlay(alignment: .trailing) { if let error { Text(error).font(.system(size: 11)).foregroundStyle(Ink.red).padding(.trailing, 10).transition(.opacity) } }
                .springAnimation(value: error)
        }
    }
}
