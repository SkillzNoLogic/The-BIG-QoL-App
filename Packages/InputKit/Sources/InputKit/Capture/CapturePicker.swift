import SwiftUI
import QoLCore

/// What the capture picker does with the selection.
enum CaptureKind: String, Codable, CaseIterable, Identifiable {
    case area, window, screen, record, text, qr, colour
    var id: String { rawValue }
    var title: String {
        switch self { case .area: "Area"; case .window: "Window"; case .screen: "Screen"; case .record: "Record"; case .text: "Text"; case .qr: "QR Code"; case .colour: "Colour" }
    }
    var icon: String {
        switch self { case .area: "rectangle.dashed"; case .window: "macwindow"; case .screen: "display"; case .record: "record.circle"; case .text: "text.viewfinder"; case .qr: "qrcode.viewfinder"; case .colour: "eyedropper" }
    }
    /// Number key in the picker.
    var key: Character { Character(String((Self.allCases.firstIndex(of: self) ?? 0) + 1)) }
    /// The feature that does the work; the button is off while that feature is.
    var featureID: String {
        switch self { case .area, .window, .screen: "screenshot-tool"; case .record: "screen-recorder"; case .text, .qr: "ocr-grab"; case .colour: "color-picker" }
    }
    func mode(_ target: ScreenRecorder.Target) -> Selector.Mode {
        switch self {
        case .area, .text, .qr: .area
        case .window: .window
        case .screen: .screen
        case .colour: .point
        case .record: target == .area ? .area : target == .window ? .window : .screen
        }
    }
    func hint(_ target: ScreenRecorder.Target) -> String {
        switch self {
        case .area: "Drag to capture an area"
        case .window: "Click a window"
        case .screen: "Click a display to capture it"
        case .text: "Drag over text"
        case .qr: "Drag over a QR code or barcode"
        case .colour: "Click to copy a colour"
        case .record: target == .area ? "Drag to choose what to record" : target == .window ? "Click a window to record" : "Click a display to record"
        }
    }
}

@MainActor final class CapturePickerState: ObservableObject {
    @Published var kind: CaptureKind { didSet { if kind != oldValue { changed?() } } }
    @Published var target: ScreenRecorder.Target { didSet { if target != oldValue { changed?() } } }
    let available: Set<CaptureKind>
    var changed: (() -> Void)?
    init(kind: CaptureKind, target: ScreenRecorder.Target, available: Set<CaptureKind>) {
        self.available = available; self.target = target
        self.kind = available.contains(kind) ? kind : CaptureKind.allCases.first(where: available.contains) ?? .area
    }
    var mode: Selector.Mode { kind.mode(target) }
    var hint: String { kind.hint(target) }
    /// Number keys choose a kind; with Record chosen, A, W and S choose what to record.
    @discardableResult func select(key: Character) -> Bool {
        if let k = CaptureKind.allCases.first(where: { $0.key == key }), available.contains(k) { kind = k; return true }
        if kind == .record, let t = ["a": ScreenRecorder.Target.area, "w": .window, "s": .screen][key] { target = t; return true }
        return false
    }
}

struct CapturePickerBar: View {
    /// The window; the glass bar sits inside it with room for its shadow.
    static let size = CGSize(width: 820, height: 88)
    @ObservedObject var state: CapturePickerState
    let cancel: () -> Void
    @Namespace private var selection
    var body: some View {
        HStack(spacing: 4) {
            ForEach(CaptureKind.allCases) { k in
                if k == .record || k == .text { Capsule().fill(.secondary.opacity(0.3)).frame(width: 1, height: 30).padding(.horizontal, 4) }
                kindButton(k)
            }
            if state.kind == .record {
                GlassTabs(selection: $state.target, items: ScreenRecorder.Target.allCases.map { ($0, $0.title, nil) })
                    .fixedSize().padding(.leading, 6).accessibilityLabel("Record")
                    .transition(.scale(scale: 0.92, anchor: .leading).combined(with: .opacity))
            }
            Spacer(minLength: 0)
            Button(action: cancel) { Image(systemName: "xmark").font(.system(size: 12, weight: .semibold)).frame(width: 18, height: 18) }
                .glassButtonStyle().buttonBorderShape(.circle).help("Cancel (Esc)").accessibilityLabel("Cancel")
        }
        .springAnimation(value: state.kind)
        .padding(.leading, 9).padding(.trailing, 12).frame(height: 64)
        .glassSurface(Capsule())
        .glassGroup()
        .shadow(color: .black.opacity(0.2), radius: 10, y: 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func kindButton(_ k: CaptureKind) -> some View {
        let on = state.available.contains(k), chosen = state.kind == k
        return Button { state.kind = k } label: {
            VStack(spacing: 3) {
                Image(systemName: k.icon).font(.system(size: 16, weight: .medium)).symbolRenderingMode(.hierarchical).frame(height: 19)
                Text(k.title).font(.caption2.weight(chosen ? .semibold : .regular)).lineLimit(1)
            }
            .frame(width: 58, height: 46).contentShape(.rect)
        }
        .buttonStyle(.pressable)
        .foregroundStyle(chosen ? Color.white : on ? Color.primary : Color.secondary.opacity(0.6))
        // The accent highlight slides between the kinds.
        .background {
            if chosen {
                RoundedRectangle(cornerRadius: 23, style: .continuous).fill(Color.accentColor.gradient)
                    .matchedGeometryEffect(id: "kind", in: selection)
                    .shadow(color: Color.accentColor.opacity(0.35), radius: 4, y: 1)
            }
        }
        .hoverLift(1.04)
        .disabled(!on).help(on ? "\(k.title) (\(String(k.key)))" : "Turn on \(k.featureTitle) to use this")
        .accessibilityLabel(k.title).accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

private extension CaptureKind {
    var featureTitle: String {
        switch featureID { case "screen-recorder": "Screen Recorder"; case "ocr-grab": "Grab Text"; case "color-picker": "Colour Picker"; default: "Screenshots" }
    }
}

/// The loupe of the picker: a square of real pixels around the pointer.
enum LoupeMath {
    /// Pixels across the loupe; odd so that the pointer's pixel is in the middle.
    static let count = 13
    /// The pixel under a global Cocoa point, counted from the top left of the display's picture.
    static func pixel(at g: CGPoint, screen f: CGRect, scale: CGFloat) -> (x: Int, y: Int) {
        (Int(((g.x - f.minX) * scale).rounded(.down)), Int(((f.maxY - g.y) * scale).rounded(.down)))
    }
    /// The pixels shown, top-left origin. May reach past the picture's edges.
    static func window(around p: (x: Int, y: Int), count n: Int) -> CGRect {
        CGRect(x: p.x - n / 2, y: p.y - n / 2, width: n, height: n)
    }
    /// Where the visible part of `window` is drawn inside `r` (y up), so that pixels keep their places at the edges.
    static func destination(of inside: CGRect, window w: CGRect, in r: CGRect) -> CGRect {
        let kx = r.width / w.width, ky = r.height / w.height
        return CGRect(x: r.minX + (inside.minX - w.minX) * kx, y: r.maxY - (inside.maxY - w.minY) * ky, width: inside.width * kx, height: inside.height * ky)
    }
    /// The colour of one pixel (top-left origin) in sRGB. nil outside the picture.
    static func color(_ i: CGImage, at p: (x: Int, y: Int)) -> CodableColor? {
        guard p.x >= 0, p.y >= 0, p.x < i.width, p.y < i.height else { return nil }
        var b = [UInt8](repeating: 0, count: 4)
        let ok = b.withUnsafeMutableBytes { raw -> Bool in
            guard let c = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            c.interpolationQuality = .none
            c.draw(i, in: CGRect(x: -p.x, y: -(i.height - 1 - p.y), width: i.width, height: i.height)); return true
        }
        return ok ? CodableColor(r: Double(b[0]) / 255, g: Double(b[1]) / 255, b: Double(b[2]) / 255) : nil
    }
}
