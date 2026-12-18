import AppKit
import SwiftUI

/// Everything the notch needs to know about a display. Plain data so tests can invent displays.
struct ScreenInfo: Equatable, Identifiable {
    var id: UInt32
    /// Survives reconnecting; used as the settings key.
    var uuid: String
    /// Set only when macOS gave a real display UUID. Orders per display use it; without it the global order applies.
    var stableID: String?
    var name: String
    /// Cocoa coordinates (bottom-left origin, may be negative).
    var frame: CGRect
    /// Size of the camera housing, nil when the display has none.
    var notch: CGSize?
    /// Horizontal centre of the housing (or of the display).
    var centerX: CGFloat
    /// 0 when this display shows no menu bar.
    var menuBarHeight: CGFloat

    init(id: UInt32, uuid: String? = nil, name: String, frame: CGRect, notch: CGSize? = nil, centerX: CGFloat? = nil, menuBarHeight: CGFloat = 24) {
        self.id = id; self.uuid = uuid ?? "display-\(id)"; self.stableID = uuid; self.name = name; self.frame = frame
        self.notch = notch; self.centerX = centerX ?? frame.midX; self.menuBarHeight = menuBarHeight
    }

    @MainActor init(_ s: NSScreen) {
        var notch: CGSize?, centre = s.frame.midX
        if s.safeAreaInsets.top > 0, let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea, r.minX > l.maxX {
            notch = CGSize(width: r.minX - l.maxX, height: s.safeAreaInsets.top)
            centre = (l.maxX + r.minX) / 2
        }
        let id = s.displayID
        let uuid = CGDisplayCreateUUIDFromDisplayID(id).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String }
        self.init(id: id, uuid: uuid, name: s.localizedName, frame: s.frame, notch: notch, centerX: centre,
                  menuBarHeight: max(0, s.frame.maxY - s.visibleFrame.maxY))
    }

    @MainActor static func current() -> [ScreenInfo] { NSScreen.screens.map(ScreenInfo.init) }
}

enum NotchStyle: String, Codable, CaseIterable, Identifiable {
    case notch, island, bar
    var id: String { rawValue }
    var title: String { switch self { case .notch: "Notch"; case .island: "Floating pill"; case .bar: "Bar" } }
}

/// What the shape is filled with.
enum NotchBackground: String, Codable, CaseIterable, Identifiable {
    case solid, glass, tinted
    var id: String { rawValue }
    var title: String { switch self { case .solid: "Black"; case .glass: "Frosted glass"; case .tinted: "Tinted" } }
    /// Closed over a camera housing the shape has to stay black, or it would not blend in with the housing.
    func resolved(phase: NotchPhase, hardwareNotch: Bool) -> NotchBackground { phase == .closed && hardwareNotch ? .solid : self }
}

enum IdleLook: String, Codable, CaseIterable, Identifiable {
    case automatic, full, slim, hidden
    var id: String { rawValue }
    var title: String {
        switch self { case .automatic: "Automatic"; case .full: "Full height"; case .slim: "Thin line"; case .hidden: "Hidden" }
    }
}

enum NotchSize: String, Codable, CaseIterable, Identifiable {
    case compact, regular, wide
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var columns: Int { switch self { case .compact: 3; case .regular: 4; case .wide: 5 } }
}

/// Sizes of the visible shape for one display. Pure maths.
struct NotchLayout: Equatable {
    var screen: ScreenInfo
    var style: NotchStyle = .notch
    var idle: IdleLook = .automatic
    var size: NotchSize = .regular
    var cornerRadius: CGFloat = 24

    static let cell = CGSize(width: 150, height: 120)
    static let gap: CGFloat = 10
    static let padding: CGFloat = 16
    static let pageHeight: CGFloat = 232
    /// Room around the shape for the shadow, glow and spring overshoot.
    static let margin: CGFloat = 60

    var hasHardwareNotch: Bool { screen.notch != nil }
    /// A display with a housing always uses the notch shape: anything else would leave the housing sticking out.
    var resolvedStyle: NotchStyle { hasHardwareNotch && style == .island ? .notch : style }
    var isFloating: Bool { resolvedStyle == .island }
    /// Distance from the top edge of the display.
    var topInset: CGFloat { isFloating ? 5 : 0 }

    var resolvedIdle: IdleLook {
        if hasHardwareNotch || resolvedStyle == .bar { return .full }
        guard idle == .automatic else { return idle }
        // Without a menu bar there is app content up there: stay out of its way.
        return screen.menuBarHeight >= 20 ? .full : .slim
    }

    /// Height of the strip that lines up with the housing or the menu bar.
    var stripHeight: CGFloat {
        if let n = screen.notch { return n.height }
        let h = screen.menuBarHeight >= 20 ? min(screen.menuBarHeight, 34) : 28
        return isFloating ? max(22, h - 6) : h
    }
    /// Width that must stay empty in the strip because the camera is there.
    var housingWidth: CGFloat { screen.notch?.width ?? 0 }

    func idleSize() -> CGSize {
        if let n = screen.notch { return resolvedStyle == .bar ? CGSize(width: n.width + 300, height: n.height) : n }
        if resolvedStyle == .bar { return CGSize(width: 440, height: stripHeight) }
        switch resolvedIdle {
        case .slim: return CGSize(width: 132, height: 5)
        case .hidden: return CGSize(width: 132, height: 0)
        default: return CGSize(width: isFloating ? 120 : 168, height: stripHeight)
        }
    }

    /// Closed with an activity: wings on both sides of the housing, equally wide so the shape stays centred.
    func activitySize(leading: CGFloat, trailing: CGFloat, detail: CGSize?) -> CGSize {
        var s: CGSize
        if hasHardwareNotch {
            s = CGSize(width: housingWidth + 2 * (max(leading, trailing) + 18), height: stripHeight)
        } else {
            s = CGSize(width: max(isFloating ? 120 : 168, leading + trailing + 52), height: stripHeight)
        }
        if resolvedStyle == .bar { s.width = max(s.width, idleSize().width) }
        if let detail { s.width = max(s.width, detail.width + 32); s.height += detail.height }
        return clamp(s)
    }

    func peekSize(closed: CGSize) -> CGSize {
        clamp(CGSize(width: max(closed.width + 28, 300), height: max(closed.height, stripHeight) + 42))
    }

    func homeWidth(units: Int) -> CGFloat {
        let c = CGFloat(min(size.columns, max(3, units)))
        return c * Self.cell.width + (c - 1) * Self.gap + 2 * Self.padding
    }
    var pageWidth: CGFloat { max(homeWidth(units: size.columns), 4 * Self.cell.width + 3 * Self.gap + 2 * Self.padding) }
    var headerHeight: CGFloat { max(stripHeight, 30) + 6 }

    func expandedSize(contentHeight: CGFloat, width: CGFloat) -> CGSize {
        clamp(CGSize(width: width, height: headerHeight + contentHeight + Self.padding))
    }
    private func clamp(_ s: CGSize) -> CGSize {
        CGSize(width: min(s.width, screen.frame.width - 24), height: min(s.height, screen.frame.height * 0.8))
    }

    /// The fixed transparent canvas. Never resized while animating, so nothing can jump.
    var canvasSize: CGSize {
        CGSize(width: min(screen.frame.width, max(pageWidth, 5 * Self.cell.width) + 2 * Self.margin),
               height: min(screen.frame.height, headerHeight + 2 * Self.cell.height + Self.gap + 150 + Self.margin))
    }
    var canvasFrame: CGRect {
        let c = canvasSize
        var x = (screen.centerX - c.width / 2).rounded()
        x = min(max(x, screen.frame.minX), screen.frame.maxX - c.width)
        return CGRect(x: x, y: screen.frame.maxY - c.height, width: c.width, height: c.height)
    }
    /// Screen rectangle of a shape of `size`, hanging from the top centre.
    func frame(of size: CGSize) -> CGRect {
        CGRect(x: screen.centerX - size.width / 2, y: screen.frame.maxY - topInset - size.height, width: size.width, height: size.height)
    }
    /// Where the pointer wakes a closed notch. Always reaches the top edge and is never too thin to hit.
    func sensorFrame(for size: CGSize) -> CGRect {
        let h = max(size.height + topInset, 6)
        return CGRect(x: screen.centerX - size.width / 2, y: screen.frame.maxY - h, width: size.width, height: h)
    }
    /// Includes the top edge itself: a pointer pushed against the top reports y == maxY.
    func contains(_ p: CGPoint, size: CGSize, slack: CGFloat = 0) -> Bool {
        let f = sensorFrame(for: size)
        return p.x >= f.minX - slack && p.x <= f.maxX + slack && p.y >= f.minY - slack && p.y <= screen.frame.maxY + 1
    }
}

/// Black shape hanging from the top edge: flared shoulders on top, continuous corners below.
/// Drawn in a rect that is `2 * shoulder` wider than the body.
struct NotchShape: Shape {
    var shoulder: CGFloat
    var radius: CGFloat
    /// Floating pills have no shoulders; all four corners are rounded.
    var floating = false

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(shoulder, radius) }
        set { shoulder = newValue.first; radius = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        if floating {
            return RoundedRectangle(cornerRadius: min(radius, rect.height / 2), style: .continuous).path(in: rect)
        }
        let s = max(0, min(shoulder, rect.width / 4, rect.height / 2))
        let l = rect.minX + s, r = rect.maxX - s, t = rect.minY, b = rect.maxY
        // A circular arc starts at r; continuous corners start earlier and have softer handles.
        let reach = max(0, min(radius * 1.28, (r - l) / 2, rect.height - s))
        let h = reach * 0.33
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: t))
        p.addCurve(to: CGPoint(x: l, y: t + s), control1: CGPoint(x: rect.minX + s * 0.6, y: t), control2: CGPoint(x: l, y: t + s * 0.4))
        p.addLine(to: CGPoint(x: l, y: b - reach))
        p.addCurve(to: CGPoint(x: l + reach, y: b), control1: CGPoint(x: l, y: b - h), control2: CGPoint(x: l + h, y: b))
        p.addLine(to: CGPoint(x: r - reach, y: b))
        p.addCurve(to: CGPoint(x: r, y: b - reach), control1: CGPoint(x: r - h, y: b), control2: CGPoint(x: r, y: b - h))
        p.addLine(to: CGPoint(x: r, y: t + s))
        p.addCurve(to: CGPoint(x: rect.maxX, y: t), control1: CGPoint(x: r, y: t + s * 0.4), control2: CGPoint(x: rect.maxX - s * 0.6, y: t))
        p.closeSubpath()
        return p
    }
}

/// True when some app fills the whole display. `windows` are top-left-origin bounds of normal windows.
func isFullScreen(windows: [CGRect], display: CGRect) -> Bool {
    windows.contains { abs($0.minX - display.minX) < 1 && abs($0.minY - display.minY) < 1 && abs($0.width - display.width) < 1 && abs($0.height - display.height) < 1 }
}
