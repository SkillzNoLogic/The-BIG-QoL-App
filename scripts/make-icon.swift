// Draws the app icon. usage: swift make-icon.swift out.iconset
import AppKit
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] { for scale in [1, 2] {
    let px = base * scale, s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let r = CGRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8)
    let tile = NSBezierPath(roundedRect: r, xRadius: s * 0.18, yRadius: s * 0.18)
    NSGradient(starting: NSColor(red: 0.16, green: 0.72, blue: 0.62, alpha: 1), ending: NSColor(red: 0.05, green: 0.28, blue: 0.42, alpha: 1))!.draw(in: tile, angle: -70)
    tile.addClip()
    // A notch hanging from the top, and a big plus below it.
    NSColor.black.withAlphaComponent(0.9).setFill()
    NSBezierPath(roundedRect: CGRect(x: s * 0.31, y: s * 0.78, width: s * 0.38, height: s * 0.2), xRadius: s * 0.05, yRadius: s * 0.05).fill()
    NSColor.white.setFill()
    let w = s * 0.12, l = s * 0.4, c = CGPoint(x: s * 0.5, y: s * 0.43)
    NSBezierPath(roundedRect: CGRect(x: c.x - w / 2, y: c.y - l / 2, width: w, height: l), xRadius: w / 2, yRadius: w / 2).fill()
    NSBezierPath(roundedRect: CGRect(x: c.x - l / 2, y: c.y - w / 2, width: l, height: w), xRadius: w / 2, yRadius: w / 2).fill()
    NSGraphicsContext.restoreGraphicsState()
    try rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent("icon_\(base)x\(base)\(scale == 2 ? "@2x" : "").png"))
} }
