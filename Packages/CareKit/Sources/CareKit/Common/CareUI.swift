import SwiftUI
import QoLCore

// CareKit's pieces of the app's Liquid Glass look. Everything here is built from QoLCore's glass helpers,
// so it is real Liquid Glass on macOS 26 and frosted material on macOS 15.

/// The symbol and colour shown for a group of items (cleaner categories, uninstaller folders, file kinds, apps…).
enum CareIcon {
    static func group(_ name: String) -> (symbol: String, color: Color) {
        let n = name.lowercased()
        func has(_ w: String...) -> Bool { w.contains { n.contains($0) } }
        switch true {
        case n == "app", n.hasSuffix(".app"): return ("app.dashed", .blue)
        case has("whatsapp"): return ("phone.bubble.fill", .green)
        case has("telegram"): return ("paperplane.fill", .cyan)
        case has("signal"): return ("bubble.left.fill", .blue)
        case has("slack"): return ("number", .purple)
        case has("discord"): return ("gamecontroller.fill", .indigo)
        case has("wechat"): return ("message.fill", .green)
        case n == "messages": return ("message.fill", .green)
        case has("browser"): return ("safari.fill", .blue)
        case has("xcode", "simulator"): return ("hammer.fill", .blue)
        case has("developer"): return ("chevron.left.forwardslash.chevron.right", .indigo)
        case has("crash"): return ("exclamationmark.triangle.fill", .orange)
        case has("log"): return ("doc.text.fill", .gray)
        case has("temporary", "temp"): return ("clock.arrow.circlepath", .teal)
        case has("installer", "disk image"): return ("shippingbox.fill", .brown)
        case has("iphone", "ipad"): return ("iphone", .gray)
        case has("window state", "saved application state"): return ("macwindow", .mint)
        case has("mail"): return ("envelope.fill", .blue)
        case has("cache", "httpstorage", "webkit", "cookie"): return ("internaldrive.fill", .purple)
        case has("video", "movie"): return ("film.fill", .pink)
        case has("image", "photo"): return ("photo.fill", .orange)
        case has("audio", "music"): return ("music.note", .red)
        case has("archive"): return ("archivebox.fill", .brown)
        case has("document"): return ("doc.fill", .blue)
        case has("application support"): return ("folder.fill", .blue)
        case has("preference"): return ("gearshape.fill", .gray)
        case has("container", "group"): return ("square.stack.3d.up.fill", .teal)
        case has("launch", "daemon", "helper"): return ("gearshape.2.fill", .orange)
        case has("recent", "apple menu"): return ("clock.fill", .indigo)
        case has("empty folder"): return ("folder", .gray)
        case has("appledouble", "view settings", ".ds_store"): return ("doc.badge.gearshape.fill", .gray)
        case has("copies"): return ("doc.on.doc.fill", .orange)
        case has("trash", "emptying"): return ("trash.fill", .gray)
        default: return ("folder.fill", .secondary)
        }
    }
}

// SummaryTile, GlassSearchField, GlassBadge and StatusStrip come from QoLCore, so CareKit looks and moves like every other module.


/// A symbol that bounces once each time `trigger` changes (a scan or clean-up finished). Still with Reduce Motion.
private struct BounceOn<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    let trigger: V
    func body(content: Content) -> some View {
        if reduce { content } else { content.symbolEffect(.bounce, value: trigger) }
    }
}


extension View {
    /// Bounces an SF Symbol once whenever `trigger` changes.
    func bounce<V: Equatable>(on trigger: V) -> some View { modifier(BounceOn(trigger: trigger)) }
    /// A card that acts as a button: dips when pressed, lifts under the pointer.
    func pressableCard() -> some View { buttonStyle(.pressable).hoverLift() }
}

/// A disclosure chevron that turns with the app spring.
struct Chevron: View {
    let expanded: Bool
    var body: some View {
        Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            .rotationEffect(.degrees(expanded ? 90 : 0)).springAnimation(value: expanded).accessibilityHidden(true)
    }
}

/// The red minus that removes one entry from a list the user made.
struct RemoveButton: View {
    let label: String
    let action: () -> Void
    init(_ label: String, action: @escaping () -> Void) { self.label = label; self.action = action }
    var body: some View {
        Button(action: action) { Image(systemName: "minus.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .red).imageScale(.large) }
            .buttonStyle(.pressable).accessibilityLabel("Remove \(label)").help("Remove")
    }
}

/// The one obvious thing to do on a page: icon, a short line of help and the main button, on a glass card.
struct MainActionCard<Actions: View>: View {
    let title: String, detail: String?, symbol: String, color: Color
    var busy = false
    @ViewBuilder var actions: () -> Actions
    @Environment(\.accessibilityReduceMotion) private var reduce
    init(_ title: String, detail: String? = nil, symbol: String, color: Color = .accentColor, busy: Bool = false, @ViewBuilder actions: @escaping () -> Actions) {
        self.title = title; self.detail = detail; self.symbol = symbol; self.color = color; self.busy = busy; self.actions = actions
    }
    var body: some View {
        HStack(spacing: 14) {
            IconTile(symbol, color: color, size: 40).symbolEffect(.pulse, isActive: busy && !reduce)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                if let detail { Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) { actions() }.fixedSize()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(radius: GlassStyle.card, tint: color.opacity(0.12))
    }
}

/// A short line of help under a control or at the top of a card.
struct HelpText: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
}

/// A coloured level bar for percentages (batteries, fans, processor), in the system's capacity style.
struct LevelBar: View {
    let value: Double
    var color: Color = .accentColor
    var body: some View {
        Gauge(value: min(1, max(0, value))) { EmptyView() }.gaugeStyle(.linearCapacity).tint(color).labelsHidden()
    }
}

extension View {
    /// The main action of a page: a prominent glass button.
    func primaryAction() -> some View { glassButtonStyle(prominent: true) }
    /// The main action when it removes or stops something: prominent glass, tinted red.
    func destructiveAction() -> some View { glassButtonStyle(prominent: true).tint(.red) }
    /// Glass buttons for every button inside that does not choose its own style.
    func careControls() -> some View { glassButtonStyle() }
}

/// A check box whose label carries the kind's coloured icon, for "what to look for" grids.
struct KindToggle: View {
    let title: String
    @Binding var isOn: Bool
    var symbol: String? = nil, color: Color? = nil
    var body: some View {
        let i = CareIcon.group(title)
        Toggle(isOn: $isOn) {
            HStack(spacing: 6) { IconTile(symbol ?? i.symbol, color: color ?? i.color, size: 18); Text(title) }
        }.accessibilityLabel(title)
    }
}
