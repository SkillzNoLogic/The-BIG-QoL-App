import SwiftUI
import AppKit
import QoLCore

/// Everything drawn on one display. Fills the fixed canvas; only the shape is visible.
struct NotchRootView: View {
    @ObservedObject var display: NotchDisplay
    @ObservedObject var feature: NotchFeature
    @ObservedObject private var registry = FeatureRegistry.shared
    @ObservedObject private var live = LiveActivities.shared
    @ObservedObject private var glow = NotchGlow.shared

    var body: some View {
        let size = display.shapeSize, phase = display.phase
        let shape = NotchShape(shoulder: display.shoulder, radius: display.radius, floating: display.layout.isFloating)
        let hidden = size.height < 1
        ZStack(alignment: .top) {
            if let c = glow.color, !hidden {
                shape.stroke(c, lineWidth: 5 * glow.width).blur(radius: 7 * glow.width).opacity(glow.strength * 0.9)
                shape.stroke(c, lineWidth: 2 * min(glow.width, 1.5)).blur(radius: 1.2).opacity(glow.strength)
            }
            let fill = feature.background.resolved(phase: phase, hardwareNotch: display.layout.hasHardwareNotch)
            if fill == .solid {
                shape.fill(.black)
                    .shadow(color: .black.opacity(phase == .closed ? 0 : feature.shadow), radius: phase == .expanded ? 18 : 8, y: phase == .expanded ? 8 : 3)
            } else {
                // The shadow is cut out of the shape so that it does not darken the see-through fill.
                shape.fill(.black)
                    .shadow(color: .black.opacity(phase == .closed ? 0 : feature.shadow), radius: phase == .expanded ? 18 : 8, y: phase == .expanded ? 8 : 3)
                    .mask { Rectangle().padding(-NotchLayout.margin).overlay(shape.blendMode(.destinationOut)).compositingGroup() }
                NotchFill(style: fill, shape: shape, tint: feature.tint.color(Ink.blue), tintStrength: feature.tintStrength, darkness: feature.glassDarkness)
            }
            content.frame(width: size.width, height: size.height, alignment: .top).clipShape(shape.inset(shoulder: display.shoulder))
            // Keeps the edge readable on dark wallpapers and over dark windows.
            if feature.edgeHighlight, phase == .expanded || (!display.layout.hasHardwareNotch && !hidden && size.height > 10) {
                shape.stroke(LinearGradient(colors: [.white.opacity(0), .white.opacity(0.13)], startPoint: .top, endPoint: .bottom), lineWidth: 1)
            }
        }
        .frame(width: size.width + 2 * display.shoulder, height: max(size.height, 0.5))
        .opacity(hidden ? 0 : 1)
        .padding(.top, display.layout.topInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
        // Opening and closing morph with the phase spring (at the user's speed); other size changes, such as a
        // new activity or another tab, with the content spring.
        .animation(display.phaseAnimation ?? Motion.content, value: phase)
        .animation(Motion.content, value: size)
        .environment(\.colorScheme, .dark)
        .foregroundStyle(Ink.primary)
        .tint(Ink.blue)
        .onChange(of: registry.revision) { if display.tab != NotchDisplay.homeTab, display.selectedPage == nil { display.tab = NotchDisplay.homeTab } }
    }

    @ViewBuilder private var content: some View {
        switch display.phase {
        case .closed:
            ClosedContent(display: display).transition(.opacity)
        case .peek:
            PeekContent(display: display).transition(.opacity)
        case .expanded:
            ExpandedContent(display: display, feature: feature)
                .transition(Motion.reduced ? AnyTransition.opacity : .asymmetric(
                    // The shape leads; the content grows out of the camera housing a moment later.
                    insertion: .scale(scale: 0.9, anchor: .top).combined(with: .opacity).combined(with: .offset(y: -6))
                        .animation(Motion.content.delay(0.04)),
                    removal: .scale(scale: 0.96, anchor: .top).combined(with: .opacity).animation(.easeOut(duration: 0.1))))
        }
    }
}

extension NotchShape {
    /// Same outline in the body's own coordinates (without the flared shoulders), for clipping content.
    func inset(shoulder: CGFloat) -> some Shape { UnevenRoundedRectangle(
        topLeadingRadius: floating ? radius : 0, bottomLeadingRadius: radius, bottomTrailingRadius: radius, topTrailingRadius: floating ? radius : 0, style: .continuous) }
}

// MARK: Closed

/// The strip next to the camera housing.
struct ActivityStrip: View {
    let display: NotchDisplay
    let activity: LiveActivity
    var body: some View {
        let l = display.layout
        HStack(spacing: 0) {
            if let i = activity.inline, !l.hasHardwareNotch, display.phase == .closed {
                i.view().frame(maxWidth: .infinity)
            } else {
                activity.leading().frame(width: activity.leadingWidth, alignment: .center).padding(.leading, 10)
                Spacer(minLength: l.housingWidth)
                activity.trailing().frame(width: activity.trailingWidth, alignment: .center).padding(.trailing, 10)
            }
        }
        .font(.system(size: 12, weight: .semibold, design: .rounded))
        .frame(height: l.stripHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([activity.title, activity.subtitle].filter { !$0.isEmpty }.joined(separator: ", "))
    }
}

struct ClosedContent: View {
    let display: NotchDisplay
    var body: some View {
        if let a = display.activity {
            VStack(spacing: 0) {
                ActivityStrip(display: display, activity: a)
                if let s = a.detailSize, let d = a.detail, a.inline == nil || display.layout.hasHardwareNotch {
                    d().frame(width: s.width, height: s.height)
                }
            }.id(a.id).transition(.opacity.combined(with: .scale(scale: 0.96)))
        } else if display.layout.resolvedStyle == .bar {
            HStack {
                Text(.now, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated)).foregroundStyle(Ink.secondary)
                Spacer(minLength: display.layout.housingWidth)
                TimelineView(.everyMinute) { Text(display.feature.clockFormat.time($0.date)).monospacedDigit() }
            }.font(.system(size: 12, weight: .medium)).padding(.horizontal, 16).frame(height: display.layout.stripHeight)
        } else { Color.clear }
    }
}

// MARK: Peek

struct PeekContent: View {
    let display: NotchDisplay
    var body: some View {
        let l = display.layout
        VStack(spacing: 0) {
            if let a = display.activity {
                ActivityStrip(display: display, activity: a)
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(a.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                        if !a.subtitle.isEmpty { Text(a.subtitle).font(.system(size: 11)).foregroundStyle(Ink.secondary).lineLimit(1) }
                    }
                    Spacer(minLength: 4)
                    ForEach(display.activities.dropFirst().prefix(3)) { o in
                        o.leading().font(.system(size: 11, weight: .semibold)).frame(width: 24, height: 24).notchGlass(Circle()).help(o.title)
                    }
                }
                .padding(.leading, 12).padding(.trailing, 5).frame(height: 32)
                .notchCard(12)
                .padding(.horizontal, 6).frame(height: 38)
            } else {
                if l.hasHardwareNotch { Color.clear.frame(height: l.stripHeight) }
                HStack(alignment: .firstTextBaseline) {
                    Text(.now, format: .dateTime.weekday(.wide).day().month(.wide)).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Ink.secondary)
                    Spacer()
                    Text(display.feature.clockFormat.time(.now)).notchNumber(17)
                }.padding(.horizontal, 20).frame(maxHeight: .infinity)
            }
        }
    }
}

// MARK: Expanded

struct ExpandedContent: View {
    @ObservedObject var display: NotchDisplay
    @ObservedObject var feature: NotchFeature
    var body: some View {
        VStack(spacing: 0) {
            NotchHeader(display: display).frame(height: display.layout.headerHeight)
            Group {
                if let p = display.selectedPage {
                    p.view().frame(maxWidth: .infinity, maxHeight: .infinity).id(p.id)
                } else {
                    HomeGrid(display: display, feature: feature).id("home")
                }
            }
            .transition(pageTransition)
            .padding(.horizontal, NotchLayout.padding)
            .padding(.bottom, NotchLayout.padding)
        }
        .overlay(alignment: .bottom) { banner }
    }
    /// Pages cross-fade and drift in from the side of the tab that was picked.
    private var pageTransition: AnyTransition {
        guard !Motion.reduced else { return .opacity }
        let x = 16 * CGFloat(display.tabStep)
        return .asymmetric(insertion: .opacity.combined(with: .offset(x: x)).combined(with: .scale(scale: 0.985)),
                           removal: .opacity.combined(with: .offset(x: -x)).animation(.easeOut(duration: 0.12)))
    }
    /// Messages and levels stay visible while a page is open.
    @ViewBuilder private var banner: some View {
        if let a = display.activity, a.kind == .toast || a.kind == .hud {
            HStack(spacing: 8) {
                if let i = a.inline { i.view() } else if a.kind == .hud { a.leading(); a.trailing() } else { Text(a.title) }
            }
            .font(.system(size: 12, weight: .semibold)).lineLimit(1)
            .padding(.horizontal, 14).frame(height: 32)
            .notchGlass(Capsule())
            .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
            .padding(.bottom, 10).transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

struct NotchHeader: View {
    @ObservedObject var display: NotchDisplay
    @Namespace private var ns
    var body: some View {
        let l = display.layout
        HStack(spacing: 0) {
            ScrollViewReader { proxy in ScrollView(.horizontal) {
                HStack(spacing: 2) {
                    tab(NotchDisplay.homeTab, "Home", "square.grid.2x2.fill")
                    ForEach(display.visiblePages) { p in tab(p.id, p.title, p.icon) }
                }
                .padding(2)
                .notchGlass(Capsule())
                .padding(.vertical, 2).padding(.trailing, 10)
            }
            .onAppear { proxy.scrollTo(display.tab, anchor: .center) }
            .onChange(of: display.tab) { withAnimation(Motion.content) { proxy.scrollTo(display.tab, anchor: .center) } }
            .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .mask(HStack(spacing: 0) { Color.black; LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 10) })
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if l.hasHardwareNotch { Color.clear.frame(width: l.housingWidth + 12) }
            HStack(spacing: 8) {
                if l.hasHardwareNotch { Spacer(minLength: 0) }
                if display.feature.headerClock {
                    TimelineView(.everyMinute) { t in
                        let time = display.feature.clockFormat.time(t.date)
                        Text(time).font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(Ink.secondary).counting(time)
                    }
                }
                if display.selectedPage == nil {
                    GlyphButton(display.editing ? "checkmark" : "slider.horizontal.3", display.editing ? "Done" : "Edit widgets", size: 24,
                                tint: display.editing ? Ink.green : Ink.secondary, filled: display.editing) {
                        withAnimation(Motion.content) { display.editing.toggle() }
                    }
                }
            }
            .frame(maxWidth: l.hasHardwareNotch ? .infinity : nil, alignment: .trailing)
            .padding(.leading, 8)
        }
        .padding(.horizontal, NotchLayout.padding - 2)
    }

    private func tab(_ id: String, _ title: String, _ icon: String) -> some View {
        let on = (display.selectedPage?.id ?? NotchDisplay.homeTab) == id
        return Button {
            withAnimation(Motion.content) { display.tab = id; display.editing = false; display.openFolder = nil }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 12, weight: .semibold)).frame(width: 16)
                if on { Text(title).font(.system(size: 11.5, weight: .semibold)).fixedSize().transition(.opacity.combined(with: .scale(scale: 0.8, anchor: .leading))) }
            }
            .foregroundStyle(on ? Ink.primary : Ink.secondary)
            .padding(.horizontal, on ? 9 : 6).frame(height: 24)
            .background { if on { Capsule().fill(.white.opacity(0.16)).overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.5)).matchedGeometryEffect(id: "tab", in: ns) } }
            .contentShape(.capsule)
        }
        .id(id).buttonStyle(PressStyle()).help(title).accessibilityLabel(title).accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// See-through fills of the shape. Solid black is drawn by the shape itself.
/// Frosted is real Liquid Glass on macOS 26+, a behind-window blur before, and black with Reduce Transparency.
struct NotchFill<S: Shape>: View {
    let style: NotchBackground
    let shape: S
    var tint: Color
    var tintStrength: Double
    var darkness: Double
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var body: some View {
        switch style {
        case .solid: shape.fill(.black)
        case .tinted: ZStack { Color.black; tint.opacity(tintStrength.clamped(0...1)) }.clipShape(shape)
        case .glass:
            if reduceTransparency {
                shape.fill(.black)
            } else if GlassStyle.isLiquid, #available(macOS 26, *) {
                // Darkness tints the glass itself, so the glass keeps its edge highlights.
                Color.clear.glassEffect(.regular.tint(.black.opacity(darkness.clamped(0...1))), in: shape)
            } else {
                ZStack { BlurView(material: .hudWindow); Color.black.opacity(darkness.clamped(0...1)) }.clipShape(shape)
            }
        }
    }
}

/// Blurs what is behind the window.
struct BlurView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material; v.blendingMode = .behindWindow; v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) { v.material = material }
}
