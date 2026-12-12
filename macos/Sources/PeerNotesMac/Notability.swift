import Foundation

/// Brings a Notability note into Twill from the folder the notability-study skill's read-only `extract`
/// command writes (`note.json` plus `media/assets`). Pages keep their PDF page, handwriting keeps its colour,
/// width and pen-down/up times, and recordings keep their start times, so replay draws the writing with the audio.
struct NotabilityExtraction: Decodable {
    struct Page: Decodable {
        struct Source: Decodable { let id: String; let page: Int }
        let id: String
        let width: Double
        let height: Double
        let pdf: Source?
    }
    struct Stroke: Decodable {
        let path: String
        let width: Double
        let rgba: [Int]
        let page_id: String
        /// Operation fields holding epoch milliseconds; "3" is pen down and "2" pen up.
        let raw_timestamp_fields: [String: Int64]
    }
    struct Recording: Decodable {
        let id: String
        let start_ms: Int64
        let duration_seconds: Double
    }
    struct Media: Decodable { let id: String; let kind: String; let path: String }
    let title: String
    let pages: [Page]
    let strokes: [Stroke]
    let recordings: [Recording]
    let media: [Media]
}

extension NotabilityExtraction.Stroke {
    /// Points in Twill page units, timed evenly between pen down and pen up (Notability keeps no per-point times).
    func inkStroke(scale: Double) -> InkStroke {
        let points = svgPathPoints(path).map { InkPoint(x: $0.x * scale, y: $0.y * scale) }
        let down = Double(raw_timestamp_fields["3"] ?? raw_timestamp_fields["1"] ?? 0) / 1000
        let up = max(Double(raw_timestamp_fields["2"] ?? 0) / 1000, down)
        let times = points.indices.map { down + (up - down) * Double($0) / Double(max(points.count - 1, 1)) }
        let channel = { (index: Int) in min(max(index < rgba.count ? rgba[index] : 0, 0), 255) }
        return InkStroke(points: points, width: width * scale, color: String(format: "#%02X%02X%02X", channel(0), channel(1), channel(2)),
                         pointTimes: down > 0 ? times : [], createdAt: down > 0 ? Date(timeIntervalSince1970: down) : nil,
                         style: channel(3) < 255 ? "highlighter" : nil)
    }
}

/// Imports one extraction; returns a one-line summary. Uses the same core commands and recording files as the app.
func importNotability(from folder: URL, dataDirectory: String = peerNotesDirectory) throws -> String {
    let note = try JSONDecoder().decode(NotabilityExtraction.self, from: Data(contentsOf: folder.appendingPathComponent("note.json")))
    let media = Dictionary(note.media.map { ($0.id.split(separator: "/").last.map { String($0.split(separator: ".")[0]) } ?? $0.id, $0) },
                           uniquingKeysWith: { first, _ in first })
    func file(_ hash: String) throws -> URL {
        guard let item = media[hash] else { throw coreError("The extraction has no file for \(hash.prefix(12))…") }
        let url = folder.appendingPathComponent(item.path).standardizedFileURL
        guard url.path.hasPrefix(folder.standardizedFileURL.path + "/") else { throw coreError("A media path leaves the extraction folder") }
        return url
    }
    func run(_ arguments: [String], body: Data? = nil) throws -> String {
        guard let body else { return try runCore(dataDirectory, arguments) }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("peer-notes-import-\(UUID().uuidString)")
        try body.write(to: temporary)
        defer { try? FileManager.default.removeItem(at: temporary) }
        return try runCore(dataDirectory, arguments + [temporary.path])
    }

    // Pages existed before anything was written on them or recorded, so replays show them from the start.
    let times = note.strokes.compactMap { $0.raw_timestamp_fields["3"] } + note.recordings.map(\.start_ms)
    let pagesAdded = (times.min() ?? Int64(Date().timeIntervalSince1970 * 1000)) - 1000
    let noteID = try run(["note-new", note.title])
    let strokesByPage = Dictionary(grouping: note.strokes, by: \.page_id)
    // Page ids in note order. Consecutive pages of one PDF are added together, sharing its stored file (as do
    // repeats of the same PDF elsewhere in the note).
    var pageIDs: [String] = []
    var index = 0
    while index < note.pages.count {
        guard let source = note.pages[index].pdf else {
            pageIDs.append(try run(["note-ink-new", noteID]))
            index += 1
            continue
        }
        var count = 1
        while index + count < note.pages.count, let next = note.pages[index + count].pdf,
              next.id == source.id, next.page == source.page + count { count += 1 }
        let ids = try JSONDecoder().decode([Int64].self, from: Data(run(["note-append-pdf", noteID, try file(source.id).path,
                                                                         "\(source.page - 1)", "\(count)"]).utf8))
        pageIDs += ids.map(String.init)
        index += count
    }
    var strokeCount = 0
    for (page, pageID) in zip(note.pages, pageIDs) {
        let scale = 1024 / page.width
        let ink: [InkStroke] = (strokesByPage[page.id] ?? []).map { $0.inkStroke(scale: scale) }.filter { !$0.points.isEmpty }
        if page.pdf != nil {
            if !ink.isEmpty {
                // As `PageView` sizes a PDF page's ink: the page's aspect plus room below.
                let document = InkDocument(width: 1024, height: 1024 * page.height / page.width + 400, strokes: ink)
                struct Write: Encodable { let id: Int64?; let kind: String; let content: String }
                let row = Write(id: nil, kind: "ink", content: String(decoding: try JSONEncoder().encode(document), as: UTF8.self))
                _ = try run(["block-sync", pageID], body: try JSONEncoder().encode([row]))
            }
        } else {
            let document = InkDocument(width: 1024, height: max(1365, 1024 * page.height / page.width), strokes: ink)
            _ = try run(["note-ink-save", noteID, pageID], body: try JSONEncoder().encode(document))
        }
        _ = try run(["note-page-created", noteID, pageID, "\(pagesAdded)"])
        strokeCount += ink.count
    }

    let recordings = URL(fileURLWithPath: dataDirectory).appendingPathComponent("recordings", isDirectory: true)
    for recording in note.recordings {
        let source = try file(recording.id)
        let id = UUID()
        let started = Date(timeIntervalSince1970: Double(recording.start_ms) / 1000)
        let directory = recordings.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileName = "segment-0001." + (source.pathExtension.isEmpty ? "m4a" : source.pathExtension)
        try FileManager.default.copyItem(at: source, to: directory.appendingPathComponent(fileName))
        let bytes = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let info = RecordingInfo(id: id, startedAt: started, duration: recording.duration_seconds, state: "finished", markers: [],
                                 segments: [RecordingSegment(id: UUID(), startedAt: started, fileName: fileName,
                                                             duration: recording.duration_seconds, byteCount: bytes, state: "finished")],
                                 noteID: Int64(noteID))
        try JSONEncoder().encode(info).write(to: recordings.appendingPathComponent(id.uuidString).appendingPathExtension("json"), options: .atomic)
    }
    return "Imported \"\(note.title)\" as note \(noteID): \(note.pages.count) pages, \(strokeCount) strokes, \(note.recordings.count) recordings."
}
