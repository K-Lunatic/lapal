// Draws the Lapal app icon (a black suit: satin lapels, a white shirt and slim tie) and writes AppIcon.icns next
// to it. Run: swift macos/icon/make-icon.swift
import AppKit

func render(_ size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let cg = NSGraphicsContext.current!.cgContext
    let s = size / 1024
    func poly(_ points: [(CGFloat, CGFloat)]) -> NSBezierPath {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: points[0].0 * s, y: points[0].1 * s))
        for p in points.dropFirst() { path.line(to: NSPoint(x: p.0 * s, y: p.1 * s)) }
        path.close()
        return path
    }
    func gray(_ v: CGFloat) -> NSColor { NSColor(white: v, alpha: 1) }
    // macOS icon grid: an 824pt rounded square centred in 1024. Matte black cloth.
    let tile = NSBezierPath(roundedRect: NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s), xRadius: 185 * s, yRadius: 185 * s)
    NSGradient(colors: [gray(0.13), gray(0.04)])!.draw(in: tile, angle: -90)
    cg.saveGState()
    tile.addClip()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.6)
    shadow.shadowBlurRadius = 22 * s
    shadow.shadowOffset = NSSize(width: 0, height: -6 * s)
    // The shirt in the V, and a slim black tie.
    let shirt = poly([(392, 940), (632, 940), (512, 360)])
    NSGradient(colors: [gray(0.97), gray(0.84)])!.draw(in: shirt, angle: -90)
    let tie = poly([(500, 818), (524, 818), (536, 700), (512, 470), (488, 700)])
    gray(0.07).setFill(); tie.fill()
    poly([(492, 860), (532, 860), (526, 818), (498, 818)]).fill()
    // Peak lapels in satin: a soft sheen across each, a fine edge where they meet the shirt.
    for side in [-1.0, 1.0] {
        func m(_ x: CGFloat) -> CGFloat { 512 + (x - 512) * CGFloat(side) }
        let lapel = poly([(m(512), 360), (m(392), 940), (m(318), 940), (m(292), 820), (m(196), 760), (m(262), 690), (m(232), 600)])
        cg.saveGState(); shadow.set(); gray(0.16).setFill(); lapel.fill(); cg.restoreGState()
        cg.saveGState(); lapel.addClip()
        NSGradient(colors: [gray(0.30), gray(0.15), gray(0.22)])!.draw(in: lapel, angle: side < 0 ? -55 : -125)
        cg.restoreGState()
        NSColor.white.withAlphaComponent(0.10).setStroke()
        let edge = NSBezierPath(); edge.move(to: NSPoint(x: m(512) * s, y: 360 * s)); edge.line(to: NSPoint(x: m(392) * s, y: 940 * s))
        edge.lineWidth = 3 * s; edge.stroke()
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
