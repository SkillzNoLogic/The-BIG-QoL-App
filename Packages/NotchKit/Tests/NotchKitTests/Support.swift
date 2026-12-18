import XCTest
import SwiftUI
import QoLCore
@testable import NotchKit

@MainActor enum Fake {
    /// 14" MacBook Pro
    static let notched = ScreenInfo(id: 1, name: "Built-in", frame: CGRect(x: 0, y: 0, width: 1512, height: 982), notch: CGSize(width: 185, height: 32), menuBarHeight: 33)
    static let external = ScreenInfo(id: 2, name: "External", frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), menuBarHeight: 30)
    static let second = ScreenInfo(id: 3, name: "Second", frame: CGRect(x: 1920, y: -360, width: 2560, height: 1440), menuBarHeight: 0)
    static func clear() { LiveActivities.shared.all.map(\.id).forEach(LiveActivities.shared.end) }
}

/// Renders off screen. Only when NOTCH_RENDER names a folder.
@MainActor enum Render {
    static var folder: String? { ProcessInfo.processInfo.environment["NOTCH_RENDER"] }
    static func png<V: View>(_ v: V, _ size: CGSize, _ name: String, dark: Bool = true, settle: Double = 0.6) throws {
        guard let folder else { throw XCTSkip("set NOTCH_RENDER") }
        _ = NSApplication.shared
        LiquidGlass.snapshotSafe = true
        let h = NSHostingView(rootView: v)
        h.frame = CGRect(origin: .zero, size: size)
        let w = NSWindow(contentRect: h.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.contentView = h
        h.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(settle))
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size
        h.cacheDisplay(in: h.bounds, to: rep)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: folder + "/\(name).png"))
        w.contentView = nil
    }
}

/// A piece of desktop with a menu bar, so the notch is judged in context.
struct Desktop<V: View>: View {
    let screen: ScreenInfo; let height: CGFloat; @ViewBuilder let notch: V
    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(colors: [Color(red: 0.35, green: 0.5, blue: 0.75), Color(red: 0.85, green: 0.62, blue: 0.55)], startPoint: .topLeading, endPoint: .bottomTrailing)
            if screen.menuBarHeight > 0 {
                HStack { Text("").bold(); Text("Finder").bold(); Text("File"); Text("Edit"); Text("View"); Spacer(); Image(systemName: "wifi"); Image(systemName: "battery.75percent"); Text("Thu 17 Dec 21:56") }
                    .font(.system(size: 13)).foregroundStyle(.white).padding(.horizontal, 16).frame(height: screen.menuBarHeight).background(.white.opacity(0.12))
            }
            notch
            if let n = screen.notch { UnevenRoundedRectangle(bottomLeadingRadius: 9, bottomTrailingRadius: 9).fill(.black).frame(width: n.width, height: n.height) }
        }.frame(height: height)
    }
}
