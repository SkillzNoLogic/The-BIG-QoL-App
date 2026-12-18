import AppKit
import SwiftUI
import Combine
import QoLCore

final class NotchPanel: NSPanel {
    var allowsKey = false
    init(level: NSWindow.Level) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.level = level
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false; backgroundColor = .clear; hasShadow = false; hidesOnDeactivate = false
        isReleasedWhenClosed = false; animationBehavior = .none; isMovable = false
        appearance = NSAppearance(named: .darkAqua)
    }
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }
    /// AppKit would push the window below the menu bar.
    override func constrainFrameRect(_ r: NSRect, to screen: NSScreen?) -> NSRect { r }
}

/// Forwards drags to the notch, whichever window is under the pointer. The basket uses it with its own handler.
class NotchDropView: NSView {
    var onDrag: ((NotchMachine.Event) -> Void)?
    /// Takes drops instead of `NotchDrop.accept`, for windows other than the notch.
    var accept: ((NSPasteboard) -> Bool)? { didSet { refreshTypes() } }
    /// Items dragged out of this place must not land on it again; items from the other place move over.
    var place = ShelfPlace.shelf
    private var token: NSObjectProtocol?
    override init(frame: NSRect) {
        super.init(frame: frame)
        refreshTypes()
        token = NotificationCenter.default.addObserver(forName: NotchDrop.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshTypes() }
        }
    }
    required init?(coder: NSCoder) { nil }
    deinit { if let token { NotificationCenter.default.removeObserver(token) } }
    private var handler: ((NSPasteboard) -> Bool)? { accept ?? NotchDrop.accept }
    private func refreshTypes() {
        unregisterDraggedTypes()
        if handler != nil { registerForDraggedTypes(accept != nil ? ShelfStore.types : NotchDrop.types) }
    }
    private func foreign(_ s: NSDraggingInfo) -> Bool { handler != nil && (s.draggingSource as? ShelfDragSource)?.place != place }
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation {
        guard foreign(s) else { return [] }
        onDrag?(.dragIn); return .copy
    }
    /// Repeats "in": when the drag moves from the sensor to the canvas the old window's "out" may arrive last.
    override func draggingUpdated(_ s: NSDraggingInfo) -> NSDragOperation {
        guard foreign(s) else { return [] }
        onDrag?(.dragIn); return .copy
    }
    override func draggingExited(_ s: NSDraggingInfo?) { onDrag?(.dragOut) }
    override func prepareForDragOperation(_ s: NSDraggingInfo) -> Bool { foreign(s) }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        let ok = foreign(s) && handler?(s.draggingPasteboard) == true
        onDrag?(ok ? .dropped : .dragOut)
        return ok
    }
}

/// Hosts the visible notch. Event monitors miss movement over our own windows, so this reports it.
final class NotchCanvasView: NotchDropView {
    var onMove: (() -> Void)?
    /// Only while expanded: a closed notch must not wake up for every pointer movement near it.
    var tracking = false { didSet { if tracking != oldValue { window?.acceptsMouseMovedEvents = tracking; updateTrackingAreas() } } }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        guard tracking else { return }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with e: NSEvent) { onMove?() }
    override func mouseEntered(with e: NSEvent) { onMove?() }
    override func mouseExited(with e: NSEvent) { onMove?() }
}

/// Invisible area exactly as large as the closed or peeking shape. The only thing that takes mouse events then.
final class NotchSensorView: NotchDropView {
    var onEvent: ((NotchMachine.Event) -> Void)?
    private var scrolled: CGFloat = 0
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func draw(_ r: NSRect) { NSColor.black.withAlphaComponent(0.01).setFill(); r.fill() }
    override func mouseEntered(with e: NSEvent) { onEvent?(.hoverIn) }
    override func mouseExited(with e: NSEvent) { onEvent?(.hoverOut) }
    override func mouseDown(with e: NSEvent) { onEvent?(.click) }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func scrollWheel(with e: NSEvent) {
        guard e.momentumPhase == [] else { return }
        if e.phase == .began { scrolled = 0 }
        scrolled += e.fingerDelta.y
        if scrolled > 24 { scrolled = 0; onEvent?(.swipeDown) }
        if e.phase == .ended || e.phase == .cancelled { scrolled = 0 }
    }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { "Notch" }
    override func accessibilityPerformPress() -> Bool { onEvent?(.open); return true }
}

extension NSEvent {
    /// Movement of the fingers (down and right positive) whatever the scroll direction setting.
    var fingerDelta: CGPoint {
        let s: CGFloat = isDirectionInvertedFromDevice ? 1 : -1
        return CGPoint(x: scrollingDeltaX * s, y: scrollingDeltaY * s)
    }
}

/// Windows, timers and monitors for one display.
@MainActor
final class NotchWindowController {
    let display: NotchDisplay
    private unowned let feature: NotchFeature
    private let canvas = NotchPanel(level: NSWindow.Level(NSWindow.Level.mainMenu.rawValue + 3))
    private let sensor = NotchPanel(level: NSWindow.Level(NSWindow.Level.mainMenu.rawValue + 4))
    private let sensorView = NotchSensorView(frame: .zero)
    private var timer: Timer?
    private var monitors: [Any] = []
    private var bag = Set<AnyCancellable>()
    private(set) var isHidden = false
    private var closedAt = Date.distantPast
    private var headerSwipe = CGPoint.zero
    /// Set when whatever opens the notch picked a tab itself; the default tab then does not apply.
    var tabChosen = false

    init(feature: NotchFeature, layout: NotchLayout) {
        self.feature = feature
        display = NotchDisplay(feature: feature, layout: layout)
        let container = NotchCanvasView(frame: CGRect(origin: .zero, size: layout.canvasSize))
        let host = NSHostingView(rootView: NotchRootView(display: display, feature: feature))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = container.bounds; host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        container.onMove = { [weak self] in self?.updateMouse() }
        container.onDrag = { [weak self] in self?.drag($0) }
        canvas.contentView = container
        canvas.ignoresMouseEvents = true
        sensor.contentView = sensorView
        sensor.ignoresMouseEvents = false
        sensorView.onEvent = { [weak self] in self?.sensorEvent($0) }
        sensorView.onDrag = { [weak self] in self?.drag($0) }
        // Activities resize the closed shape; keep the sensor in step.
        LiveActivities.shared.$all.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.placeSensor() }.store(in: &bag)
        display.$tab.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.updateMouse() }.store(in: &bag)
        place()
        show()
    }

    func close() {
        timer?.invalidate(); timer = nil
        removeMonitors(); bag = []
        sensorView.onEvent = nil; sensorView.onDrag = nil
        for p in [canvas, sensor] { p.orderOut(nil); p.contentView = nil; p.close() }
    }

    func apply(_ l: NotchLayout) {
        if display.layout != l { display.layout = l }
        place()
    }
    private func place() {
        canvas.setFrame(display.layout.canvasFrame, display: true)
        let sharing: NSWindow.SharingType = feature.hideFromCapture ? .none : .readOnly
        if canvas.sharingType != sharing { canvas.sharingType = sharing }
        placeSensor()
    }
    private func placeSensor() {
        let f = display.layout.sensorFrame(for: display.phase == .expanded ? display.closedSize() : display.shapeSize)
        if sensor.frame != f { sensor.setFrame(f, display: true) }
    }
    private func show() {
        guard !Settings.isTesting, !isHidden else { return }
        canvas.orderFrontRegardless(); sensor.orderFrontRegardless()
    }
    func setHidden(_ h: Bool) {
        guard h != isHidden else { return }
        isHidden = h
        if h { send(.close); canvas.orderOut(nil); sensor.orderOut(nil) } else { show() }
    }

    // MARK: Events

    private func sensorEvent(_ e: NotchMachine.Event) {
        // While expanded the monitors know better where the pointer is.
        guard display.phase != .expanded else { return }
        // Closing under the pointer makes AppKit report a fresh "entered"; that must not reopen it.
        if e == .hoverIn, Date().timeIntervalSince(closedAt) < 0.5 { return }
        if e == .click || e == .swipeDown, let t = display.activity?.tab { display.tab = t; tabChosen = true }
        send(e)
    }
    private func drag(_ e: NotchMachine.Event) {
        let into = e == .dragIn
        if into, display.machine.dragging { return }
        if display.dropTargeted != into { display.dropTargeted = into }
        if into { display.tab = NotchDrop.tab }
        send(e)
    }

    func send(_ e: NotchMachine.Event) {
        let before = display.phase
        let fx = display.handle(e)
        for f in fx { run(f) }
        guard before != display.phase else { return }
        if display.phase == .expanded { didExpand(e) } else if before == .expanded { didCollapse() }
        placeSensor()
    }

    private func run(_ f: NotchMachine.Effect) {
        switch f {
        case .cancelTimers: timer?.invalidate(); timer = nil
        case .startDwell(let s): schedule(s) { $0.send(.dwell) }
        case .startGrace(let s): schedule(s) { $0.graceElapsed() }
        case .haptic:
            if feature.haptics { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
        }
    }
    /// Default run loop mode on purpose: an open menu or a drag postpones closing.
    private func schedule(_ s: Double, _ f: @escaping @MainActor (NotchWindowController) -> Void) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: s, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { if let self { f(self) } }
        }
    }
    private func graceElapsed() {
        let typing = canvas.isKeyWindow && canvas.firstResponder is NSText
        let busy = typing || NSEvent.pressedMouseButtons != 0 || !(canvas.childWindows ?? []).isEmpty || display.editing
        if busy, display.phase == .expanded { schedule(0.5) { $0.graceElapsed() } } else { send(.grace) }
    }

    private func didExpand(_ e: NotchMachine.Event) {
        if !tabChosen, e != .dragIn, let t = display.openingTab, t != display.tab { display.tab = t; display.openFolder = nil }
        tabChosen = false
        sensor.ignoresMouseEvents = true
        canvas.allowsKey = true
        canvas.ignoresMouseEvents = false
        guard !Settings.isTesting else { return }
        (canvas.contentView as? NotchCanvasView)?.tracking = true
        // Asked for explicitly above a full-screen app: show it just for now.
        if isHidden { canvas.orderFrontRegardless() }
        addMonitors()
        if e == .open || e == .toggle || e == .click { canvas.makeKey() }
        if e != .dragIn { updateMouse() }
    }
    private func didCollapse() {
        closedAt = Date()
        removeMonitors()
        (canvas.contentView as? NotchCanvasView)?.tracking = false
        canvas.ignoresMouseEvents = true
        sensor.ignoresMouseEvents = false
        canvas.allowsKey = false
        canvas.makeFirstResponder(nil)
        if canvas.isKeyWindow {
            // The only way to hand the keyboard back to the app in front without activating anything.
            canvas.orderOut(nil); show()
        }
        if isHidden { canvas.orderOut(nil) }
    }

    // MARK: Pointer tracking, only while expanded

    private func addMonitors() {
        guard monitors.isEmpty else { return }
        let move: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseUp], down: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: move.union(down), handler: { [weak self] e in
            MainActor.assumeIsolated {
                guard let self else { return }
                if down.contains(NSEvent.EventTypeMask(rawValue: 1 << e.type.rawValue)) {
                    if !self.pointerInside { self.send(.clickOutside) }
                } else { self.updateMouse() }
            }
        }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: move.union(down).union([.keyDown, .scrollWheel]), handler: { [weak self] e in
            MainActor.assumeIsolated { self?.local(e) ?? false } ? nil : e
        }) { monitors.append(m) }
    }
    private func removeMonitors() { monitors.forEach(NSEvent.removeMonitor); monitors = [] }

    private var pointerInside: Bool { display.layout.contains(NSEvent.mouseLocation, size: display.shapeSize, slack: 4) }
    private func updateMouse() {
        guard display.phase == .expanded, !Settings.isTesting else { return }
        let inside = pointerInside
        if !display.machine.dragging, canvas.ignoresMouseEvents == inside { canvas.ignoresMouseEvents = !inside }
        if inside != display.machine.hovering { send(inside ? .hoverIn : .hoverOut) }
    }

    /// Returns true when the event was used up.
    private func local(_ e: NSEvent) -> Bool {
        switch e.type {
        case .keyDown:
            guard e.window === canvas else { return false }
            if e.keyCode == 53 { display.editing ? (display.editing = false) : send(.close); return true }
            return false
        case .scrollWheel:
            guard e.window === canvas, e.momentumPhase == [] else { return false }
            let top = display.layout.screen.frame.maxY - NSEvent.mouseLocation.y
            guard top <= display.layout.headerHeight + display.layout.topInset else { return false }
            if e.phase == .began { headerSwipe = .zero }
            headerSwipe.x += e.fingerDelta.x; headerSwipe.y += e.fingerDelta.y
            if headerSwipe.y < -30 { headerSwipe = .zero; send(.swipeUp) }
            return false
        case .leftMouseDown, .rightMouseDown:
            if e.window === canvas { canvas.makeKey() }
            else if let w = e.window, w.styleMask.contains(.titled), w.level == .normal { send(.clickOutside) }
            return false
        default: updateMouse(); return false
        }
    }
}
