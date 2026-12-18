import SwiftUI
import QoLCore

@MainActor final class ShotItem: ObservableObject {
    let shot: Shot
    /// Where auto-save put it; dragging uses this file, or a temporary one.
    @Published var saved: URL?
    private var temp: URL?
    init(_ s: Shot) { shot = s }
    func file() -> URL? {
        if let s = saved, FileManager.default.fileExists(atPath: s.path) { return s }
        if temp == nil { temp = try? ImageFile.write(shot, .png, to: ImageFile.tempFolder()) }
        return temp
    }
}

/// Small floating card in the corner after a capture.
@MainActor final class ShotPreview {
    struct Actions { var copy: () -> Void, save: () -> Void, annotate: () -> Void, pin: () -> Void }
    private let panel: FloatingPanel
    let size: CGSize
    var onClose: (() -> Void)?
    private var work: DispatchWorkItem?
    private let seconds: Double
    init(_ i: ShotItem, seconds: Double, actions a: Actions) {
        self.seconds = seconds
        size = CGSize(width: 250, height: 196)
        var leave: () -> Void = {}, hover: (Bool) -> Void = { _ in }
        panel = FloatingPanel(size: size, level: .statusBar) {
            PreviewCard(item: i, copy: { a.copy(); leave() }, save: { a.save(); leave() }, annotate: { a.annotate(); leave() }, pin: { a.pin(); leave() }, close: { leave() }, hover: { hover($0) })
        }
        panel.hasShadow = true
        leave = { [weak self] in self?.close() }
        hover = { [weak self] inside in inside ? self?.work?.cancel() : self?.schedule() }
        schedule()
    }
    private func schedule() {
        work?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.close() } }
        work = w; DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }
    func move(to p: CGPoint) { panel.setFrameOrigin(p); panel.orderFrontRegardless() }
    func close() { work?.cancel(); work = nil; panel.orderOut(nil); let c = onClose; onClose = nil; c?() }
}

struct PreviewCard: View {
    @ObservedObject var item: ShotItem
    var copy: () -> Void, save: () -> Void, annotate: () -> Void, pin: () -> Void, close: () -> Void, hover: (Bool) -> Void
    var body: some View {
        VStack(spacing: 8) {
            Image(decorative: item.shot.image, scale: item.shot.scale).resizable().scaledToFit()
                .clipShape(.rect(cornerRadius: GlassStyle.control - 2, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: GlassStyle.control - 2, style: .continuous).strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onDrag { item.file().flatMap { NSItemProvider(contentsOf: $0) } ?? NSItemProvider() }
                .accessibilityLabel("Screenshot. Drag it into an app.")
            HStack(spacing: 6) {
                button("Copy", "doc.on.doc", copy)
                button(item.saved == nil ? "Save" : "Saved", item.saved == nil ? "square.and.arrow.down" : "checkmark", save, bounce: item.saved != nil).disabled(item.saved != nil)
                button("Mark up", "pencil.tip.crop.circle", annotate, prominent: true)
                button("Pin to screen", "pin", pin)
                Spacer(minLength: 0)
                button("Close", "xmark", close)
            }
            .glassGroup(spacing: 6)
            .springAnimation(value: item.saved != nil)
        }
        .padding(10).glassCard(radius: GlassStyle.card)
        .onHover(perform: hover)
    }
    /// `bounce` makes the symbol bounce when it turns true, for a success such as Saved.
    private func button(_ t: String, _ i: String, _ f: @escaping () -> Void, prominent: Bool = false, bounce: Bool = false) -> some View {
        Button(action: f) { Image(systemName: i).font(.system(size: 12, weight: .medium)).frame(width: 16, height: 16).contentTransition(.symbolEffect(.replace)).bounceOn(bounce) }
            .glassButtonStyle(prominent: prominent).buttonBorderShape(.circle).help(t).accessibilityLabel(t)
    }
}

/// A picture that stays above other windows. Drag to move, scroll to resize, double-click to close.
@MainActor final class PinWindow {
    private let panel: FloatingPanel
    var onClose: (() -> Void)?
    init(_ s: Shot) {
        let full = CGSize(width: CGFloat(s.image.width) / s.scale, height: CGFloat(s.image.height) / s.scale)
        let size = Geo.fit(full, in: CGSize(width: 700, height: 600))
        panel = FloatingPanel(size: size, level: .floating, keyable: true) { EmptyView() }
        let v = PinView(frame: CGRect(origin: .zero, size: size)); v.ratio = full.height / max(full.width, 1)
        v.wantsLayer = true; v.layer?.contents = s.image; v.layer?.contentsGravity = .resizeAspect
        // Continuous corners and a hairline rim, like a window; the picture itself is left alone.
        v.layer?.cornerRadius = 10; v.layer?.cornerCurve = .continuous; v.layer?.masksToBounds = true
        v.layer?.borderWidth = 0.5; v.layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        v.setAccessibilityLabel("Pinned screenshot")
        panel.contentView = v; panel.hasShadow = true
        v.close = { [weak self] in self?.close() }; panel.onCancel = { [weak self] in self?.close() }
    }
    func show() { panel.center(on: .underMouse); panel.orderFrontRegardless() }
    func close() { panel.orderOut(nil); let c = onClose; onClose = nil; c?() }
}
private final class PinView: NSView {
    var close: (() -> Void)?, ratio: CGFloat = 1
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func mouseDown(with e: NSEvent) { e.clickCount == 2 ? close?() : window?.performDrag(with: e) }
    override func scrollWheel(with e: NSEvent) {
        guard let w = window, e.scrollingDeltaY != 0 else { return }
        let width = min(max(w.frame.width * (1 + e.scrollingDeltaY * 0.004), 80), 2400), f = w.frame
        w.setFrame(CGRect(x: f.midX - width / 2, y: f.midY - width * ratio / 2, width: width, height: width * ratio), display: true)
    }
    override func menu(for e: NSEvent) -> NSMenu? {
        let m = NSMenu()
        for (t, a) in [("50% Opacity", #selector(half)), ("Full Opacity", #selector(full)), ("Close", #selector(shut))] { m.addItem(withTitle: t, action: a, keyEquivalent: "").target = self }
        return m
    }
    @objc private func half() { window?.alphaValue = 0.5 }
    @objc private func full() { window?.alphaValue = 1 }
    @objc private func shut() { close?() }
}
