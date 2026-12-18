// Builds the app iconset from App/Resources/AppIcon-source.png (the artwork on a black square).
// Cuts the rounded tile out of the artwork, gives it transparent corners, and places it on Apple's icon grid
// (an 824 px tile on a 1024 px canvas) with the usual soft shadow.
// usage: swift make-icon.swift out.iconset [source.png]
import AppKit

let dir = URL(fileURLWithPath: CommandLine.arguments[1])
let srcPath = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "App/Resources/AppIcon-source.png"
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
guard let source = NSImage(contentsOfFile: srcPath), let cg = source.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    FileHandle.standardError.write("Cannot read \(srcPath)\n".data(using: .utf8)!); exit(1)
}
// Find the tile: the first and last rows/columns through the middle that are not pure black.
let rep = NSBitmapImageRep(cgImage: cg)
func lit(_ x: Int, _ y: Int) -> Bool { let c = rep.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!; return c.redComponent + c.greenComponent + c.blueComponent > 0.012 }
let w = rep.pixelsWide, h = rep.pixelsHigh
let left = (0..<w).first { lit($0, h / 2) } ?? 0, right = (0..<w).last { lit($0, h / 2) } ?? w - 1
let top = (0..<h).first { lit(w / 2, $0) } ?? 0, bottom = (0..<h).last { lit(w / 2, $0) } ?? h - 1
let inset = 3 // stay off the antialiased edge so no black fringe remains
// The tile is square: take the wider extent and centre it on both axes.
let side = max(right - left, bottom - top) - 2 * inset
let tile = CGRect(x: (left + right) / 2 - side / 2, y: (top + bottom) / 2 - side / 2, width: side, height: side)
guard let cropped = cg.cropping(to: tile) else { exit(1) }

for base in [16, 32, 128, 256, 512] { for scale in [1, 2] {
    let px = base * scale, s = CGFloat(px)
    let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.interpolationQuality = .high
    let body = CGRect(x: s * 100 / 1024, y: s * 100 / 1024, width: s * 824 / 1024, height: s * 824 / 1024)
    let shape = CGPath(roundedRect: body, cornerWidth: body.width * 0.2237, cornerHeight: body.width * 0.2237, transform: nil)
    if px >= 64 {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.028, color: NSColor.black.withAlphaComponent(0.4).cgColor)
        ctx.addPath(shape); ctx.setFillColor(NSColor.black.cgColor); ctx.fillPath()
        ctx.restoreGState()
    }
    ctx.saveGState(); ctx.addPath(shape); ctx.clip()
    ctx.draw(cropped, in: body)
    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    try out.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent("icon_\(base)x\(base)\(scale == 2 ? "@2x" : "").png"))
} }
print("tile \(Int(tile.width))×\(Int(tile.height)) at \(Int(tile.minX)),\(Int(tile.minY))")
