import AppKit
import PDFKit

/// Width of a page on screen with the window at its widest (760 less 32 points each side). Typed blocks are laid
/// out at this width, so the export puts them where they sit beside the handwriting.
private let screenPageWidth = 696.0

func rotatedPageImage(_ image: NSImage, degrees: Int) -> NSImage {
    let turn = ((degrees % 360) + 360) % 360
    guard turn != 0 else { return image }
    let size = image.size
    let output = NSImage(size: turn % 180 == 0 ? size : NSSize(width: size.height, height: size.width), flipped: false) { _ in
        guard let context = NSGraphicsContext.current?.cgContext else { return false }
        context.saveGState()
        switch turn {
        case 90: context.translateBy(x: 0, y: size.width); context.rotate(by: -.pi / 2)
        case 180: context.translateBy(x: size.width, y: size.height); context.rotate(by: .pi)
        default: context.translateBy(x: size.height, y: 0); context.rotate(by: .pi / 2)
        }
        image.draw(in: NSRect(origin: .zero, size: size))
        context.restoreGState()
        return true
    }
    return output
}

/// One page of a note as it is now (deleted blocks, text and strokes left out), ready to draw.
struct ExportPage {
    /// The PDF page or picture under the page.
    var pdfPage: PDFPage? = nil
    var picture: CGImage? = nil
    var blocks: [Block]
    var ink: InkDocument? = nil
}

/// Writes the pages as one PDF, a PDF page per note page: what is under each page (a PDF stays vector), its typed
/// blocks, then its handwriting on top. `title(of:)` names the notes that page blocks open.
func writeNotePDF(_ pages: [ExportPage], to url: URL, title: (Int64) -> String?) throws {
    guard let context = CGContext(url as CFURL, mediaBox: nil, nil) else { throw coreError("The PDF could not be created") }
    for page in pages { drawPage(page, in: context, title: title) }
    context.closePDF()
}

private func drawPage(_ page: ExportPage, in context: CGContext, title: (Int64) -> String?) {
    let width = page.ink?.width ?? screenPageWidth
    // Page units per point on screen: blocks are measured on screen, handwriting in page units.
    let scale = width / screenPageWidth
    var underHeight = 0.0
    if let pdf = page.pdfPage {
        let bounds = pdf.bounds(for: .mediaBox)
        underHeight = width * bounds.height / max(bounds.width, 1)
    } else if let picture = page.picture {
        underHeight = width * Double(picture.height) / max(Double(picture.width), 1)
    }
    let hasUnder = underHeight > 0
    let padding = (hasUnder ? 24 : 48) * scale
    let laidOut = layout(page.blocks, width: width - 2 * padding, scale: scale, title: title)
    let blocksHeight = laidOut.last.map { $0.y + $0.height } ?? 0
    var height = hasUnder ? underHeight + (page.blocks.isEmpty ? 0 : blocksHeight + 2 * padding)
                          : max(page.ink.map { width * $0.height / max($0.width, 1) } ?? width * 1.294, blocksHeight + 2 * padding)
    height = max(height, (page.ink?.strokes.filter { $0.erasedAt == nil }.flatMap(\.points).map(\.y).max() ?? 0) + 16)
    height = max(height, (page.ink?.textEvents.map { $0.y + 24 * Double(max(1, $0.text.split(separator: "\n").count)) }.max() ?? 0) + 16)

    var box = CGRect(x: 0, y: 0, width: width, height: height)
    context.beginPage(mediaBox: &box)
    // Draw from the top-left, as the page is laid out on screen.
    context.translateBy(x: 0, y: height)
    context.scaleBy(x: 1, y: -1)
    context.setFillColor(.white)
    context.fill(box)

    if let pdf = page.pdfPage {
        let bounds = pdf.bounds(for: .mediaBox)
        context.saveGState()
        context.translateBy(x: 0, y: underHeight)
        context.scaleBy(x: width / bounds.width, y: -underHeight / bounds.height)
        context.translateBy(x: -bounds.minX, y: -bounds.minY)
        pdf.draw(with: .mediaBox, to: context)
        context.restoreGState()
    } else if let picture = page.picture {
        context.saveGState()
        context.translateBy(x: 0, y: underHeight) // images draw upright only in unflipped space
        context.scaleBy(x: 1, y: -1)
        context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: underHeight))
        context.restoreGState()
    }

    let top = hasUnder ? underHeight + padding : padding
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
    for item in laidOut {
        let frame = CGRect(x: padding + item.indent, y: top + item.y, width: width - 2 * padding - item.indent, height: item.height)
        if item.divider {
            context.setStrokeColor(NSColor.separatorColor.cgColor)
            context.setLineWidth(scale)
            context.strokeLineSegments(between: [CGPoint(x: frame.minX, y: frame.midY), CGPoint(x: frame.maxX, y: frame.midY)])
        } else {
            item.text.draw(with: frame, options: [.usesLineFragmentOrigin])
        }
    }
    for event in page.ink?.textEvents ?? [] where !event.text.isEmpty {
        NSAttributedString(string: event.text, attributes: [.font: NSFont.systemFont(ofSize: 24), .foregroundColor: NSColor.black])
            .draw(with: CGRect(x: event.x, y: event.y, width: max(1, width - event.x), height: max(1, height - event.y)),
                  options: [.usesLineFragmentOrigin])
    }
    NSGraphicsContext.restoreGraphicsState()

    if let ink = page.ink {
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for stroke in ink.strokes where stroke.erasedAt == nil && !stroke.points.isEmpty {
            let colour = rgb(stroke.color) ?? (red: 0, green: 0, blue: 0)
            let alpha = stroke.style == "highlighter" ? 0.35 : stroke.style == "pencil" ? 0.75 : 1
            context.setStrokeColor(CGColor(red: colour.red, green: colour.green, blue: colour.blue, alpha: alpha))
            context.setLineWidth(stroke.width)
            context.addLines(between: stroke.points.map { CGPoint(x: $0.x, y: $0.y) })
            context.strokePath()
        }
    }
    context.endPage()
}

private struct LaidOutBlock {
    var text: NSAttributedString
    var y: Double
    var height: Double
    var indent: Double
    var divider = false
}

/// Blocks top to bottom, 8 points apart as on screen, with the marks lists and to-dos show.
private func layout(_ blocks: [Block], width: Double, scale: Double, title: (Int64) -> String?) -> [LaidOutBlock] {
    var items: [LaidOutBlock] = []
    var y = 0.0
    var number = 0
    for block in blocks {
        number = block.kind == .numbered ? number + 1 : 0
        var size = 15.0, weight = NSFont.Weight.regular
        var font: NSFont?
        var colour = NSColor.black
        var text = block.text
        switch block.kind {
        case .heading1: size = 26; weight = .bold
        case .heading2: size = 20; weight = .semibold
        case .heading3: size = 17; weight = .semibold
        case .code: font = .monospacedSystemFont(ofSize: 13 * scale, weight: .regular)
        case .quote: text = "│ " + text; colour = .darkGray
        case .bullet: text = "•  " + text
        case .numbered: text = "\(number).  " + text
        case .todo:
            text = (block.checked ? "☑ " : "☐ ") + text
            if block.checked { colour = .gray }
        case .page: text = "↗ " + (block.pageID.flatMap(title) ?? String(localized: "Untitled"))
        case .table: text = block.cells.map { $0.map(\.text).joined(separator: "   |   ") }.joined(separator: "\n")
        default: break
        }
        if block.kind == .divider {
            items.append(LaidOutBlock(text: NSAttributedString(), y: y, height: 17 * scale, indent: 0, divider: true))
            y += 17 * scale + 8 * scale
            continue
        }
        let attributed = NSAttributedString(string: text.isEmpty ? " " : text, attributes: [
            .font: font ?? .systemFont(ofSize: size * scale, weight: weight),
            .foregroundColor: colour,
        ])
        let height = ceil(attributed.boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                                  options: [.usesLineFragmentOrigin]).height)
        let gap = block.kind == .heading1 ? 12 * scale : block.kind == .heading2 || block.kind == .heading3 ? 6 * scale : 0
        items.append(LaidOutBlock(text: attributed, y: y + gap, height: height, indent: 0))
        y += gap + height + 8 * scale
    }
    return items
}
