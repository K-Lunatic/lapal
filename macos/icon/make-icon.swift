// Draws the Twill app icon (ribbons woven over and under, like twill cloth: notes, recordings and AI woven together)
// and writes AppIcon.icns next to it. Run: swift macos/icon/make-icon.swift
import AppKit

func render(_ size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let cg = NSGraphicsContext.current!.cgContext
    let s = size / 1024
    // macOS icon grid: an 824pt rounded square centred in 1024.
    let tile = NSBezierPath(roundedRect: NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s), xRadius: 185 * s, yRadius: 185 * s)
    NSGradient(colors: [NSColor(red: 0.27, green: 0.24, blue: 0.62, alpha: 1), NSColor(red: 0.12, green: 0.13, blue: 0.33, alpha: 1)])!
        .draw(in: tile, angle: -60)
    cg.saveGState()
    tile.addClip()
    // A ribbon: a band of width w through (cx, cy) at `angle` degrees, long enough to cross the tile.
    func ribbon(_ cx: CGFloat, _ cy: CGFloat, _ angle: CGFloat) -> NSBezierPath {
        let path = NSBezierPath(roundedRect: NSRect(x: -270 * s, y: -58 * s, width: 540 * s, height: 116 * s), xRadius: 58 * s, yRadius: 58 * s)
        let t = AffineTransform(translationByX: cx * s, byY: cy * s)
        var r = AffineTransform(rotationByDegrees: angle)
        r.append(t)
        path.transform(using: r)
        return path
    }
    let rising = [(-82.0, 0.98, 0.95, 0.90), (82.0, 0.98, 0.95, 0.90)].map { (offset, r, g, b) in
        (ribbon(512 + offset * 1.4142 * 0.7071, 512 - offset * 1.4142 * 0.7071, 45), NSColor(red: r, green: g, blue: b, alpha: 1)) }
    let falling = [(-116.0, 0.99, 0.70, 0.38), (116.0, 0.55, 0.80, 0.98)].map { (offset, r, g, b) in
        (ribbon(512 + offset * 0.7071, 512 + offset * 0.7071, -45), NSColor(red: r, green: g, blue: b, alpha: 1)) }
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.shadowBlurRadius = 22 * s
    shadow.shadowOffset = NSSize(width: 0, height: -8 * s)
    func fill(_ path: NSBezierPath, _ color: NSColor) {
        cg.saveGState(); shadow.set(); color.setFill(); path.fill(); cg.restoreGState()
    }
    for (path, color) in falling { fill(path, color) }
    for (path, color) in rising { fill(path, color) }
    // Over and under: at alternate crossings the falling ribbon comes back on top, which makes it a weave.
    for (i, (down, downColor)) in falling.enumerated() {
        for (j, (up, _)) in rising.enumerated() where (i + j) % 2 == 0 {
            cg.saveGState()
            up.addClip()
            fill(down, downColor)
            cg.restoreGState()
        }
    }
    cg.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let folder = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try render(CGFloat(base * scale)).representation(using: .png, properties: [:])!.write(to: set.appendingPathComponent(name))
    }
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", set.path, "-o", folder.appendingPathComponent("AppIcon.icns").path]
try iconutil.run()
iconutil.waitUntilExit()
try? FileManager.default.removeItem(at: set)
print(iconutil.terminationStatus == 0 ? "wrote AppIcon.icns" : "iconutil failed")
