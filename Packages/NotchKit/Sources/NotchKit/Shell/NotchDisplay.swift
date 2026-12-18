import SwiftUI
import AppKit
import Combine
import QoLCore

/// State of the notch on one display. Views observe this; it never touches windows.
@MainActor
final class NotchDisplay: ObservableObject {
    static let homeTab = "home"
    unowned let feature: NotchFeature
    @Published var layout: NotchLayout
    @Published private(set) var phase = NotchPhase.closed
    @Published var tab = homeTab {
        didSet { if tab != oldValue { tabStep = (tabIDs.firstIndex(of: tab) ?? 0) < (tabIDs.firstIndex(of: oldValue) ?? 0) ? -1 : 1 } }
    }
    /// Which way the last tab change went (-1 to the left, 1 to the right), so pages slide in from that side.
    private(set) var tabStep = 1
    /// The spring of the last open or close, so the shape morphs at the speed the user chose.
    private(set) var phaseAnimation: Animation?
    @Published var editing = false
    @Published var dropTargeted = false
    /// Folder on Home that is open right now.
    @Published var openFolder: String?
    private(set) var machine = NotchMachine()
    /// Injected in tests and previews.
    var widgetSource: @MainActor () -> [NotchWidget] = { FeatureRegistry.shared.notchWidgets }

    init(feature: NotchFeature, layout: NotchLayout) { self.feature = feature; self.layout = layout }

    func handle(_ e: NotchMachine.Event) -> [NotchMachine.Effect] {
        let fx = machine.handle(e, feature.machineConfig)
        if machine.phase != phase {
            phaseAnimation = Motion.phase(opening: machine.phase > phase, speed: feature.speed)
            withAnimation(phaseAnimation) { phase = machine.phase }
            if phase != .expanded, editing { editing = false }
            if phase != .expanded, openFolder != nil { openFolder = nil }
        }
        return fx
    }

    // MARK: Content

    /// Stable id of this display, nil when macOS gave none (then the global order applies).
    var displayKey: String? { layout.screen.stableID }
    /// Order in effect on this display.
    var home: Arrangement { feature.homeSet.resolved(for: displayKey) }
    var tabs: Arrangement { feature.tabsSet.resolved(for: displayKey) }
    func editHome(_ body: (inout Arrangement) -> Void) { feature.homeSet.edit(for: displayKey, body) }

    var tiles: [NotchWidget] { widgetSource().filter { $0.size != .page } }
    var pages: [NotchWidget] { widgetSource().filter { $0.size == .page } }
    /// Home tiles with folders in place of their members.
    var homeEntries: [NotchWidget] {
        feature.homeEntries(tiles) { [weak self] f, members in
            AnyView(FolderTile(title: f.title, icons: members.map(\.icon)) { withAnimation(Motion.content) { self?.openFolder = f.id } })
        }
    }
    /// Members of the open folder, nil when none is open or it no longer holds two available widgets.
    var folderMembers: [NotchWidget]? {
        guard let id = openFolder else { return nil }
        let t = tiles, ids = feature.folders.members(id, available: t.map(\.id))
        return ids.count >= 2 ? pick(t, ids) : nil
    }
    var visibleTiles: [NotchWidget] {
        if let m = folderMembers { return m }
        let e = homeEntries
        return pick(e, home.visible(e.map(\.id)))
    }
    var visiblePages: [NotchWidget] { pick(pages, tabs.visible(pages.map(\.id))) }
    private func pick(_ w: [NotchWidget], _ ids: [String]) -> [NotchWidget] {
        let by = Dictionary(w.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return ids.compactMap { by[$0] }
    }
    /// Falls back to Home when a tab's feature was switched off.
    var selectedPage: NotchWidget? { tab == Self.homeTab ? nil : pages.first { $0.id == tab } }
    var tabIDs: [String] { [Self.homeTab] + visiblePages.map(\.id) }
    func stepTab(_ d: Int) {
        let t = tabIDs, i = t.firstIndex(of: selectedPage?.id ?? Self.homeTab) ?? 0
        let j = min(max(i + d, 0), t.count - 1)
        if j != i { withAnimation(Motion.content) { tab = t[j]; editing = false; openFolder = nil } }
    }

    /// The tab to show when the notch opens by itself, nil to keep the one shown last time.
    var openingTab: String? { Self.openingTab(feature.defaultTab, pages: visiblePages.map(\.id)) }
    static func openingTab(_ setting: String, pages: [String]) -> String? {
        guard !setting.isEmpty else { return nil }
        // A tab whose feature is off or hidden falls back to Home.
        return pages.contains(setting) ? setting : homeTab
    }

    var activities: [LiveActivity] { LiveActivities.shared.ranked(hiding: feature.hiddenActivities) }
    var activity: LiveActivity? { activities.first }

    // MARK: Size of the visible shape

    static func units(_ w: NotchWidget) -> Int { w.size == .medium ? 2 : 1 }
    var homeRows: Int { GridPacker.rows(units: visibleTiles.map(Self.units), columns: layout.size.columns).count }
    var homeContentHeight: CGFloat {
        let rows = CGFloat(min(2, max(1, homeRows)))
        return rows * NotchLayout.cell.height + (rows - 1) * NotchLayout.gap + (editing ? 46 : 0) + (folderMembers != nil ? HomeGrid.folderHeader : 0)
    }
    func closedSize(withDetail: Bool = true) -> CGSize {
        guard let a = activity else { return layout.idleSize() }
        if let i = a.inline, !layout.hasHardwareNotch { return layout.activitySize(leading: i.width - 20, trailing: 0, detail: nil) }
        return layout.activitySize(leading: a.leadingWidth, trailing: a.trailingWidth, detail: withDetail ? a.detailSize : nil)
    }
    var shapeSize: CGSize {
        switch phase {
        case .closed: return closedSize()
        case .peek:
            let s = layout.peekSize(closed: closedSize(withDetail: false))
            // Date and time fit in one row where no camera is in the way.
            return activity == nil && !layout.hasHardwareNotch ? CGSize(width: s.width, height: layout.stripHeight + 16) : s
        case .expanded:
            if selectedPage != nil { return layout.expandedSize(contentHeight: NotchLayout.pageHeight, width: layout.pageWidth) }
            let units = visibleTiles.map(Self.units).reduce(0, +)
            return layout.expandedSize(contentHeight: homeContentHeight, width: layout.homeWidth(units: editing ? layout.size.columns : units))
        }
    }
    var shoulder: CGFloat { layout.isFloating ? 0 : phase == .expanded ? 14 : phase == .peek ? 9 : min(6, shapeSize.height / 2) }
    var radius: CGFloat {
        switch phase {
        case .expanded: return layout.cornerRadius
        case .peek: return min(layout.cornerRadius, 18)
        case .closed:
            let s = shapeSize
            if layout.isFloating { return s.height > layout.stripHeight ? 18 : s.height / 2 }
            return s.height > layout.stripHeight ? 16 : min(10, s.height * 0.6)
        }
    }
}

/// The notch's own timing on top of the app's `Motion`.
extension Motion {
    @MainActor static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// Opening springs a little past the open shape and settles; closing tucks away without overshoot.
    /// Reduce Motion gets a short fade.
    @MainActor static func phase(opening: Bool, speed: Double = 1) -> Animation {
        if reduced { return .easeOut(duration: 0.12) }
        let r = response(opening: opening, speed: speed)
        return opening ? .spring(response: r, dampingFraction: 0.78) : .spring(response: r, dampingFraction: 0.92)
    }
    /// Spring response in seconds; `speed` 2 is twice as fast, 0.5 half as fast.
    static func response(opening: Bool, speed: Double) -> Double {
        (opening ? 0.40 : 0.34) / speed.clamped(0.25...4)
    }
    /// Content inside the notch: tabs, folders, edit mode.
    @MainActor static var content: Animation { reduced ? .easeOut(duration: 0.12) : .spring(response: 0.36, dampingFraction: 0.84) }
    /// Delay before the `index`th tile of a grid appears, capped so big grids still arrive quickly.
    static func stagger(_ index: Int) -> Double { Double(min(index, 8)) * 0.025 }
}

/// Colour around the notch, driven by the Fringe feature.
@MainActor
final class NotchGlow: ObservableObject {
    static let shared = NotchGlow()
    @Published var color: Color?
    /// 0...1
    @Published var strength = 0.0
    /// Thickness, 1 is the original.
    @Published var width = 1.0
}

/// What to do with things dropped on the notch. Set by the file shelf while it runs.
@MainActor
enum NotchDrop {
    static var types: [NSPasteboard.PasteboardType] = []
    static var tab = ""
    static var accept: ((NSPasteboard) -> Bool)? { didSet { NotificationCenter.default.post(name: changed, object: nil) } }
    static let changed = Notification.Name("notch.dropHandlerChanged")
}
