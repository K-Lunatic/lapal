// Draws the .dmg window background (660×420, plus @2x) and writes dmg-background.tiff next to it.
// Icons sit at (170, 215) and (490, 215) from the top left, 128 pt: package.sh places them there.
// Run: swift macos/icon/make-dmg-background.swift
import AppKit

let width: CGFloat = 660, height: CGFloat = 420
let orange = NSColor(red: 0.93, green: 0.58, blue: 0.27, alpha: 1)
let ink = NSColor(red: 0.16, green: 0.16, blue: 0.36, alpha: 1)

func text(_ string: String, size: CGFloat, weight: NSFont.Weight, color: NSColor, centreX: CGFloat, y: CGFloat, kern: CGFloat = 0) {
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color,
                                                     .paragraphStyle: style, .kern: kern]
    let line = NSAttributedString(string: string, attributes: attributes)
    let box = line.boundingRect(with: NSSize(width: width, height: 200), options: [.usesLineFragmentOrigin])
    line.draw(in: NSRect(x: centreX - width / 2, y: y, width: width, height: box.height))
}

func render(scale: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // Warm paper, a little lighter at the top. Finder writes icon labels in dark text, so the field stays light.
    NSGradient(colors: [NSColor(red: 1.0, green: 0.975, blue: 0.95, alpha: 1), NSColor(red: 0.985, green: 0.94, blue: 0.90, alpha: 1)])!
        .draw(in: NSRect(x: 0, y: 0, width: width, height: height), angle: -90)
    // Faint ruled lines, like the page in the icon.
    NSColor(red: 0.91, green: 0.86, blue: 0.82, alpha: 0.55).setFill()
    var y: CGFloat = 104
    while y < height - 110 {
        NSRect(x: 0, y: y, width: width, height: 1).fill()
        y += 28
    }
    // A soft glow where each icon sits.
    for x in [170.0, 490.0] {
        let glow = NSGradient(colors: [NSColor.white.withAlphaComponent(0.95), NSColor.white.withAlphaComponent(0)])!
        glow.draw(fromCenter: NSPoint(x: x, y: height - 215), radius: 0, toCenter: NSPoint(x: x, y: height - 215), radius: 105, options: [])
    }
    // Title.
    text("Twill", size: 30, weight: .heavy, color: ink, centreX: width / 2, y: height - 72, kern: -0.5)
    text("필기 · 녹음 · AI 학습 노트", size: 13, weight: .medium, color: orange, centreX: width / 2, y: height - 96, kern: 1)
    // The arrow from the app to Applications: one smooth, shallow arc, its head an open chevron turned along the arc's
    // last direction so line and head read as one stroke.
    let from = NSPoint(x: 258, y: height - 212), to = NSPoint(x: 398, y: height - 212)
    let c1 = NSPoint(x: 300, y: height - 184), c2 = NSPoint(x: 356, y: height - 184)
    let arrow = NSBezierPath()
    arrow.move(to: from)
    arrow.curve(to: to, controlPoint1: c1, controlPoint2: c2)
    arrow.lineWidth = 3.5
    arrow.lineCapStyle = .round
    orange.withAlphaComponent(0.9).setStroke()
    arrow.stroke()
    let angle = atan2(to.y - c2.y, to.x - c2.x)
    let head = NSBezierPath()
    for side in [-1.0, 1.0] {
        let wing = angle + .pi - side * 0.5
        head.move(to: to)
        head.line(to: NSPoint(x: to.x + cos(wing) * 15, y: to.y + sin(wing) * 15))
    }
    head.lineWidth = 3.5
    head.lineCapStyle = .round
    head.lineJoinStyle = .round
    head.stroke()
    // What to do, and what to expect on first open (the app is not notarized yet).
    text("Twill을 Applications 폴더로 끌어다 놓으세요", size: 14, weight: .semibold, color: ink, centreX: width / 2, y: 72)
    text("Drag Twill into Applications", size: 11, weight: .regular, color: ink.withAlphaComponent(0.55), centreX: width / 2, y: 54)
    let note = NSRect(x: width / 2 - 200, y: 14, width: 400, height: 26)
    NSColor.white.withAlphaComponent(0.7).setFill()
    NSBezierPath(roundedRect: note, xRadius: 13, yRadius: 13).fill()
    text("처음 열 때 경고가 뜨면  Finder에서 우클릭 → 열기", size: 11, weight: .medium, color: ink.withAlphaComponent(0.7), centreX: width / 2, y: 19)
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let folder = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let image = NSImage(size: NSSize(width: width, height: height))
image.addRepresentation(render(scale: 1))
image.addRepresentation(render(scale: 2))
try image.tiffRepresentation(using: .lzw, factor: 1)!.write(to: folder.appendingPathComponent("dmg-background.tiff"))
print("wrote dmg-background.tiff")
