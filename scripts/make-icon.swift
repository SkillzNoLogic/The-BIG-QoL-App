// Draws the app icon in the Liquid Glass style: a deep gradient squircle, a frosted glass pane with a lit edge,
// and a notch with a plus floating on it. usage: swift make-icon.swift out.iconset
import AppKit

let dir = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

func squircle(_ r: CGRect, _ k: CGFloat) -> NSBezierPath { NSBezierPath(roundedRect: r, xRadius: r.width * k, yRadius: r.height * k) }
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }

for base in [16, 32, 128, 256, 512] { for scale in [1, 2] {
    let px = base * scale, s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    // Body: macOS icon grid (824/1024 of the canvas), deep indigo to violet with a teal glow.
    let body = CGRect(x: s * 0.0977, y: s * 0.0977, width: s * 0.8046, height: s * 0.8046)
    let tile = squircle(body, 0.225)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.03, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    color(0.1, 0.1, 0.2).setFill(); tile.fill()
    ctx.restoreGState()
    tile.addClip()
    NSGradient(colors: [color(0.16, 0.20, 0.62), color(0.36, 0.20, 0.72), color(0.62, 0.26, 0.78)])!.draw(in: tile, angle: -60)
    NSGradient(colors: [color(0.25, 0.85, 0.85, 0.75), color(0.25, 0.85, 0.85, 0)])!
        .draw(fromCenter: CGPoint(x: body.minX + body.width * 0.2, y: body.minY + body.height * 0.15), radius: 0,
              toCenter: CGPoint(x: body.minX + body.width * 0.2, y: body.minY + body.height * 0.15), radius: body.width * 0.75, options: [])
    NSGradient(colors: [color(1, 0.55, 0.85, 0.55), color(1, 0.55, 0.85, 0)])!
        .draw(fromCenter: CGPoint(x: body.maxX - body.width * 0.1, y: body.maxY - body.height * 0.05), radius: 0,
              toCenter: CGPoint(x: body.maxX - body.width * 0.1, y: body.maxY - body.height * 0.05), radius: body.width * 0.6, options: [])

    // Glass pane: translucent fill, soft top highlight, bright rim.
    let pane = CGRect(x: body.minX + body.width * 0.14, y: body.minY + body.height * 0.14, width: body.width * 0.72, height: body.height * 0.6)
    let glass = squircle(pane, 0.2)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.01), blur: s * 0.04, color: NSColor.black.withAlphaComponent(0.3).cgColor)
    NSColor.white.withAlphaComponent(0.16).setFill(); glass.fill()
    ctx.restoreGState()
    ctx.saveGState(); glass.addClip()
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.38), NSColor.white.withAlphaComponent(0.02)])!.draw(in: glass, angle: -90)
    ctx.restoreGState()
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.9), NSColor.white.withAlphaComponent(0.15), NSColor.white.withAlphaComponent(0.5)])!
        .draw(in: { let p = squircle(pane.insetBy(dx: s * 0.003, dy: s * 0.003), 0.2); p.lineWidth = max(1, s * 0.006); return NSBezierPath(cgPath: p.cgPath.copy(strokingWithWidth: max(1, s * 0.006), lineCap: .round, lineJoin: .round, miterLimit: 1)) }(), angle: -90)

    // Notch hanging from the pane's top edge.
    let notch = CGRect(x: pane.midX - pane.width * 0.23, y: pane.maxY - pane.height * 0.17, width: pane.width * 0.46, height: pane.height * 0.2)
    color(0.04, 0.04, 0.08).setFill()
    NSBezierPath(roundedRect: notch, xRadius: notch.height * 0.45, yRadius: notch.height * 0.45).fill()

    // Plus, white with a gentle shadow.
    let c = CGPoint(x: pane.midX, y: pane.minY + pane.height * 0.4), w = s * 0.085, l = s * 0.3
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.008), blur: s * 0.02, color: color(0.1, 0.05, 0.3, 0.45).cgColor)
    NSColor.white.setFill()
    NSBezierPath(roundedRect: CGRect(x: c.x - w / 2, y: c.y - l / 2, width: w, height: l), xRadius: w / 2, yRadius: w / 2).fill()
    NSBezierPath(roundedRect: CGRect(x: c.x - l / 2, y: c.y - w / 2, width: l, height: w), xRadius: w / 2, yRadius: w / 2).fill()
    ctx.restoreGState()

    // Specular sweep across the whole icon.
    ctx.saveGState(); tile.addClip()
    let sweep = NSBezierPath(); sweep.move(to: CGPoint(x: body.minX, y: body.maxY)); sweep.line(to: CGPoint(x: body.maxX, y: body.maxY))
    sweep.line(to: CGPoint(x: body.maxX, y: body.maxY - body.height * 0.2)); sweep.line(to: CGPoint(x: body.minX, y: body.maxY - body.height * 0.42)); sweep.close()
    NSColor.white.withAlphaComponent(0.07).setFill(); sweep.fill()
    ctx.restoreGState()
    squircle(body.insetBy(dx: s * 0.002, dy: s * 0.002), 0.225).setClip()
    NSColor.white.withAlphaComponent(0.25).setStroke()
    let rim = squircle(body.insetBy(dx: s * 0.003, dy: s * 0.003), 0.225); rim.lineWidth = max(0.5, s * 0.004); rim.stroke()

    NSGraphicsContext.restoreGraphicsState()
    try rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent("icon_\(base)x\(base)\(scale == 2 ? "@2x" : "").png"))
} }
