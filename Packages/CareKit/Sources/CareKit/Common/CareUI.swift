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

/// A summary number on a glass card: what was found, what is ticked, what is free.
struct SummaryTile: View {
    let symbol: String, color: Color, title: String, value: String
    var detail: String? = nil
    var body: some View {
        HStack(spacing: 10) {
            IconTile(symbol, color: color, size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text(value).font(.title3.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7).contentTransition(.numericText())
                if let detail { Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(radius: GlassStyle.control + 2)
        .accessibilityElement(children: .combine)
    }
}

/// A search field in a glass capsule, as in Apple's own toolbars.
struct GlassSearchField: View {
    let prompt: String
    @Binding var text: String
    var onSubmit: () -> Void = {}
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(prompt, text: $text).textFieldStyle(.plain).onSubmit(onSubmit)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .glassSurface(Capsule(), interactive: true)
    }
}

/// A small coloured label ("Apple", "pinned", "in use") on tinted glass.
struct GlassBadge: View {
    let text: String
    var color: Color = .secondary
    init(_ text: String, color: Color = .secondary) { self.text = text; self.color = color }
    var body: some View {
        Text(text).font(.caption2.weight(.medium)).foregroundStyle(color == .secondary ? Color.secondary : color)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .glassSurface(Capsule(), tint: color == .secondary ? nil : color.opacity(0.35))
    }
}

/// A one-line status (busy, done, warning) on a soft glass strip.
struct StatusStrip<Trailing: View>: View {
    let text: String
    var symbol: String? = nil
    var color: Color = .accentColor
    var busy = false
    @ViewBuilder var trailing: () -> Trailing
    var body: some View {
        HStack(spacing: 8) {
            if busy { ProgressView().controlSize(.small) } else if let symbol { Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true) }
            Text(text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .glassCard(radius: GlassStyle.control, tint: busy ? nil : color.opacity(0.25))
    }
}
extension StatusStrip where Trailing == EmptyView {
    init(_ text: String, symbol: String? = nil, color: Color = .accentColor, busy: Bool = false) {
        self.init(text: text, symbol: symbol, color: color, busy: busy) { EmptyView() }
    }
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
