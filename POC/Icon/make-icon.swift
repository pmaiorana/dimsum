// Draws the showhidden app icon at every size an .icns needs.
// Usage: swift POC/Icon/make-icon.swift <output.iconset folder>
// Then: iconutil -c icns <folder> -o POC/AppIcon.icns
//
// Design: a Dock shelf with three app tiles, the middle one dimmed, as a hidden app looks with showhidden.
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "AppIcon.iconset")
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
}

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
    let small = px <= 32 // simplify details that turn to mush at tiny sizes

    // Body: Apple's macOS icon grid, 824 pt rounded square on a 1024 canvas.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0x000000, 0.28))
    ctx.addPath(bodyPath)
    ctx.setFillColor(color(0x2B5BE0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    let bg = CGGradient(colorsSpace: nil, colors: [color(0x5AA2FF), color(0x2D5BE3), color(0x1C2F9E)] as CFArray,
                        locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

    // Dock shelf, a little below centre
    let shelf = CGRect(x: 136, y: 292, width: 752, height: 300)
    let shelfPath = CGPath(roundedRect: shelf, cornerWidth: 72, cornerHeight: 72, transform: nil)
    ctx.addPath(shelfPath)
    ctx.setFillColor(color(0xFFFFFF, 0.22))
    ctx.fillPath()
    if !small {
        ctx.addPath(shelfPath)
        ctx.setStrokeColor(color(0xFFFFFF, 0.45))
        ctx.setLineWidth(6)
        ctx.strokePath()
    }

    // Three app tiles; the middle one is hidden, so it's dimmed the way showhidden dims it:
    // tinted toward the Dock's colour.
    let tile: CGFloat = 200, gap: CGFloat = 32
    let startX = 512 - (3 * tile + 2 * gap) / 2
    let tileY: CGFloat = 360
    let tileColors: [(UInt32, UInt32)] = [(0xFFB347, 0xFF6A3D), (0x6EE7A8, 0x1FB86B), (0xC79BFF, 0x8A4DFF)]
    for i in 0..<3 {
        let rect = CGRect(x: startX + CGFloat(i) * (tile + gap), y: tileY, width: tile, height: tile)
        let path = CGPath(roundedRect: rect, cornerWidth: 46, cornerHeight: 46, transform: nil)
        let hidden = i == 1
        ctx.saveGState()
        if !small {
            ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 14, color: color(0x0A1550, hidden ? 0.15 : 0.35))
        }
        ctx.addPath(path)
        ctx.setFillColor(color(tileColors[i].1))
        ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        let g = CGGradient(colorsSpace: nil, colors: [color(tileColors[i].0), color(tileColors[i].1)] as CFArray,
                           locations: [0, 1])!
        ctx.drawLinearGradient(g, start: CGPoint(x: rect.midX, y: rect.maxY), end: CGPoint(x: rect.midX, y: rect.minY), options: [])
        if hidden {
            ctx.setFillColor(color(0x8E9CC8, 0.78))
            ctx.fill(rect)
        }
        ctx.restoreGState()
        // Running-app dot under every tile: hidden apps are still running.
        if !small {
            ctx.setFillColor(color(0xFFFFFF, hidden ? 0.5 : 0.9))
            ctx.fillEllipse(in: CGRect(x: rect.midX - 11, y: 318, width: 22, height: 22))
        }
    }
    ctx.restoreGState()

    NSGraphicsContext.current = nil
    return rep.representation(using: .png, properties: [:])!
}

for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64),
                   ("128x128", 128), ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512),
                   ("512x512", 512), ("512x512@2x", 1024)] {
    try! render(px).write(to: out.appendingPathComponent("icon_\(name).png"))
}
print("Wrote \(out.path)")
