import AppKit
import AVFoundation
import PDFKit
import SwiftUI
import UniformTypeIdentifiers
import Vision

struct NoteSummary: Decodable, Identifiable {
    let id: Int64
    let title: String
    let page_count: Int
    let parent_id: Int64?
    /// Milliseconds since 1970 when it went to Recently Deleted.
    let deleted_at: Int64?
}

struct PageInfo: Decodable, Identifiable, Equatable {
    let id: Int64
    let position: Int
    let byte_len: Int
    let storage_kind: String?
    let mime_type: String?
    /// Milliseconds since 1970 when the page was deleted. Deleted pages are hidden but kept for replay.
    let deleted_at: Int64?
    /// Milliseconds since 1970 when the page was added; nil for pages added before this was kept.
    let created_at: Int64?
    /// For a page of a PDF stored once for all its pages: which page (from 0), and the stored file's name.
    var pdf_page: Int?
    var asset: String?
    var rotation: Int

    /// Added after `moment` of a replay and still in the note: shown faintly until the replay reaches it.
    func upcoming(at moment: Date?) -> Bool {
        guard let moment else { return false }
        return deleted_at == nil && Double(created_at ?? 0) > moment.timeIntervalSince1970 * 1000
    }

    /// Whether the page is there at `moment` of a replay, or now when nil: added by then and not yet deleted.
    func present(at moment: Date?) -> Bool {
        guard let moment else { return deleted_at == nil }
        let now = moment.timeIntervalSince1970 * 1000
        return Double(created_at ?? 0) <= now && deleted_at.map { Double($0) > now } ?? true
    }
}

/// Sidebar row. `children` is nil for a leaf so the outline shows no disclosure arrow.
struct NoteNode: Identifiable {
    let id: Int64
    let title: String
    let children: [NoteNode]?
}

/// A page to scroll to and flash when its note opens: where a search found its text.
struct PageTarget: Equatable {
    let note: Int64
    let page: Int64
    /// Every page with the text, in order, and what was searched, for stepping through them with ⌘G.
    var matches: [Int64] = []
    var query = ""
}

/// Note → the pages whose text matches `query`, in page order.
func pagesMatching(_ query: String) async -> [Int64: [Int64]] {
    let hits = (try? JSONDecoder().decode([[Int64]].self, from: Data(await core(["note-search", query]).utf8))) ?? []
    return Dictionary(grouping: hits.filter { $0.count == 2 }, by: { $0[0] }).mapValues { $0.map { $0[1] } }
}

enum SidebarItem: Hashable {
    case note(Int64)
    case devices
    case calendar
    case tls
}

/// A new note's title, in the user's language.
let untitled = String(localized: "Untitled")

/// Runs a core command off the main thread.
func core(_ arguments: [String]) async throws -> String {
    let directory = lapalDirectory
    return try await Task.detached(priority: .userInitiated) { try runCore(directory, arguments) }.value
}

/// Runs a core command that reads `input` from stdin: text that may hold a secret never goes in arguments or files.
func core(_ arguments: [String], stdin input: String) async throws -> String {
    let directory = lapalDirectory
    return try await Task.detached(priority: .userInitiated) { try runCore(directory, arguments, input: Data(input.utf8)) }.value
}

/// Runs a core command whose last argument is a file holding `body` (the core reads content from files).
func core(_ arguments: [String], body: Data) async throws -> String {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-\(UUID().uuidString)")
    try body.write(to: url, options: .atomic)
    defer { try? FileManager.default.removeItem(at: url) }
    return try await core(arguments + [url.path])
}

/// All notes, the sidebar selection, and note-level actions. Shared through the environment.
@MainActor final class NoteLibrary: ObservableObject {
    @Published private(set) var notes: [NoteSummary] = []
    /// Notes that gather a course's notes, by note id (see Repository.swift).
    @Published var repositories: [Int64: RepositoryInfo] = [:]
    /// This term's TLS courses, loaded when a repository is being made.
    @Published var courses: [TLSCourse] = []
    @Published var selection: SidebarItem? {
        didSet {
            guard case .note(let id) = selection else { return }
            remember(id)
            // Opened from a search: go to the first page with the text.
            if !search.isEmpty, let pages = textMatches[id], let page = pages.first {
                reveal = PageTarget(note: id, page: page, matches: pages, query: search.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }
    /// Set to have the open note scroll to a page; the note clears it once there.
    @Published var reveal: PageTarget?
    /// Starred notes, in the order starred, and the notes opened most recently, newest first.
    @Published private(set) var favorites = UserDefaults.standard.array(forKey: "favoriteNotes") as? [Int64] ?? []
    @Published private(set) var recent = UserDefaults.standard.array(forKey: "recentNotes") as? [Int64] ?? []
    @Published var search = ""
    /// Notes whose page text (blocks, or recognized PDF text) matches `search`.
    @Published private(set) var textMatches: [Int64: [Int64]] = [:]
    @Published var status = ""
    @Published private(set) var storageBytes: Int64 = 0
    /// Bumped when a note's pages change, so an open document reloads its page list.
    @Published private(set) var pagesVersion = 0
    /// Page saves running now; clean-up waits for them so it doesn't race an open page.
    var savesInFlight = 0
    /// A burst of assistant edits should refresh the sidebar once, not once per changed block.
    private var assistantReload: Task<Void, Never>?
    /// Pages an assistant changed through the MCP server (core/src/mcp.rs); open pages among them reload.
    @Published private(set) var assistantEdits = AssistantEdits()
    struct AssistantEdits: Equatable { var version = 0; var pages: Set<Int64> = []; var recordings = false }

    var roots: [NoteNode] { tree(matching: search) }

    private func tree(matching search: String) -> [NoteNode] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let notes = notes.filter { $0.deleted_at == nil }
        if !query.isEmpty {
            return notes.filter { $0.title.lowercased().contains(query) || textMatches[$0.id] != nil }.map { NoteNode(id: $0.id, title: $0.title, children: nil) }
        }
        let byParent = Dictionary(grouping: notes, by: \.parent_id)
        func node(_ note: NoteSummary) -> NoteNode {
            let children = (byParent[note.id] ?? []).reversed().map(node)
            return NoteNode(id: note.id, title: note.title, children: children.isEmpty ? nil : children)
        }
        // Children oldest first, like blocks in a page; top level newest first.
        return (byParent[nil] ?? []).map(node)
    }

    func title(of id: Int64) -> String? { notes.first { $0.id == id }?.title }

    /// The notes `id` is inside, outermost first.
    func path(to id: Int64) -> [NoteSummary] {
        var result: [NoteSummary] = []
        var current = parent(of: id)
        while let parent = current, let note = notes.first(where: { $0.id == parent }) {
            result.insert(note, at: 0)
            current = note.parent_id
        }
        return result
    }

    /// The notes directly inside `id` and not in Recently Deleted, oldest first like the sidebar.
    func children(of id: Int64) -> [NoteSummary] { notes.filter { $0.parent_id == id && $0.deleted_at == nil }.reversed() }

    var favoriteNotes: [NoteSummary] { favorites.compactMap { id in notes.first { $0.id == id && $0.deleted_at == nil } } }

    func toggleFavorite(_ id: Int64) {
        if let index = favorites.firstIndex(of: id) { favorites.remove(at: index) } else { favorites.append(id) }
        UserDefaults.standard.set(favorites, forKey: "favoriteNotes")
    }

    private func remember(_ id: Int64) {
        guard recent.first != id else { return }
        recent = Array(([id] + recent.filter { $0 != id }).prefix(20))
        UserDefaults.standard.set(recent, forKey: "recentNotes")
    }

    /// Recently Deleted, newest first: the notes deleted themselves, not the ones that went along inside them.
    var deleted: [NoteSummary] {
        notes.filter { note in note.deleted_at != nil && notes.first { $0.id == note.parent_id }?.deleted_at != note.deleted_at }
            .sorted { ($0.deleted_at ?? 0) > ($1.deleted_at ?? 0) }
    }

    /// Whether `id` is `ancestor` or a note somewhere inside it.
    private func isInside(_ id: Int64, _ ancestor: Int64) -> Bool {
        var current: Int64? = id
        while let note = current {
            if note == ancestor { return true }
            current = notes.first { $0.id == note }?.parent_id
        }
        return false
    }

    /// Puts the selected notes inside `parent`, or at the top level when nil.
    func move(_ ids: [Int64], into parent: Int64?) async {
        guard let first = ids.first, canMove(ids, into: parent) else { return }
        do {
            _ = try await core(["note-move", "\(first)", parent.map { "\($0)" } ?? "none"] + ids.dropFirst().map(String.init))
            if ids.count == 1 {
                let name = title(of: first) ?? untitled
                status = parent.map { String(localized: "Moved “\(name)” into “\(title(of: $0) ?? untitled)”.") }
                    ?? String(localized: "Moved “\(name)” to the top level.")
            } else {
                status = parent.map { String(localized: "Moved \(ids.count) notes into “\(title(of: $0) ?? untitled)”.") }
                    ?? String(localized: "Moved \(ids.count) notes to the top level.")
            }
            await reload()
        } catch { status = String(localized: "Note not moved: \(error.localizedDescription)") }
    }

    func canMove(_ ids: [Int64], into destination: Int64?) -> Bool {
        guard ids.contains(where: { parent(of: $0) != destination }) else { return false }
        if let destination, ids.contains(where: { isInside(destination, $0) }) { return false }
        return true
    }

    /// Active notes outside the selected subtrees, in sidebar order with their depth.
    func moveTargets(for ids: [Int64]) -> [(id: Int64, title: String, depth: Int)] {
        let moving = Set(ids)
        func walk(_ nodes: [NoteNode], _ depth: Int) -> [(id: Int64, title: String, depth: Int)] {
            nodes.filter { !moving.contains($0.id) }.flatMap { [($0.id, $0.title, depth)] + walk($0.children ?? [], depth + 1) }
        }
        return walk(tree(matching: ""), 0)
    }

    func parent(of id: Int64) -> Int64? { notes.first { $0.id == id }?.parent_id }

    /// Moves the note and the notes inside it to Recently Deleted, where they can be restored.
    /// `repository` limits the operation to a note still owned by the repository containing its embed.
    @discardableResult
    func moveToRecentlyDeleted(_ id: Int64, undoable: Bool = true, repository: Int64? = nil,
                               undoManager: UndoManager? = nil) async -> Bool {
        do {
            let now = "\(Int64(Date().timeIntervalSince1970 * 1000))"
            if let repository {
                _ = try await core(["note-trash-child", "\(id)", now, "\(repository)"])
            } else {
                _ = try await core(["note-mark-deleted", "\(id)", now])
            }
            if undoable {
                Undo.record(String(localized: "Delete Note"), in: undoManager, undo: { await self.restore(id, open: repository == nil) },
                            redo: { _ = await self.moveToRecentlyDeleted(id, undoable: false, repository: repository) })
            }
            if case .note(let open) = selection, isInside(open, id) { selection = nil }
            status = String(localized: "Moved “\(title(of: id) ?? untitled)” to Recently Deleted.")
            await reload()
            return true
        } catch {
            status = String(localized: "Note not deleted: \(error.localizedDescription)")
            return false
        }
    }

    func trashSelection(_ ids: [Int64], repository: Int64? = nil, undoManager: UndoManager? = nil) async {
        if ids.count == 1, let id = ids.first {
            await moveToRecentlyDeleted(id, repository: repository, undoManager: undoManager)
            return
        }
        var deleted: [Int64] = []
        for id in ids {
            if await moveToRecentlyDeleted(id, undoable: false, repository: repository) { deleted.append(id) }
        }
        guard !deleted.isEmpty else { return }
        let restoredIDs = deleted
        Undo.record(String(localized: "Delete Notes"), in: undoManager, undo: {
            for id in restoredIDs { await self.restore(id, open: false) }
        }, redo: {
            for id in restoredIDs { await self.moveToRecentlyDeleted(id, undoable: false, repository: repository) }
        })
    }

    func restore(_ id: Int64, open: Bool = true) async {
        do {
            _ = try await core(["note-mark-deleted", "\(id)", "none"])
            await reload()
            if open { selection = .note(id) }
        } catch { status = String(localized: "Note not restored: \(error.localizedDescription)") }
    }

    /// Deletes the note and the notes inside it for good, with their pages and files. Their recordings stay.
    func deletePermanently(_ id: Int64) async {
        do {
            _ = try await core(["note-delete", "\(id)"])
            await reload()
        } catch { status = String(localized: "Note not deleted: \(error.localizedDescription)") }
    }

    func searchText() async {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { textMatches = [:]; return }
        let found = await pagesMatching(query)
        if query == search.trimmingCharacters(in: .whitespacesAndNewlines) { textMatches = found }
    }

    /// Stores the text of the note's pages that have none yet, or of every page when `again`: a PDF's own text plus
    /// what OCR reads from the page with its handwriting, so search finds them and "Copy page text" works. Only the
    /// page's text row is written, so pages may be open.
    @discardableResult
    func recognizeText(in noteID: Int64, only ids: Set<Int64>? = nil, again: Bool = false) async -> Int {
        struct Row: Decodable { let kind: String; let content: String }
        var found = 0, read = 0
        do {
            let pages = try JSONDecoder().decode([PageInfo].self, from: Data(await core(["note-pages", "\(noteID)"]).utf8))
                .filter { $0.deleted_at == nil && (ids?.contains($0.id) ?? true) }
            // One copy per stored file: the pages of a PDF share it.
            var copies: [String: URL] = [:]
            let inkFile = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-ink-\(UUID().uuidString).json")
            defer {
                for url in copies.values { try? FileManager.default.removeItem(at: url) }
                try? FileManager.default.removeItem(at: inkFile)
            }
            for (index, page) in pages.enumerated() {
                let rows = try JSONDecoder().decode([Row].self, from: Data(await core(["block-dump", "\(page.id)"]).utf8))
                if !again, rows.contains(where: { $0.kind == "pagetext" }) { continue }
                let pdf = page.mime_type == "application/pdf"
                guard let (file, ink, strokes) = try await pageInputs(page, of: noteID, rows: rows.map { ($0.kind, $0.content) }, copies: &copies)
                else { continue }
                if strokes, let ink { try ink.write(to: inkFile, options: .atomic) }
                status = String(localized: "Recognizing text… \(index + 1) of \(pages.count) pages")
                let pageIndex = page.pdf_page ?? 0
                let text = try await Task.detached(priority: .utility) { [file] in
                    try recognizeInHelper(fileAt: file, pdf: pdf, page: pageIndex, ink: strokes ? inkFile : nil)
                }.value
                // Stored even when empty, so the page isn't read again.
                _ = try await core(["block-page-text", "\(page.id)"], body: Data(text.utf8))
                read += 1
                if !text.isEmpty { found += 1 }
            }
            status = String(localized: "Text found on \(found) of \(read) pages.")
        } catch { status = String(localized: "Text recognition stopped: \(error.localizedDescription)") }
        return found
    }

    /// What text recognition reads a page from: the PDF or image under it (copied once per stored file into
    /// `copies`), and its handwriting, with whether any stroke is still there. Nil when the page has neither.
    private func pageInputs(_ page: PageInfo, of noteID: Int64, rows: [(kind: String, content: String)],
                            copies: inout [String: URL]) async throws -> (file: URL?, ink: Data?, strokes: Bool)? {
        let pdf = page.mime_type == "application/pdf"
        var ink = rows.first { $0.kind == "ink" }.flatMap { Data(base64Encoded: $0.content) }
        var file: URL?
        if page.storage_kind == "external", pdf || page.mime_type?.hasPrefix("image/") == true {
            let key = page.asset ?? "page-\(page.id)"
            if copies[key] == nil {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-text-\(UUID().uuidString).\(pdf ? "pdf" : "asset")")
                _ = try await core(["note-copy", "\(noteID)", "\(page.id)", url.path])
                copies[key] = url
            }
            file = copies[key]
        } else if page.storage_kind == "inline" {
            // A blank page is its handwriting.
            ink = Data(base64Encoded: try await core(["note-read", "\(noteID)", "\(page.id)"]).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let strokes = ink.flatMap { try? JSONDecoder().decode(InkDocument.self, from: $0) }?.strokes.contains { $0.erasedAt == nil } ?? false
        return file != nil || strokes ? (file, ink, strokes) : nil
    }

    /// Where `query` is on the page, read from the page as drawn (PDF, pictures, handwriting): rectangles in fractions
    /// of the page's width, from its top-left. Typed blocks are not included; they highlight themselves.
    func locate(_ query: String, on page: PageInfo, in noteID: Int64) async -> [CGRect] {
        struct Row: Decodable { let kind: String; let content: String }
        var copies: [String: URL] = [:]
        let inkFile = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-ink-\(UUID().uuidString).json")
        defer {
            for url in copies.values { try? FileManager.default.removeItem(at: url) }
            try? FileManager.default.removeItem(at: inkFile)
        }
        do {
            let rows = try JSONDecoder().decode([Row].self, from: Data(await core(["block-dump", "\(page.id)"]).utf8))
            guard let (file, ink, strokes) = try await pageInputs(page, of: noteID, rows: rows.map { ($0.kind, $0.content) }, copies: &copies)
            else { return [] }
            if strokes, let ink { try ink.write(to: inkFile, options: .atomic) }
            let pdf = page.mime_type == "application/pdf", index = page.pdf_page ?? 0
            return try await Task.detached(priority: .userInitiated) { [file] in
                try locateInHelper(query, fileAt: file, pdf: pdf, page: index, ink: strokes ? inkFile : nil)
            }.value
        } catch { return [] }
    }

    /// Pages whose handwriting changed, read again a little after the writing stops.
    private var pendingHandwriting: [Int64: Set<Int64>] = [:]
    private var handwritingReader: Task<Void, Never>?

    func handwritingChanged(on page: Int64, in noteID: Int64) {
        pendingHandwriting[noteID, default: []].insert(page)
        handwritingReader?.cancel()
        handwritingReader = Task {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            let changed = pendingHandwriting
            pendingHandwriting = [:]
            for (note, pages) in changed { await recognizeText(in: note, only: pages, again: true) }
        }
    }

    func reload() async {
        do {
            notes = try JSONDecoder().decode([NoteSummary].self, from: Data(await core(["note-list"]).utf8))
            if selection == nil, let first = roots.first { selection = .note(first.id) }
            storageBytes = await Task.detached { storageUsage() }.value
            await loadRepositories()
        } catch { status = String(localized: "Notes could not be loaded: \(error.localizedDescription)") }
    }

    /// Creates an empty note with one blank page (nested when `parent` is given) and returns its id.
    func create(parent: Int64? = nil) async -> Int64? {
        do {
            let id = try await core(["note-new", untitled] + (parent.map { ["\($0)"] } ?? []))
            _ = try await core(["note-ink-new", id])
            await reload()
            return Int64(id)
        } catch { status = String(localized: "Note could not be created: \(error.localizedDescription)"); return nil }
    }

    func rename(_ id: Int64, to title: String) async {
        do {
            _ = try await core(["note-rename", "\(id)", title])
            await reload()
        } catch { status = String(localized: "Title not saved: \(error.localizedDescription)") }
    }

    func addBlankPage(to noteID: Int64) async {
        let at = timelineClock()
        do {
            await stampAdded([try await core(["note-ink-new", "\(noteID)"])], in: noteID, at: at)
            pagesChanged()
        } catch { status = String(localized: "Page not added: \(error.localizedDescription)") }
    }

    func addLinkPage(_ link: Block, to noteID: Int64) async throws {
        let page = try await core(["note-ink-new", "\(noteID)"])
        do {
            _ = try await core(["block-append", page, link.kind.rawValue], body: Data(link.encoded().utf8))
        } catch {
            _ = try? await core(["note-page-delete", "\(noteID)", page])
            throw error
        }
        await stampAdded([page], in: noteID, at: timelineClock())
        pagesChanged()
    }

    /// The sound of a lecture video or an audio file becomes a recording of the note, so it is transcribed on this Mac
    /// like a recording made here (and can be saved as its own transcript note).
    private func keepAudio(of url: URL, in noteID: Int64) async throws {
        guard let recording = RecordingController.current else { return }
        if url.pathExtension.lowercased() == "m4a" {
            try recording.importLectureAudio(url, noteID: noteID)
            return
        }
        guard #available(macOS 15, *), let export = AVAssetExportSession(asset: AVURLAsset(url: url), presetName: AVAssetExportPresetAppleM4A)
        else { throw coreError(String(localized: "Audio extraction is unavailable.")) }
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: audio) }
        try await export.export(to: audio, as: .m4a)
        try recording.importLectureAudio(audio, noteID: noteID)
    }

    /// Imports a PDF (one page per PDF page, each stored as its own file and loaded only when shown) or a file.
    @discardableResult
    func importFile(into noteID: Int64, from url: URL) async -> Bool {
        let at = timelineClock()
        do {
            let added: [String]
            let ext = url.pathExtension.lowercased()
            if ["mp4", "webm", "mov", "m4v"].contains(ext) {
                if ["mp4", "webm"].contains(ext) {
                    let asset = try await core(["media-import", url.path])
                    try await addLinkPage(Block(kind: .embed, text: "asset:" + asset), to: noteID)
                }
                try await keepAudio(of: url, in: noteID)
                return true
            }
            if ["m4a", "mp3", "wav", "aac", "caf", "aiff", "aif"].contains(ext) {
                try await keepAudio(of: url, in: noteID)
                status = String(localized: "Added the audio as a recording; its transcript is being made on this Mac.")
                return true
            }
            if ["pptx", "docx", "xlsx", "ppt", "doc", "odp"].contains(ext) {
                status = String(localized: "Converting \(url.lastPathComponent)…")
                let (pdf, folder) = try await Task.detached { try self.convertOfficeFile(url) }.value
                defer { try? FileManager.default.removeItem(at: folder) }
                added = try await importPDFPages(pdf, into: noteID)
            } else if ext == "hwpx" {
                let (rows, images) = try await Task.detached { try (parseHWPX(url), hwpxImages(url)) }.value
                struct Write: Encodable { let id: Int64?; let kind: String; let content: String }
                var imported: [String] = []
                do {
                    let page = try await core(["note-ink-new", "\(noteID)"])
                    imported.append(page)
                    _ = try await core(["block-sync", page], body: JSONEncoder().encode(rows.map { Write(id: nil, kind: $0.kind, content: $0.content) }))
                    for image in images {
                        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-hwpx-\(UUID().uuidString)-\(image.name)")
                        try image.data.write(to: file, options: .atomic)
                        defer { try? FileManager.default.removeItem(at: file) }
                        imported.append(try await core(["note-append", "\(noteID)", file.path]))
                    }
                    added = imported
                } catch {
                    for page in imported.reversed() { _ = try? await core(["note-page-delete", "\(noteID)", page]) }
                    throw error
                }
            } else if ext == "pdf" {
                status = String(localized: "Importing \(url.lastPathComponent)…")
                added = try await importPDFPages(url, into: noteID)
            } else {
                added = [try await core(["note-append", "\(noteID)", url.path])]
            }
            await stampAdded(added, in: noteID, at: at)
            status = String(localized: "Imported \(url.lastPathComponent).")
            pagesChanged()
            // The pages show now; their text is read in the background, a page at a time.
            let ids = Set(added.compactMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
            Task { await recognizeText(in: noteID, only: ids) }
            return true
        } catch {
            status = String(localized: "Import failed: \(error.localizedDescription)")
            return false
        }
    }

    private nonisolated func convertOfficeFile(_ url: URL) throws -> (URL, URL) {
        let soffice = URL(fileURLWithPath: "/Applications/LibreOffice.app/Contents/MacOS/soffice")
        guard FileManager.default.isExecutableFile(atPath: soffice.path) else { throw coreError("LibreOffice is required") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-office-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = soffice
        process.arguments = ["-env:UserInstallation=\(folder.appendingPathComponent("profile").absoluteString)", "--headless", "--convert-to", "pdf", "--outdir", folder.path, url.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        let pdf = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent).appendingPathExtension("pdf")
        guard process.terminationStatus == 0, FileManager.default.fileExists(atPath: pdf.path) else {
            try? FileManager.default.removeItem(at: folder)
            throw coreError("LibreOffice could not convert this file")
        }
        return (pdf, folder)
    }

    /// Hides the page from now on; its content is kept so replays of earlier moments still show it.
    func deletePage(_ pageID: Int64, of noteID: Int64, undoable: Bool = true) async {
        do {
            let at = Int64((timelineClock().timeIntervalSince1970 * 1000).rounded())
            _ = try await core(["note-page-mark", "\(noteID)", "\(pageID)", "\(at)"])
            if undoable {
                Undo.record(String(localized: "Delete Page"), undo: { await self.restorePage(pageID, of: noteID) },
                            redo: { await self.deletePage(pageID, of: noteID, undoable: false) })
            }
            pagesChanged()
        } catch { status = String(localized: "Page not deleted: \(error.localizedDescription)") }
    }

    func movePage(_ page: PageInfo, from noteID: Int64, to target: Int64, at position: Int) async {
        do {
            while savesInFlight > 0 { try await Task.sleep(for: .milliseconds(50)) }
            _ = try await core(["note-page-move", "\(noteID)", "\(page.id)", "\(target)", "\(position)"])
            pagesChanged()
        } catch { status = String(localized: "Page could not be moved: \(error.localizedDescription)") }
    }

    func rotatePage(_ page: PageInfo, of noteID: Int64) async {
        do {
            while savesInFlight > 0 { try await Task.sleep(for: .milliseconds(50)) }
            _ = try await core(["note-page-rotate", "\(noteID)", "\(page.id)"])
            pagesChanged()
        } catch { status = String(localized: "Page could not be rotated: \(error.localizedDescription)") }
    }

    /// Removes these notes' deleted pages (with their files), deleted blocks and characters, deleted table rows and
    /// columns, and erased handwriting for good. Replays no longer show them. Pages must not be open while it runs.
    /// A page with a row this app can't read is left alone rather than risk losing that row.
    func cleanUpDeleted(in noteIDs: [Int64], sessionStart: (UUID) -> Date?) async {
        struct Row: Decodable { let id: Int64; let kind: String; let content: String }
        struct Write: Encodable { let id: Int64?; let kind: String; let content: String }
        var pagesGone = 0, blocksGone = 0, charactersGone = 0, strokesGone = 0, skipped = 0
        do {
            for noteID in noteIDs {
                let pages = try JSONDecoder().decode([PageInfo].self, from: Data(await core(["note-pages", "\(noteID)"]).utf8))
                for page in pages {
                    if page.deleted_at != nil {
                        _ = try await core(["note-page-delete", "\(noteID)", "\(page.id)"])
                        pagesGone += 1
                        continue
                    }
                    let rows = try JSONDecoder().decode([Row].self, from: Data(await core(["block-dump", "\(page.id)"]).utf8))
                    var blocks: [Block] = []
                    var ink: (id: Int64, document: InkDocument)?
                    var pageText: Write?
                    var readable = true
                    var strokesFound = 0
                    for row in rows {
                        guard let data = Data(base64Encoded: row.content) else { readable = false; break }
                        if row.kind == "ink" {
                            guard let document = try? JSONDecoder().decode(InkDocument.self, from: data) else { readable = false; break }
                            ink = (row.id, document)
                        } else if row.kind == "pagetext" {
                            pageText = Write(id: row.id, kind: row.kind, content: String(decoding: data, as: UTF8.self))
                        } else if Block.Kind(rawValue: row.kind) != nil {
                            blocks.append(Block.decode(rowID: row.id, kind: row.kind, content: data, sessionStart: sessionStart))
                        } else { readable = false; break }
                    }
                    guard readable else { skipped += 1; continue }
                    let purged = purgeDeleted(blocks)
                    if var found = ink { strokesFound = found.document.purgeErased(); ink = found }
                    if purged.removedBlocks + purged.characters + strokesFound > 0 {
                        var writes = purged.blocks.map { Write(id: $0.rowID, kind: $0.kind.rawValue, content: $0.encoded()) }
                        if let pageText { writes.append(pageText) }
                        if let ink {
                            writes.append(Write(id: ink.id, kind: "ink", content: String(decoding: try JSONEncoder().encode(ink.document), as: UTF8.self)))
                        }
                        _ = try await core(["block-sync", "\(page.id)"], body: JSONEncoder().encode(writes))
                        (blocksGone, charactersGone, strokesGone) = (blocksGone + purged.removedBlocks, charactersGone + purged.characters, strokesGone + strokesFound)
                    }
                    // Handwriting on a blank page is the page itself.
                    if page.storage_kind == "inline",
                       let body = Data(base64Encoded: try await core(["note-read", "\(noteID)", "\(page.id)"])),
                       var document = try? JSONDecoder().decode(InkDocument.self, from: body), document.kind == "ink" {
                        let erased = document.purgeErased()
                        if erased > 0 {
                            _ = try await core(["note-ink-save", "\(noteID)", "\(page.id)"], body: JSONEncoder().encode(document))
                            strokesGone += erased
                        }
                    }
                }
            }
            status = String(localized: "Cleaned up \(pagesGone) pages, \(blocksGone) blocks, \(charactersGone) characters and \(strokesGone) strokes")
                + (skipped > 0 ? "; \(skipped) pages left as they were." : ".")
        } catch { status = String(localized: "Clean-up stopped: \(error.localizedDescription)") }
        pagesChanged()
    }

    func restorePage(_ pageID: Int64, of noteID: Int64) async {
        do {
            _ = try await core(["note-page-mark", "\(noteID)", "\(pageID)", "none"])
            pagesChanged()
        } catch { status = String(localized: "Page not restored: \(error.localizedDescription)") }
    }

    func exportPage(_ page: PageInfo, of noteID: Int64) async {
        let panel = NSSavePanel()
        let ext = page.mime_type == "application/pdf" ? "pdf" : page.rotation != 0 ? "png" : page.mime_type?.split(separator: "/").last.map(String.init) ?? "json"
        panel.nameFieldStringValue = "page-\(page.position + 1).\(ext)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            if let index = page.pdf_page {
                // The stored file holds the whole PDF; write just this page.
                let whole = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-export-\(UUID().uuidString).pdf")
                defer { try? FileManager.default.removeItem(at: whole) }
                _ = try await core(["note-copy", "\(noteID)", "\(page.id)", whole.path])
                guard let document = PDFDocument(url: whole), let single = document.page(at: index)?.copy() as? PDFPage else {
                    throw coreError("The PDF page could not be read")
                }
                single.rotation = (single.rotation + page.rotation) % 360
                let output = PDFDocument()
                output.insert(single, at: 0)
                guard output.write(to: url) else { throw coreError("The page could not be saved") }
            } else if page.storage_kind == "external" {
                if page.rotation != 0, page.mime_type?.hasPrefix("image/") == true {
                    let source = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-export-\(UUID().uuidString)")
                    defer { try? FileManager.default.removeItem(at: source) }
                    _ = try await core(["note-copy", "\(noteID)", "\(page.id)", source.path])
                    guard let image = NSImage(contentsOf: source), let tiff = rotatedPageImage(image, degrees: page.rotation).tiffRepresentation,
                          let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
                        throw coreError("The rotated image could not be saved")
                    }
                    try png.write(to: url, options: .atomic)
                } else {
                    _ = try await core(["note-copy", "\(noteID)", "\(page.id)", url.path])
                }
            } else {
                guard let data = Data(base64Encoded: try await core(["note-read", "\(noteID)", "\(page.id)"])) else {
                    throw coreError("Invalid page data")
                }
                try data.write(to: url, options: .atomic)
            }
            status = String(localized: "Exported page \(page.position + 1).")
        } catch { status = String(localized: "Export failed: \(error.localizedDescription)") }
    }

    /// Saves the whole note as one PDF: its pages, typed blocks and handwriting as they are now.
    func exportNotePDF(_ noteID: Int64) async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(title(of: noteID) ?? untitled).pdf"
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        await exportNotePDF(noteID, to: url)
    }

    /// `quietly`: for page thumbnails, without export messages in the status line.
    func exportNotePDF(_ noteID: Int64, to url: URL, quietly: Bool = false) async {
        struct Row: Decodable { let kind: String; let content: String }
        var copies: [String: URL] = [:]
        var documents: [URL: PDFDocument] = [:]
        defer { for copy in copies.values { try? FileManager.default.removeItem(at: copy) } }
        do {
            let pages = try JSONDecoder().decode([PageInfo].self, from: Data(await core(["note-pages", "\(noteID)"]).utf8))
                .filter { $0.deleted_at == nil }
            var drawn: [ExportPage] = []
            for (index, page) in pages.enumerated() {
                if !quietly { status = String(localized: "Exporting page \(index + 1) of \(pages.count)…") }
                let rows = try JSONDecoder().decode([Row].self, from: Data(await core(["block-dump", "\(page.id)"]).utf8))
                let blocks = rows.compactMap { row -> Block? in
                    guard Block.Kind(rawValue: row.kind) != nil, let data = Data(base64Encoded: row.content) else { return nil }
                    return Block.decode(rowID: 0, kind: row.kind, content: data)
                }
                var export = ExportPage(blocks: purgeDeleted(blocks).blocks)
                if let (file, ink, _) = try await pageInputs(page, of: noteID, rows: rows.map { ($0.kind, $0.content) }, copies: &copies) {
                    export.ink = ink.flatMap { try? JSONDecoder().decode(InkDocument.self, from: $0) }
                    if let file, page.mime_type == "application/pdf" {
                        let document = documents[file] ?? PDFDocument(url: file)
                        documents[file] = document
                        if let pdf = document?.page(at: page.pdf_page ?? 0) {
                            if page.rotation == 0 { export.pdfPage = pdf }
                            else {
                                let box = pdf.bounds(for: .mediaBox).size
                                let image = pdf.thumbnail(of: NSSize(width: 2000, height: 2000 * box.height / max(box.width, 1)), for: .mediaBox)
                                export.picture = rotatedPageImage(image, degrees: page.rotation).cgImage(forProposedRect: nil, context: nil, hints: nil)
                            }
                        }
                    } else if let file {
                        if let image = NSImage(contentsOf: file) {
                            export.picture = rotatedPageImage(image, degrees: page.rotation).cgImage(forProposedRect: nil, context: nil, hints: nil)
                        }
                    }
                }
                drawn.append(export)
            }
            try writeNotePDF(drawn, to: url) { self.title(of: $0) }
            if !quietly { status = String(localized: "Exported the note as a PDF.") }
        } catch { if !quietly { status = String(localized: "Export failed: \(error.localizedDescription)") } }
    }

    func exportManifest() async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "lapal-manifest.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(await core(["note-manifest"]).utf8).write(to: url, options: .atomic)
            status = String(localized: "Exported note metadata.")
        } catch { status = String(localized: "Export failed: \(error.localizedDescription)") }
    }

    /// The core stamps pages with the time they were added. Pages added while a recording is replayed count as
    /// added at the replayed moment instead, so later replays show them appear there.
    private func stampAdded(_ pageIDs: [String], in noteID: Int64, at moment: Date) async {
        guard abs(moment.timeIntervalSinceNow) > 1 else { return }
        let milliseconds = Int64((moment.timeIntervalSince1970 * 1000).rounded())
        for id in pageIDs {
            _ = try? await core(["note-page-created", "\(noteID)", id.trimmingCharacters(in: .whitespacesAndNewlines), "\(milliseconds)"])
        }
    }

    /// Follows `notes/mcp-edits.jsonl`, where the MCP server notes each page it changes, for as long as the app runs.
    /// An open page has to reload such an edit: its next save writes the blocks it holds and would undo it.
    func followAssistantEdits() async {
        let path = (lapalDirectory as NSString).appendingPathComponent("notes/mcp-edits.jsonl")
        var offset = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
        struct Edit: Decodable { let note: Int64?; let page: Int64?; let recording: String? }
        while !Task.isCancelled {
            // Keep the open page close to the assistant's tool stream without rebuilding the whole library.
            try? await Task.sleep(for: .milliseconds(250))
            guard let handle = FileHandle(forReadingAtPath: path) else { continue }
            defer { try? handle.close() }
            let size = Int((try? handle.seekToEnd()) ?? 0)
            if size < offset { offset = 0 } // the log was cleared
            guard size > offset, (try? handle.seek(toOffset: UInt64(offset))) != nil,
                  let data = try? handle.readToEnd(), let end = data.lastIndex(of: UInt8(ascii: "\n")) else { continue }
            offset += end + 1 // whole lines only: a line being written is read next time
            let edits = data[..<end].split(separator: UInt8(ascii: "\n")).compactMap { try? JSONDecoder().decode(Edit.self, from: Data($0)) }
            assistantEdits = AssistantEdits(version: assistantEdits.version + 1, pages: Set(edits.compactMap(\.page)),
                                            recordings: edits.contains { $0.recording != nil })
            pagesChanged(reloadLibrary: edits.contains { $0.page == 0 })
            // Pages an AI brought in (a TLS file, a PDF) get their text read too, so search, preparation and exams see
            // them; pages that already have text are skipped.
            let added = Dictionary(grouping: edits.compactMap { e in e.note.flatMap { n in e.page.map { (n, $0) } } }, by: \.0)
                .mapValues { Set($0.map(\.1)) }
            if !added.isEmpty { Task { for (note, pages) in added { await recognizeText(in: note, only: pages) } } }
        }
    }

    private func pagesChanged(reloadLibrary: Bool = true) {
        pagesVersion += 1
        guard reloadLibrary else { return }
        assistantReload?.cancel()
        assistantReload = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            await self.reload()
        }
    }

    /// Splits the PDF into single-page files and appends each as a page. On failure, pages already added are removed.
    private func importPDFPages(_ url: URL, into noteID: Int64) async throws -> [String] {
        let directory = lapalDirectory
        return try await Task.detached(priority: .userInitiated) {
            guard let document = PDFDocument(url: url), document.pageCount > 0 else { throw coreError("PDF could not be opened") }
            if document.isLocked { throw coreError("The PDF is password protected") }
            // Stored once; every page points into it. The core undoes a partial import itself.
            let ids = try JSONDecoder().decode([Int64].self, from: Data(runCore(directory, ["note-append-pdf", "\(noteID)", url.path, "0", "\(document.pageCount)"]).utf8))
            return ids.map(String.init)
        }.value
    }
}

/// `recognizedText` run in a fresh copy of this app. On this macOS, Vision's accurate recogniser (the one that
/// reads Korean) fails every request after a process's first with e5rt error 13, so each file gets its own process.
/// The first run after a restart compiles Apple's model, which took 30 s to several minutes here: hence the long
/// timeout, and `warmUpRecognizer` at launch. A run that reported an error is retried once, and throws rather than
/// pass off a failure as a page without text.
func recognizeInHelper(fileAt url: URL?, pdf: Bool, page: Int = 0, ink: URL? = nil, timeout: TimeInterval = 300) throws -> String {
    guard let executable = Bundle.main.executableURL else { throw coreError("Text recognition is unavailable") }
    for _ in 1...2 {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--recognize", url?.path ?? "-", pdf ? "pdf" : "image", "\(page)"] + (ink.map { [$0.path] } ?? [])
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let stop = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let failure = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        stop.cancel()
        let text = String(decoding: data, as: UTF8.self)
        if process.terminationReason == .uncaughtSignal { throw coreError("Text recognition took too long") }
        // The helper exits non-zero when Vision fails (see `Launch`); try once more, then give up.
        if process.terminationStatus == 0 { return text }
        _ = failure
    }
    throw coreError("Text recognition failed")
}

/// `locate` in a short-lived copy of the app, for the same reason as `recognizeInHelper`.
func locateInHelper(_ query: String, fileAt url: URL?, pdf: Bool, page: Int, ink: URL?, timeout: TimeInterval = 120) throws -> [CGRect] {
    guard let executable = Bundle.main.executableURL else { throw coreError("Text recognition is unavailable") }
    let process = Process()
    process.executableURL = executable
    process.arguments = ["--locate", url?.path ?? "-", pdf ? "pdf" : "image", "\(page)", query] + (ink.map { [$0.path] } ?? [])
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let stop = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    stop.cancel()
    let boxes = (try? JSONDecoder().decode([[Double]].self, from: data)) ?? []
    return boxes.filter { $0.count == 4 }.map { CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) }
}

/// Runs one recognition in the background so Apple's model is compiled before the first real one.
func warmUpRecognizer() {
    let image = NSImage(size: NSSize(width: 240, height: 80), flipped: false) { rect in
        NSColor.white.setFill()
        rect.fill()
        ("가나 AB" as NSString).draw(at: NSPoint(x: 10, y: 20), withAttributes: [.font: NSFont.systemFont(ofSize: 36)])
        return true
    }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-warm-up-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: url) }
    guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]),
          (try? png.write(to: url)) != nil else { return }
    _ = try? recognizeInHelper(fileAt: url, pdf: false, timeout: 600)
}

/// The text on a page: a PDF page's own text, plus what Vision reads (Korean and English) from the page drawn with
/// its handwriting on top, so pictures inside a PDF, scans and handwriting are found too. `url` is the PDF or
/// image under the page, nil for a blank page.
/// Throws when Vision fails, so a page's stored text is never replaced by less than it had.
func recognizedText(fileAt url: URL?, pdf: Bool, page index: Int = 0, ink: InkDocument? = nil) throws -> String {
    var own = ""
    var background: NSImage?
    if let url, pdf {
        guard let document = PDFDocument(url: url), let page = document.page(at: index) else { return "" }
        own = page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Drawn while the document is held: a page whose document is gone renders blank.
        background = withExtendedLifetime(document) { page.thumbnail(of: NSSize(width: 2200, height: 2200), for: .mediaBox) }
    } else if let url {
        background = NSImage(contentsOf: url)
    }
    if let ink {
        own = mergedText(own, ink.textEvents.map(\.text).joined(separator: "\n"))
    }
    let picture: CGImage?
    if let ink, ink.strokes.contains(where: { $0.erasedAt == nil }) {
        let pageHeight = background.map { ink.width * $0.size.height / max($0.size.width, 1) } ?? ink.height
        let bottom = max(pageHeight, ink.strokes.flatMap(\.points).map(\.y).max() ?? 0)
        let corners = [InkPoint(x: 0, y: 0), InkPoint(x: ink.width, y: 0), InkPoint(x: ink.width, y: bottom), InkPoint(x: 0, y: bottom)]
        picture = lassoPicture(corners, ink: ink, page: background, pageHeight: pageHeight)
    } else {
        picture = background?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
    return mergedText(own, try picture.map(recognize) ?? "")
}

/// The PDF's own text, then the lines read from the picture that it doesn't already have.
func mergedText(_ own: String, _ read: String) -> String {
    let squeeze = { (text: Substring) in text.filter { !$0.isWhitespace } }
    let known = squeeze(own[...])
    let extra = read.split(separator: "\n").filter { line in
        let squeezed = squeeze(line)
        return !squeezed.isEmpty && !known.contains(squeezed)
    }
    return ([own] + extra.map(String.init)).filter { !$0.isEmpty }.joined(separator: "\n")
}

/// Text Vision reads in a picture, Korean and English, one line per line found.
func recognize(_ image: CGImage) throws -> String {
    try textLines(in: image).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
}

private func textLines(in image: CGImage) throws -> [VNRecognizedTextObservation] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["ko-KR", "en-US"]
    request.usesLanguageCorrection = true
    try VNImageRequestHandler(cgImage: image).perform([request])
    return request.results ?? []
}

/// Where `query` is on a page drawn with its handwriting (see `recognizedText`): rectangles in fractions of the
/// page's width, from its top-left, the way the handwriting layer lays the page out.
func locate(_ query: String, fileAt url: URL?, pdf: Bool, page index: Int, ink: InkDocument?) -> [CGRect] {
    var document: PDFDocument?
    var background: NSImage?
    if let url, pdf {
        document = PDFDocument(url: url)
        background = document?.page(at: index)?.thumbnail(of: NSSize(width: 2200, height: 2200), for: .mediaBox)
    } else if let url {
        background = NSImage(contentsOf: url)
    }
    let width = ink?.width ?? 1000
    let pageHeight = background.map { width * $0.size.height / max($0.size.width, 1) } ?? ink?.height ?? width * 1.294
    let bottom = max(pageHeight, ink?.strokes.flatMap(\.points).map(\.y).max() ?? 0)
    let corners = [InkPoint(x: 0, y: 0), InkPoint(x: width, y: 0), InkPoint(x: width, y: bottom), InkPoint(x: 0, y: bottom)]
    let paper = ink ?? InkDocument(width: width, height: pageHeight)
    guard let picture = withExtendedLifetime(document, { lassoPicture(corners, ink: paper, page: background, pageHeight: pageHeight) })
    else { return [] }
    // The picture has a 16-unit border all round (see `lassoPicture`).
    let margin = 16.0, drawnWidth = width + 2 * margin, drawnHeight = bottom + 2 * margin
    var boxes: [CGRect] = []
    for line in (try? textLines(in: picture)) ?? [] {
        guard let candidate = line.topCandidates(1).first else { continue }
        let text = candidate.string
        var from = text.startIndex
        while let range = text.range(of: query, options: [.caseInsensitive], range: from..<text.endIndex) {
            if let box = try? candidate.boundingBox(for: range)?.boundingBox {
                // Vision measures from the bottom-left, as fractions of the picture.
                boxes.append(CGRect(x: (box.minX * drawnWidth - margin) / width,
                                    y: ((1 - box.maxY) * drawnHeight - margin) / width,
                                    width: box.width * drawnWidth / width,
                                    height: box.height * drawnHeight / width))
            }
            from = range.upperBound
        }
    }
    return boxes
}

func coreError(_ message: String) -> NSError {
    NSError(domain: "Lapal", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

private func storageUsage() -> Int64 {
    let root = URL(fileURLWithPath: lapalDirectory, isDirectory: true)
    guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { return 0 }
    var total: Int64 = 0
    for case let url as URL in files {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true else { continue }
        total += Int64(values.fileSize ?? 0)
    }
    return total
}

private struct SidebarNoteDrag: Codable, Transferable {
    let ids: [Int64]

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "com.lapal.mac.sidebar-notes", conformingTo: .data))
    }
}

struct RootView: View {
    @AppStorage("showingAgent") private var agentVisible = false
    @State private var columns: NavigationSplitViewVisibility = .automatic
    @State private var compactWindow = false
    @State private var restoreSidebar = false

    private var needsRoomForChat: Bool {
        guard case .note = library.selection else { return false }
        return compactWindow && agentVisible
    }
    @StateObject private var library = NoteLibrary()
    @EnvironmentObject private var recording: RecordingController
    @State private var confirmingDelete: NoteSummary?
    @State private var quickOpen = false
    @State private var showingTurtleneck = false
    @State private var selectedRows: Set<SidebarItem> = []
    @Environment(\.undoManager) private var undoManager
    @Environment(\.openWindow) private var openWindow

    private var sidebarSelection: Binding<Set<SidebarItem>> {
        Binding {
            guard let open = library.selection else { return [] }
            return selectedRows.contains(open) ? selectedRows : [open]
        } set: { rows in
            let notes = rows.filter { if case .note = $0 { return true }; return false }
            if !notes.isEmpty {
                selectedRows = notes
                if let open = library.selection, notes.contains(open) { return }
                library.selection = library.notes.lazy.map { SidebarItem.note($0.id) }.first { notes.contains($0) }
            } else {
                selectedRows = rows
                library.selection = rows.first
            }
        }
    }

    private var selectedNoteIDs: Set<Int64> {
        Set(sidebarSelection.wrappedValue.compactMap { item in
            if case .note(let id) = item { return id }
            return nil
        })
    }

    private func topSelectedNotes(_ ids: Set<Int64>) -> [Int64] {
        library.notes.filter { note in
            note.deleted_at == nil && ids.contains(note.id) && !library.path(to: note.id).contains { ids.contains($0.id) }
        }.map(\.id)
    }

    private func actionNotes(_ id: Int64) -> [Int64] {
        let selected = selectedNoteIDs
        return selected.contains(id) ? topSelectedNotes(selected) : [id]
    }

    private func trashSelectedNotes() -> Bool {
        let ids = topSelectedNotes(selectedNoteIDs)
        guard !ids.isEmpty else { return false }
        Task { await library.trashSelection(ids, undoManager: undoManager) }
        return true
    }

    private func dropNotes(_ items: [SidebarNoteDrag], into id: Int64) -> Bool {
        guard items.count == 1, let dragged = items.first else { return false }
        let ids = topSelectedNotes(Set(dragged.ids))
        guard library.canMove(ids, into: id) else { return false }
        Task { await library.move(ids, into: id) }
        return true
    }

    /// What a note's ⋯ button and right-click offer in the sidebar.
    @ViewBuilder private func noteActions(_ id: Int64) -> some View {
        let targets = actionNotes(id)
        let favorite = library.favorites.contains(id)
        Button(favorite ? "Remove from Favorites" : "Add to Favorites", systemImage: favorite ? "star.slash" : "star") {
            library.toggleFavorite(id)
        }
        Button("Add Note Inside", systemImage: "plus") { addNote(inside: id) }
        Button("Open in New Tab", systemImage: "plus.square.on.square") { WindowPlacement.asTab(); openWindow(id: "note", value: id) }
        Button("Open in New Window", systemImage: "macwindow.badge.plus") { openWindow(id: "note", value: id) }
        RepositoryActions(id: id)
        Button("Export as PDF…", systemImage: "square.and.arrow.up") { Task { await library.exportNotePDF(id) } }
        Button("Export as HTML…", systemImage: "globe") { Task { await library.exportNoteHTML(id) } }
        Menu("Move to") {
            Button("Top level") { Task { await library.move(targets, into: nil) } }
                .disabled(!library.canMove(targets, into: nil))
            Divider()
            ForEach(library.moveTargets(for: targets), id: \.id) { target in
                Button(String(repeating: "    ", count: target.depth) + target.title) {
                    Task { await library.move(targets, into: target.id) }
                }
                .disabled(!library.canMove(targets, into: target.id))
            }
        }
        Divider()
        Button("Move to Recently Deleted", systemImage: "trash") {
            Task { await library.trashSelection(targets, undoManager: undoManager) }
        }
    }

    private func addNote(inside parent: Int64) {
        Task { if let child = await library.create(parent: parent) { library.selection = .note(child) } }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            List(selection: sidebarSelection) {
                if library.search.isEmpty, !library.favoriteNotes.isEmpty {
                    Section("Favorites") {
                        ForEach(library.favoriteNotes) { note in
                            NoteRow(title: note.title, icon: "star", addInside: { addNote(inside: note.id) }) { noteActions(note.id) }
                                .tag(SidebarItem.note(note.id))
                                .draggable(SidebarNoteDrag(ids: actionNotes(note.id)))
                                .dropDestination(for: SidebarNoteDrag.self) { items, _ in dropNotes(items, into: note.id) }
                        }
                    }
                }
                Section("Notes") {
                    Button {
                        Task { if let id = await library.create() { library.selection = .note(id) } }
                    } label: { Label("New note", systemImage: "square.and.pencil") }
                    .buttonStyle(.borderless)
                    Button { showingTurtleneck = true } label: { Label("TLS Files & Exams", systemImage: "graduationcap") }
                    .buttonStyle(.borderless)
                    .help("Make notes from TLS course files and open Turtleneck exams")
                    NewRepositoryMenu()
                    OutlineGroup(library.roots, children: \.children) { node in
                        NoteRow(title: node.title, icon: library.repositories[node.id] != nil ? "books.vertical.fill" : "doc.text", addInside: { addNote(inside: node.id) }) { noteActions(node.id) }
                            .tag(SidebarItem.note(node.id))
                            .draggable(SidebarNoteDrag(ids: actionNotes(node.id)))
                            .dropDestination(for: SidebarNoteDrag.self) { items, _ in dropNotes(items, into: node.id) }
                    }
                }
                if !library.deleted.isEmpty {
                    Section("Recently Deleted") {
                        ForEach(library.deleted) { note in
                            HStack {
                                Label(note.title, systemImage: "trash").foregroundStyle(.secondary)
                                Spacer()
                                Button("Restore", systemImage: "arrow.uturn.backward") { Task { await library.restore(note.id) } }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.borderless)
                                    .help("Restore “\(note.title)”")
                            }
                            .contextMenu {
                                Button("Restore") { Task { await library.restore(note.id) } }
                                Button("Delete Permanently…", role: .destructive) { confirmingDelete = note }
                            }
                        }
                    }
                }
                Label("TLS", systemImage: "building.columns")
                    .tag(SidebarItem.tls)
                Label("Calendar", systemImage: "calendar")
                    .tag(SidebarItem.calendar)
                Button { BrowserHub.shared.open("", asTab: true) } label: {
                    Label(BrowserHub.shared.tabs.isEmpty ? String(localized: "Browser") : String(localized: "Browser (\(BrowserHub.shared.tabs.count))"),
                          systemImage: "safari")
                }
                .buttonStyle(.plain)
                .help("Open a browser tab in Lapal (⌘T). Pages can be added to notes.")
                Label(recording.isRecording ? "Recording…" : "Recordings & devices",
                      systemImage: recording.isRecording ? "record.circle.fill" : "waveform")
                    .tag(SidebarItem.devices)
            }
            .searchable(text: $library.search, placement: .sidebar, prompt: "Search notes")
            .task(id: library.search) {
                try? await Task.sleep(for: .milliseconds(250))
                if !Task.isCancelled { await library.searchText() }
            }
            .background {
                HiddenShortcut("n", modifiers: .command) {
                    Task { if let id = await library.create() { library.selection = .note(id) } }
                }
                HiddenShortcut("p", modifiers: .command) { quickOpen = true }
                HiddenShortcut("f", modifiers: .command) { quickOpen = true }
            }
            .onChange(of: library.selection) { _, open in
                if let open, selectedRows.contains(open) { return }
                selectedRows = open.map { [$0] } ?? []
            }
            .onDeleteCommand { _ = trashSelectedNotes() }
            // ⌘⌫ / ⌦ too, Finder-style, while the sidebar has the focus.
            .background(DeleteKeyMonitor { responder, plain in
                guard !plain, responder is NSTableView else { return false }
                return trashSelectedNotes()
            })
            .sheet(isPresented: $quickOpen) { QuickOpen().environmentObject(library).environmentObject(recording) }
            .sheet(isPresented: $showingTurtleneck) { TurtleneckSheet(target: nil).environmentObject(library) }
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    AgentUsageFooter(noteID: { if case .note(let id) = library.selection { return id } else { return nil } }())
                    if recording.transcriptionsLeft > 0 {
                        Label("Transcribing recordings… \(recording.transcriptionsLeft) queued", systemImage: "waveform")
                            .symbolEffect(.pulse, options: .repeating)
                        if let current = recording.transcriptionCurrent,
                           let session = recording.sessions.first(where: { $0.id == current }) {
                            Text("Current: \(session.startedAt.formatted(date: .abbreviated, time: .shortened)) · partial results update here")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        DisclosureGroup("Work queue") {
                            ForEach(recording.transcriptionQueue, id: \.self) { id in
                                let session = recording.sessions.first(where: { $0.id == id })
                                Label(session?.startedAt.formatted(date: .abbreviated, time: .shortened) ?? id.uuidString,
                                      systemImage: id == recording.transcriptionCurrent ? "arrowtriangle.right.fill" : "clock")
                                    .font(.caption2)
                            }
                        }
                    }
                    Text("On this Mac · \(ByteCountFormatter.string(fromByteCount: library.storageBytes, countStyle: .file))")
                }
                .font(.caption).foregroundStyle(.secondary).padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
        } detail: {
            switch library.selection {
            case .note(let id):
                NoteView(noteID: id, title: library.title(of: id) ?? "").id(id)
            case .devices:
                DevicesView()
            case .calendar:
                AssignmentCalendar()
            case .tls:
                TLSHub()
            case nil:
                Text(library.notes.isEmpty ? "Create your first note" : "Select a note").foregroundStyle(.secondary)
            }
        }
        .frame(minWidth: 760, minHeight: 560)
        .onGeometryChange(for: Bool.self, of: { $0.size.width < 1040 }) {
            compactWindow = $0
        }
        .onChange(of: needsRoomForChat, initial: true) { _, narrow in
            if narrow && columns != .detailOnly {
                restoreSidebar = true
                columns = .detailOnly
            } else if !narrow && restoreSidebar {
                restoreSidebar = false
                columns = .all
            }
        }
        .onChange(of: columns) { _, value in
            // Respect the sidebar button even when the window only fits one side panel.
            if value == .all && needsRoomForChat {
                restoreSidebar = false
                agentVisible = false
            }
        }
        .alert("Delete “\(confirmingDelete?.title ?? "")” permanently?",
               isPresented: Binding(get: { confirmingDelete != nil }, set: { if !$0 { confirmingDelete = nil } }),
               presenting: confirmingDelete) { note in
            Button("Delete Permanently", role: .destructive) { Task { await library.deletePermanently(note.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The note and the notes inside it, with their pages, PDFs, text and handwriting, are deleted for good. This can't be undone. Their recordings stay in Recordings & devices.")
        }
        .environmentObject(library)
        .task { await library.followAssistantEdits() }
        .task { await recording.followAssistantCommands() }
        .task { await ExamServer.followNewExams() }
        .task { StudyPreparation.shared.start() }
        .task { await BackupManager.shared.followDaily(recording: recording) }
        .task { await AppUpdater.shared.offerAtLaunch { openWindow(id: "update") } }
        .task {
            BrowserHub.shared.openWindow = openWindow
            await BrowserHub.shared.followAssistantCommands()
        }
        .onChange(of: library.assistantEdits) { if library.assistantEdits.recordings { recording.refreshSessions() } }
        .task {
            await library.reload()
            recording.transcribePending()
            // Only once the window is up: a helper started while the app is still launching can be handed the
            // launch's "open a window" event (it runs as the same app), leaving the app with no window.
            try? await Task.sleep(for: .seconds(5))
            Thread.detachNewThread { warmUpRecognizer() }
        }
        .task { await DevSnapshot.runIfAsked { library.selection = $0 } }
        .onReceive(NotificationCenter.default.publisher(for: .lapalGo)) { notice in
            switch notice.object as? String {
            case "calendar": library.selection = .calendar
            case "tls": library.selection = .tls
            case "devices": library.selection = .devices
            case let place? where place.hasPrefix("note:"):
                if let id = Int64(place.dropFirst(5)) { Task { await library.reload(); library.selection = .note(id) } }
            case "newNote": Task { if let id = await library.create() { library.selection = .note(id) } }
            case "record":
                if recording.isRecording { recording.stop() }
                else {
                    let note: Int64? = if case .note(let id) = library.selection { id } else { nil }
                    Task { await recording.start(noteID: note) }
                }
            default: break
            }
        }
        // Notes inside notes show as cards in them (core `cards::sync`); checked once at start.
        .task { _ = try? await core(["notes-sync-cards"]); await library.reload() }
        .task { await DailyReport.follow { library.selection = .calendar } }
        .task {
            // Catch up once: pages that came in without their text (from an AI, or before this was done) get it read.
            try? await Task.sleep(for: .seconds(45))
            for note in library.notes where note.deleted_at == nil { await library.recognizeText(in: note.id) }
        }
        .task {
            // Deadlines in new TLS notices and freshly transcribed lectures reach the calendar without opening it.
            try? await Task.sleep(for: .seconds(30))
            while !Task.isCancelled {
                _ = try? await core(["calendar-scan"])
                try? await Task.sleep(for: .seconds(3 * 3600))
            }
        }
    }
}

/// A sidebar note, with a ⋯ menu and a + (add a note inside) that show while the pointer is over it, as in Notion.
private struct NoteRow<Actions: View>: View {
    let title: String
    let icon: String
    let addInside: () -> Void
    @ViewBuilder let actions: () -> Actions
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 2) {
            Label(title, systemImage: icon).lineLimit(1)
            Spacer(minLength: 0)
            if hovering {
                Menu { actions() } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Favorite, move or delete")
                Button(action: addInside) { Image(systemName: "plus") }
                    .buttonStyle(.borderless)
                    .help("Add a note inside")
            }
        }
        .foregroundStyle(.primary)
        .onHover { hovering = $0 }
        .contextMenu { actions() }
    }
}

/// ⌘P: find a note by its title or text, or a line said in a recording, and open it there. With nothing typed,
/// recently opened notes come first.
struct QuickOpen: View {
    @EnvironmentObject private var library: NoteLibrary
    @EnvironmentObject private var recording: RecordingController
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var textMatches: [Int64: [Int64]] = [:]
    @State private var highlighted = 0

    private enum Hit: Identifiable {
        case note(NoteSummary)
        case spoken(RecordingInfo, TranscriptSegment)
        var id: String {
            switch self {
            case .note(let note): "note-\(note.id)"
            case .spoken(_, let line): "line-\(line.id)"
            }
        }
    }

    private var typed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var hits: [Hit] {
        let live = library.notes.filter { $0.deleted_at == nil }
        if typed.isEmpty {
            let recent = library.recent.compactMap { id in live.first { $0.id == id } }
            return (recent + live.filter { !library.recent.contains($0.id) }).prefix(50).map(Hit.note)
        }
        let titled = live.filter { $0.title.localizedCaseInsensitiveContains(typed) }
        let notes = titled + live.filter { textMatches[$0.id] != nil && !titled.map(\.id).contains($0.id) }
        var spoken: [Hit] = []
        if typed.count >= 2 {
            search: for session in recording.sessions {
                for line in session.transcript where line.text.localizedCaseInsensitiveContains(typed) {
                    spoken.append(.spoken(session, line))
                    if spoken.count == 30 { break search }
                }
            }
        }
        return notes.prefix(50).map(Hit.note) + spoken
    }

    var body: some View {
        let hits = hits
        let firstSpoken = hits.firstIndex { if case .spoken = $0 { true } else { false } }
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search notes and recordings", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .onSubmit { if hits.indices.contains(highlighted) { open(hits[highlighted]) } else { dismiss() } }
                    .onKeyPress(.downArrow) { highlighted = min(highlighted + 1, hits.count - 1); return .handled }
                    .onKeyPress(.upArrow) { highlighted = max(highlighted - 1, 0); return .handled }
            }
            .padding(14)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if firstSpoken != 0 {
                            header(query.isEmpty ? "Recent" : hits.isEmpty ? "Nothing found" : "Notes")
                        }
                        ForEach(Array(hits.enumerated()), id: \.element.id) { index, hit in
                            if index == firstSpoken { header("Said in recordings") }
                            Button { open(hit) } label: {
                                row(hit)
                                    .padding(.horizontal, 8).padding(.vertical, 6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(index == highlighted ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .onHover { if $0 { highlighted = index } }
                            .id(index)
                        }
                    }
                    .padding(6)
                }
                .onChange(of: highlighted) { proxy.scrollTo(highlighted) }
            }
        }
        .frame(width: 600, height: 440)
        .background { HiddenShortcut(.escape, modifiers: []) { dismiss() } }
        .onChange(of: query) { highlighted = 0 }
        .task(id: query) {
            guard !typed.isEmpty else { textMatches = [:]; return }
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let found = await pagesMatching(typed)
            if !Task.isCancelled { textMatches = found }
        }
    }

    private func header(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 4)
    }

    @ViewBuilder private func row(_ hit: Hit) -> some View {
        switch hit {
        case .note(let note):
            HStack {
                Image(systemName: "doc.text").foregroundStyle(.secondary)
                Text(note.title).lineLimit(1)
                Spacer()
                if let found = textMatches[note.id], found.count > 1 {
                    Text("\(found.count) pages").font(.caption).foregroundStyle(.secondary)
                }
                Text(library.path(to: note.id).map(\.title).joined(separator: " / "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        case .spoken(let session, let line):
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: "waveform").foregroundStyle(.secondary)
                Text(line.text).lineLimit(2)
                Spacer()
                Text(verbatim: [session.noteID.flatMap(library.title(of:)), clock(line.start)].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            }
        }
    }

    private func open(_ hit: Hit) {
        switch hit {
        case .note(let note):
            library.selection = .note(note.id)
            // Found in its text: go to the first page with it, and let ⌘G step through the rest.
            if let pages = textMatches[note.id], let first = pages.first {
                library.reveal = PageTarget(note: note.id, page: first, matches: pages, query: typed)
            }
        case .spoken(let session, let line):
            if let note = session.noteID { library.selection = .note(note) }
            _ = recording.jump(toClock: session.startedAt.timeIntervalSince1970 + line.start, noteID: session.noteID, lead: 1)
        }
        dismiss()
    }
}

/// A key shortcut with no visible control (the segmented tool picker and the like can't carry one themselves).
struct HiddenShortcut: View {
    let key: KeyEquivalent
    let modifiers: EventModifiers
    let action: () -> Void

    init(_ key: KeyEquivalent, modifiers: EventModifiers, action: @escaping () -> Void) {
        self.key = key; self.modifiers = modifiers; self.action = action
    }

    var body: some View {
        Button(action: action) { EmptyView() }
            .keyboardShortcut(key, modifiers: modifiers)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
    }
}
