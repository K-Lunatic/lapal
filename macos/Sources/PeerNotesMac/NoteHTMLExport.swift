import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

private struct HTMLRow: Decodable { let kind: String; let content: String }

private func html(_ value: String) -> String {
    value.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&#39;")
}

private func pathSegment(_ value: String) -> String {
    value.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? value
}

@MainActor extension NoteLibrary {
    func exportNoteHTML(_ noteID: Int64) async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(title(of: noteID) ?? untitled).html"
        panel.allowedContentTypes = [.html]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        await exportNoteHTML(noteID, to: url)
    }

    func exportNoteHTML(_ noteID: Int64, to url: URL) async {
        let fileManager = FileManager.default
        let assetName = url.deletingPathExtension().lastPathComponent + ".assets"
        let assetDestination = url.deletingLastPathComponent().appendingPathComponent(assetName, isDirectory: true)
        let stage = url.deletingLastPathComponent().appendingPathComponent(".peer-notes-html-\(UUID().uuidString)", isDirectory: true)
        var copies: [String: URL] = [:]
        defer {
            for copy in copies.values { try? fileManager.removeItem(at: copy) }
            try? fileManager.removeItem(at: stage)
        }
        do {
            guard url.pathExtension.lowercased() == "html", !fileManager.fileExists(atPath: url.path),
                  !fileManager.fileExists(atPath: assetDestination.path) else { throw coreError("Choose a new .html file name") }
            let assets = stage.appendingPathComponent("assets", isDirectory: true)
            try fileManager.createDirectory(at: assets, withIntermediateDirectories: true)
            let active = notes.filter { $0.deleted_at == nil }
            guard active.contains(where: { $0.id == noteID }) else { throw coreError("Note does not exist") }
            var sections = ""
            var visited = Set<Int64>()

            func renderNote(_ id: Int64, depth: Int) async throws {
                guard depth < 32, visited.insert(id).inserted else { throw coreError("Subpage nesting could not be exported") }
                let noteTitle = title(of: id) ?? untitled
                sections += "<section class=note id=\"note-\(id)\"><h\(min(depth + 1, 6))>\(html(noteTitle))</h\(min(depth + 1, 6))>"
                let pageJSON = try await core(["note-pages", "\(id)"])
                let pages = try JSONDecoder().decode([PageInfo].self, from: Data(pageJSON.utf8)).filter { $0.deleted_at == nil }
                for (index, page) in pages.enumerated() {
                    status = "Exporting HTML page \(index + 1) of \(pages.count)…"
                    let blockJSON = try await core(["block-dump", "\(page.id)"])
                    let rows = try JSONDecoder().decode([HTMLRow].self, from: Data(blockJSON.utf8))
                    let inkData: Data? = if page.storage_kind == "external" {
                        rows.first(where: { $0.kind == "ink" }).flatMap { Data(base64Encoded: $0.content) }
                    } else {
                        Data(base64Encoded: try await core(["note-read", "\(id)", "\(page.id)"]))
                    }
                    let ink = inkData.flatMap { try? JSONDecoder().decode(InkDocument.self, from: $0) }
                    let background = try await htmlBackground(page, noteID: id, assets: assets, copies: &copies)
                    let aspect = ink.flatMap { $0.width.isFinite && $0.height.isFinite && $0.width > 0 && $0.height > 0 ? " style=\"aspect-ratio:\($0.width)/\($0.height)\"" : nil }
                        ?? (background == nil ? " style=\"aspect-ratio:1024/1365\"" : "")
                    sections += "<article class=paper id=\"page-\(page.id)\"><div class=page-label>Page \(index + 1)</div><div class=canvas\(aspect)>"
                    if let background { sections += "<img class=background src=\"\(pathSegment(assetName))/\(pathSegment(background))\" alt=\"Page \(index + 1) background\">" }
                    let blocks = rows.compactMap { row -> Block? in
                        guard let data = Data(base64Encoded: row.content), Block.Kind(rawValue: row.kind) != nil else { return nil }
                        return Block.decode(rowID: 0, kind: row.kind, content: data)
                    }.filter { $0.deletedAt == nil }
                    sections += "<div class=blocks>"
                    for block in blocks { sections += try htmlBlock(block, assetName: assetName, assets: assets) }
                    sections += "</div>"
                    if let ink { sections += htmlInk(ink) }
                    sections += "</div></article>"
                }
                for child in active.filter({ $0.parent_id == id }) { try await renderNote(child.id, depth: depth + 1) }
                sections += "</section>"
            }

            try await renderNote(noteID, depth: 0)
            let document = """
            <!doctype html><html lang="ko"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
            <title>\(html(title(of: noteID) ?? untitled))</title>
            <style>
            :root{font:16px -apple-system,BlinkMacSystemFont,sans-serif;color:#17212b;background:#edf1f5}
            body{max-width:1080px;margin:0 auto;padding:24px}.note{margin:0 0 36px}.note>h1,.note>h2,.note>h3{margin:20px 0}
            .paper{position:relative;background:white;border:1px solid #dce2e8;border-radius:16px;padding:24px;margin:16px 0;overflow:hidden;min-height:150px;box-shadow:0 3px 14px #1825350d}
            .page-label{font-size:12px;color:#789;margin-bottom:12px}.canvas{position:relative}.background{display:block;width:100%;height:auto}.blocks{position:relative;padding:18px 12px;z-index:1}
            .blocks>*{margin:8px 0}.blocks pre{white-space:pre-wrap;background:#f4f6f8;padding:12px;border-radius:8px}
            .blocks img,.blocks video{display:block;max-width:100%;max-height:560px;border-radius:12px}.blocks video{width:100%;background:#111}
            .blocks table{border-collapse:collapse}.blocks td{border:1px solid #cbd4dd;padding:7px}.subcard{display:block;padding:16px;border:1px solid #d6e0e8;border-radius:14px;background:#f8fafc;text-decoration:none;color:inherit}
            .ink{position:absolute;left:0;top:0;width:100%;height:auto;pointer-events:none;z-index:2}
            .note .note{margin-left:20px;padding-left:18px;border-left:3px solid #dce5ee}a{color:#1767b6}
            </style><body>\(sections)</body></html>
            """
            try Data(document.utf8).write(to: stage.appendingPathComponent("index.html"), options: .atomic)
            try fileManager.moveItem(at: assets, to: assetDestination)
            do { try fileManager.moveItem(at: stage.appendingPathComponent("index.html"), to: url) }
            catch { try? fileManager.removeItem(at: assetDestination); throw error }
            status = "Exported HTML with local media."
        } catch { status = "HTML export failed: \(error.localizedDescription)" }
    }

    private func htmlBackground(_ page: PageInfo, noteID: Int64, assets: URL, copies: inout [String: URL]) async throws -> String? {
        guard page.storage_kind == "external" else { return nil }
        let key = page.asset ?? "page-\(page.id)"
        if copies[key] == nil {
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("peer-notes-html-\(UUID().uuidString)")
            _ = try await core(["note-copy", "\(noteID)", "\(page.id)", temp.path])
            copies[key] = temp
        }
        guard let source = copies[key] else { return nil }
        let pdf = page.mime_type == "application/pdf"
        let sourceExt = page.asset.flatMap { $0.split(separator: ".").last.map(String.init) }?.lowercased() ?? ""
        let ext = pdf || page.rotation != 0 ? "png" : (["png", "jpg", "jpeg", "gif", "webp"].contains(sourceExt) ? sourceExt : "png")
        let name = "page-\(page.id).\(ext)"
        let target = assets.appendingPathComponent(name)
        if !pdf && page.rotation == 0 { try FileManager.default.copyItem(at: source, to: target); return name }
        let image: NSImage
        if pdf {
            guard let document = PDFDocument(url: source),
                  let pdfPage = document.page(at: page.pdf_page ?? 0) else { throw coreError("PDF page could not be rendered") }
            let bounds = pdfPage.bounds(for: .mediaBox).size
            image = rotatedPageImage(pdfPage.thumbnail(of: NSSize(width: 1400, height: 1400 * bounds.height / max(bounds.width, 1)), for: .mediaBox), degrees: page.rotation)
        } else {
            guard let original = NSImage(contentsOf: source) else { throw coreError("Image page could not be rendered") }
            image = rotatedPageImage(original, degrees: page.rotation)
        }
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let data = bitmap.representation(using: .png, properties: [:]) else { throw coreError("Page PNG could not be rendered") }
        try data.write(to: target, options: .atomic)
        return name
    }

    private func htmlBlock(_ block: Block, assetName: String, assets: URL) throws -> String {
        let text = html(block.text)
        switch block.kind {
        case .heading1: return "<h2>\(text)</h2>"
        case .heading2: return "<h3>\(text)</h3>"
        case .heading3: return "<h4>\(text)</h4>"
        case .bullet: return "<p>• \(text)</p>"
        case .numbered: return "<p>1. \(text)</p>"
        case .todo: return "<p>\(block.checked ? "☑" : "☐") \(text)</p>"
        case .quote: return "<blockquote>\(text)</blockquote>"
        case .code: return "<pre>\(text)</pre>"
        case .divider: return "<hr>"
        case .table:
            return "<table>" + block.cells.map { row in "<tr>" + row.map { "<td>\(html($0.text))</td>" }.joined() + "</tr>" }.joined() + "</table>"
        case .page:
            guard let id = block.pageID else { return "" }
            return "<a class=subcard href=\"#note-\(id)\"><strong>\(html(title(of: id) ?? untitled))</strong><br><small>Open subpage ↗</small></a>"
        case .embed:
            if let media = localMediaURL(block.text) {
                guard FileManager.default.fileExists(atPath: media.path) else { throw coreError("An embedded media file is missing") }
                let target = assets.appendingPathComponent(media.lastPathComponent)
                if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.copyItem(at: media, to: target) }
                let src = "\(pathSegment(assetName))/\(pathSegment(media.lastPathComponent))"
                return ["mp4", "webm"].contains(media.pathExtension.lowercased()) ? "<video controls preload=metadata src=\"\(src)\"></video>" : "<img src=\"\(src)\" alt=\"Embedded image\">"
            }
            if let target = embedTarget(block.text) { return "<p><a href=\"\(html(target.url.absoluteString))\">\(text)</a></p>" }
            return ""
        default: return "<p>\(text.replacingOccurrences(of: "\n", with: "<br>"))</p>"
        }
    }
}

private func htmlInk(_ ink: InkDocument) -> String {
    var svg = "<svg class=ink viewBox=\"0 0 \(ink.width) \(ink.height)\" xmlns=\"http://www.w3.org/2000/svg\">"
    for stroke in ink.strokes where stroke.erasedAt == nil && !stroke.points.isEmpty {
        let valid = stroke.points.filter { $0.x.isFinite && $0.y.isFinite }
        let points = valid.map { "\($0.x),\($0.y)" }.joined(separator: " ")
        let color = rgb(stroke.color) == nil ? "#000000" : stroke.color
        let opacity = stroke.style == "highlighter" ? "0.35" : stroke.style == "pencil" ? "0.75" : "1"
        let width = stroke.width.isFinite && stroke.width > 0 ? stroke.width : 1
        if let dot = valid.first, valid.count == 1 {
            svg += "<circle cx=\"\(dot.x)\" cy=\"\(dot.y)\" r=\"\(max(0.5, width / 2))\" fill=\"\(html(color))\" opacity=\"\(opacity)\"/>"
        } else if !valid.isEmpty {
            svg += "<polyline points=\"\(points)\" fill=\"none\" stroke=\"\(html(color))\" stroke-width=\"\(width)\" stroke-opacity=\"\(opacity)\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/>"
        }
    }
    for event in ink.textEvents where event.x.isFinite && event.y.isFinite {
        for (line, text) in event.text.components(separatedBy: "\n").enumerated() {
            svg += "<text x=\"\(event.x)\" y=\"\(event.y + Double(line + 1) * 26)\" font-size=\"24\" fill=\"black\">\(html(text))</text>"
        }
    }
    return svg + "</svg>"
}
