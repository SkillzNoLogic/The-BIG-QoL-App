import SwiftUI
import AppKit
import QoLCore

/// "Pip", a small original pixel creature. Pure state: needs fall over time, mood follows what the Mac is doing.
struct PetState: Codable, Equatable {
    enum Mood: String { case sleeping, dancing, typing, hot, hungry, sad, happy, idle }
    struct Signals: Equatable {
        var idle = 0.0, keysPerMinute = 0.0, cpu = 0.0, music = false
        /// Drops what the pet should not react to.
        func only(music m: Bool, typing: Bool, cpu c: Bool) -> Signals {
            Signals(idle: idle, keysPerMinute: typing ? keysPerMinute : 0, cpu: c ? cpu : 0, music: m && music)
        }
    }
    /// 0...1
    var food = 0.8, joy = 0.8
    var last = Date()
    var born = Date()

    mutating func age(to now: Date, rate: Double = 1) {
        // At most half a day counts, so a holiday is not a tragedy.
        let h = min(12, max(0, now.timeIntervalSince(last) / 3600)) * max(0, rate)
        food = max(0, food - h * 0.06); joy = max(0, joy - h * 0.05); last = now
    }
    mutating func feed() { food = min(1, food + 0.25); joy = min(1, joy + 0.05) }
    mutating func stroke() { joy = min(1, joy + 0.15) }
    func mood(_ s: Signals, sleepAfter: Double = 240) -> Mood {
        if s.idle > sleepAfter { return .sleeping }
        if s.music { return .dancing }
        if s.cpu > 0.8 { return .hot }
        if s.keysPerMinute > 60 { return .typing }
        if food < 0.2 { return .hungry }
        if joy < 0.2 { return .sad }
        return joy > 0.7 && food > 0.5 ? .happy : .idle
    }
    static func caption(_ m: Mood, _ name: String) -> String {
        switch m { case .sleeping: "\(name) is asleep"; case .dancing: "\(name) likes this song"; case .typing: "\(name) is typing along"; case .hot: "Your Mac is working hard"; case .hungry: "\(name) is hungry"; case .sad: "\(name) wants attention"; case .happy: "\(name) is happy"; case .idle: "\(name) is looking around" }
    }
}

/// 14 × 12 pixels. B body, D shade, E eye, W glint, C cheek, M mouth, Z sleep, S sweat, N note.
enum PetSprite {
    static func rows(_ m: PetState.Mood, frame f: Int) -> [String] {
        let up = f % 2 == 0
        var r = ["..............", "...BB....BB...", "...BBB..BBB...", "..BBBBBBBBBB..", "..BBBBBBBBBB..", ".BBBBBBBBBBBB.", ".BBBBBBBBBBBB.", ".BBBBBBBBBBBB.", ".BBBBBBBBBBBB.", "..BBBBBBBBBB..", "..DDDDDDDDDD..", "...DD....DD..."]
        func set(_ y: Int, _ x: Int, _ c: Character) { var a = Array(r[y]); if a.indices.contains(x) { a[x] = c; r[y] = String(a) } }
        func eyes(_ c: Character, _ dx: Int = 0) { for x in [4, 9] { set(5, x + dx, c); set(6, x + dx, c) } }
        switch m {
        case .sleeping: for x in [3, 4, 5, 8, 9, 10] { set(6, x, "E") }; set(f % 3 == 0 ? 1 : 0, 12, "Z"); set(f % 3 == 0 ? 0 : 2, 13, "Z")
        case .hot: eyes("E"); set(5, 4, "B"); set(5, 9, "B"); set(up ? 3 : 4, 12, "S"); set(up ? 2 : 3, 12, "S"); set(8, 6, "M"); set(8, 7, "M")
        case .sad, .hungry: eyes("E"); set(8, 6, "M"); set(8, 7, "M"); set(9, 5, "M"); set(9, 8, "M")
        case .dancing: for x in [3, 5, 8, 10] { set(6, x, "E") }; set(5, 4, "E"); set(5, 9, "E"); set(8, 6, "M"); set(8, 7, "M"); set(up ? 0 : 1, up ? 12 : 1, "N"); set(up ? 1 : 2, up ? 12 : 1, "N")
        case .typing: eyes("E"); set(6, 4, up ? "W" : "E"); set(8, 6, "M"); set(8, 7, "M"); set(11, up ? 3 : 4, "B"); set(11, up ? 10 : 9, "B")
        case .happy: eyes("E"); set(5, 4, "W"); set(5, 9, "W"); set(7, 5, "M"); set(8, 6, "M"); set(8, 7, "M"); set(7, 8, "M")
        case .idle: let blink = f % 9 == 8; if blink { for x in [4, 9] { set(6, x, "E") } } else { eyes("E", f % 6 >= 4 ? 1 : 0) }; set(8, 6, "M"); set(8, 7, "M")
        }
        if [.happy, .dancing, .typing, .idle].contains(m) { set(7, 2, "C"); set(7, 11, "C") }
        return r
    }
    static func color(_ c: Character, hue: Double) -> Color? {
        switch c {
        case "B": Color(hue: hue, saturation: 0.48, brightness: 1); case "D": Color(hue: hue, saturation: 0.6, brightness: 0.78)
        case "E", "M": Color(hue: hue, saturation: 0.7, brightness: 0.18); case "W", "Z": .white; case "C": Color(red: 1, green: 0.55, blue: 0.6)
        case "S": Ink.blue; case "N": Ink.yellow; default: nil
        }
    }
}
struct PetView: View {
    let mood: PetState.Mood, hue: Double
    var still = false
    var body: some View {
        TimelineView(.periodic(from: .now, by: still || Motion.reduced ? 3600 : mood == .typing || mood == .dancing ? 0.3 : mood == .sleeping ? 0.9 : 0.5)) { t in
            let f = still ? 0 : Int(t.date.timeIntervalSinceReferenceDate / (mood == .typing || mood == .dancing ? 0.3 : mood == .sleeping ? 0.9 : 0.5))
            Canvas { g, s in
                let p = min(s.width / 14, s.height / 13), x0 = (s.width - p * 14) / 2, hop = mood == .dancing && f % 2 == 0 ? 0 : p
                for (y, r) in PetSprite.rows(mood, frame: f).enumerated() { for (x, c) in r.enumerated() {
                    guard let k = PetSprite.color(c, hue: hue) else { continue }
                    // A hair of overlap hides seams between pixels.
                    g.fill(Path(CGRect(x: x0 + CGFloat(x) * p, y: CGFloat(y) * p + hop, width: p + 0.3, height: p + 0.3)), with: .color(k))
                } }
            }
        }.accessibilityLabel("Pet, \(mood.rawValue)")
    }
}

enum CPULoad {
    static func ticks() -> (busy: UInt64, total: UInt64)? {
        var i = host_cpu_load_info(), n = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self(); defer { mach_port_deallocate(mach_task_self_, host) }
        let r = withUnsafeMutablePointer(to: &i) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &n) } }
        guard r == KERN_SUCCESS else { return nil }
        let t = i.cpu_ticks, busy = UInt64(t.0) + UInt64(t.1) + UInt64(t.3)
        return (busy, busy + UInt64(t.2))
    }
}

@MainActor
final class NotchPetFeature: Feature {
    /// Reset to defaults keeps these. The pet itself and its name.
    override var keysKeptOnReset: Set<String> { ["notch-pet.state", "notch-pet.name"] }
    @Setting("notch-pet.state") private(set) var pet = PetState()
    @Setting("notch-pet.name") var name = "Pip"
    @Setting("notch-pet.hue") var hue = 0.45
    @Setting("notch-pet.closed") var showClosed = true
    @Setting("notch-pet.animate") var animate = true
    @Setting("notch-pet.music") var reactMusic = true
    @Setting("notch-pet.typing") var reactTyping = true
    @Setting("notch-pet.cpu") var reactCPU = true
    /// How fast food and joy run down.
    @Setting("notch-pet.pace") var pace = PetPace.normal
    /// Minutes without input before it falls asleep.
    @Setting("notch-pet.sleepAfter") var sleepAfter = 4.0
    @Published private(set) var mood = PetState.Mood.idle
    @Published private(set) var hearts = 0
    private var timer: Timer?
    private var keys: UInt32 = 0
    private var cpu: (busy: UInt64, total: UInt64)?
    private let step = 3.0

    init() {
        super.init(FeatureInfo(id: "notch-pet", title: "Notch Pet", summary: "A small pixel pet that reacts to typing, music, a busy processor and breaks. Feed it and stroke it.", icon: "pawprint", category: .notch, keywords: ["tamagotchi", "fun"],
                               limitations: "It counts key presses to notice typing. It never sees which keys."))
    }
    override func start() throws {
        pet.age(to: .now, rate: pace.rate); keys = Self.keyCount(); cpu = CPULoad.ticks()
        let t = Timer.scheduledTimer(withTimeInterval: step, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        t.tolerance = 1; timer = t; publish()
    }
    override func stop() { timer?.invalidate(); timer = nil; pet.age(to: .now, rate: pace.rate); LiveActivities.shared.end("pet") }
    override func settingsDidReset() { if isRunning { publish() } }
    private static func keyCount() -> UInt32 { CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown) }
    private func tick() {
        let k = Self.keyCount(), typed = k &- keys; keys = k
        var load = 0.0
        if let a = cpu, let b = CPULoad.ticks() { if b.total > a.total, b.busy >= a.busy { load = Double(b.busy - a.busy) / Double(b.total - a.total) }; cpu = b }
        let s = PetState.Signals(idle: CGEventType(rawValue: ~0).map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) } ?? 0, keysPerMinute: typed > 10_000 ? 0 : Double(typed) / step * 60, cpu: load, music: NowPlayingFeature.shared?.media.playing ?? false)
        if Date().timeIntervalSince(pet.last) > 300 { pet.age(to: .now, rate: pace.rate) }
        let m = pet.mood(s.only(music: reactMusic, typing: reactTyping, cpu: reactCPU), sleepAfter: sleepAfter.clamped(1...60) * 60)
        if m != mood { mood = m; publish() }
    }
    func publish() {
        guard showClosed else { LiveActivities.shared.end("pet"); return }
        let m = mood, h = hue, still = !animate
        LiveActivities.shared.post(LiveActivity(id: "pet", kind: .pet, title: PetState.caption(m, name), leadingWidth: 24, trailingWidth: 24, tab: nil, tint: Color(hue: h, saturation: 0.5, brightness: 1)) { PetView(mood: m, hue: h, still: still).frame(width: 22, height: 20) } trailing: { EmptyView() })
    }
    func feed() { pet.age(to: .now, rate: pace.rate); pet.feed(); hearts += 1 }
    func stroke() { pet.age(to: .now, rate: pace.rate); pet.stroke(); hearts += 1 }
    func inject(_ m: PetState.Mood) { mood = m }
    override var commands: [QoLCommand] { [QoLCommand(id: "notch-pet.feed", title: "Feed Pet", icon: "carrot") { [weak self] in self?.feed(); Toast.show("\(self?.name ?? "Pet") says thanks", icon: "carrot.fill") }] }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "notch-pet.tile", title: "Pet", icon: "pawprint.fill", size: .small) { PetTile(f: self) }] }
    override var settingsView: AnyView? { AnyView(PetSettings(f: self)) }
}
enum PetPace: String, Codable, CaseIterable, Identifiable {
    case slow, normal, fast
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var rate: Double { switch self { case .slow: 0.5; case .normal: 1; case .fast: 2 } }
}

private struct PetSettings: View {
    @ObservedObject var f: NotchPetFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Pet", footer: "Together since \(f.pet.born.formatted(date: .long, time: .omitted))") {
                SettingsRow("Name") { TextField("Name", text: $f.name).textFieldStyle(.roundedBorder).frame(width: 140) }
                SettingsRow("Colour") { Slider(value: $f.hue, in: 0...1) { Text("Colour") }.frame(width: 180).tint(Color(hue: f.hue, saturation: 0.5, brightness: 1)).onChange(of: f.hue) { if f.isRunning { f.publish() } } }
                SettingsRow("Show next to the closed notch") { Toggle("", isOn: $f.showClosed).toggleStyle(.switch).onChange(of: f.showClosed) { if f.isRunning { f.publish() } } }
                SwitchRow("Move", detail: "Off keeps it still, which also saves a little energy.", isOn: $f.animate).onChange(of: f.animate) { if f.isRunning { f.publish() } }
            }
            SettingsGroup("Reacts to", footer: "Key presses are only counted; the pet never sees which keys.") {
                SwitchRow("Music playing", isOn: $f.reactMusic)
                SwitchRow("Typing", isOn: $f.reactTyping)
                SwitchRow("A busy processor", isOn: $f.reactCPU)
                SliderRow("Falls asleep after", value: $f.sleepAfter, in: 1...30) { "\(Int($0)) min" }
            }
            SettingsGroup("Care") {
                ChoiceRow("Gets hungry and lonely", PetPace.allCases, selection: $f.pace) { $0.title }
            }
        }
    }
}
struct PetTile: View {
    @ObservedObject var f: NotchPetFeature
    @State private var heart = false
    var body: some View {
        VStack(spacing: 4) {
            Button { f.stroke() } label: { PetView(mood: f.mood, hue: f.hue, still: !f.animate).frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect) }.buttonStyle(PressStyle()).help("Stroke \(f.name)").accessibilityLabel("Stroke \(f.name)")
                .overlay(alignment: .top) { Image(systemName: "heart.fill").font(.system(size: 13)).foregroundStyle(Ink.pink).opacity(heart ? 1 : 0).scaleEffect(heart ? 1.15 : 0.6).offset(y: heart ? -6 : 10).symbolEffect(.bounce, value: f.hearts) }
            HStack(spacing: 7) {
                VStack(spacing: 3) { need("carrot.fill", f.pet.food, Ink.orange, "Food"); need("heart.fill", f.pet.joy, Ink.pink, "Joy") }
                GlyphButton("carrot.fill", "Feed \(f.name)", size: 24, tint: Ink.orange) { f.feed() }
            }
        }
        .help(PetState.caption(f.mood, f.name))
        .onChange(of: f.hearts) { Motion.animate { heart = true }; DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { withAnimation(Motion.gentle) { heart = false } } }
    }
    private func need(_ i: String, _ v: Double, _ c: Color, _ l: String) -> some View { HStack(spacing: 5) { Image(systemName: i).font(.system(size: 8)).foregroundStyle(c).frame(width: 10); LevelBar(value: v, color: c, height: 4, label: l).frame(height: 8) } }
}
