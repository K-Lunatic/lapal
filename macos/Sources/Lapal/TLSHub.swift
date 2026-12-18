import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

/// How a lecture is kept. A streamed lecture comes in as a transcript (the default) or audio; a video file can stay video.
enum LectureKeep: String, CaseIterable {
    case transcript, audio, video

    var label: String {
        switch self {
        case .transcript: String(localized: "Transcript only (smallest)")
        case .audio: String(localized: "Audio only")
        case .video: String(localized: "Video")
        }
    }
}

/// TLS in one place: per course, notices, files, lecture videos and assignments together, newest first. Files become
/// notes (inside the course's repository when there is one); watched lectures come in as a transcript or audio, lecture video files as video.
struct TLSHub: View {
    @EnvironmentObject private var library: NoteLibrary
    @EnvironmentObject private var recording: RecordingController
    @State private var feed: TLSFeed?
    @State private var course: String = ""
    @State private var kind: Kind = .all
    @State private var problem: String?
    @ObservedObject private var store = TLSStore.shared
    @ObservedObject private var importer = TLSImporter.shared
    private var working: String? { importer.working }
    @State private var expanded: Set<String> = []
    /// Ticked files (by file id), the row a Shift-click extends from, and restricted files waiting for approval.
    @State private var picked: Set<String> = []
    @State private var anchor: String?
    @State private var approving: [TLSFeed.File] = []
    @State private var approvingReady: [TLSFeed.File] = []
    @AppStorage("lectureKeep") private var keepDefault = LectureKeep.transcript.rawValue
    private var lectureKeep: LectureKeep { LectureKeep(rawValue: keepDefault) ?? .transcript }

    enum Kind: String, CaseIterable { case all, notices, files, lectures, assignments }
    /// Files by where they are: on this Mac, or only listed on TLS.
    enum Place: String { case any, local, remote }
    @State private var place: Place = .any
    @State private var syncing = false

    private struct Entry: Identifiable {
        let id: String
        let kind: Kind
        let courseId: String
        let title: String
        let date: Date?
        let detail: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(16)
            Divider()
            if let feed {
                List(entries(feed)) { entry in row(entry, feed: feed) }
                    .listStyle(.inset)
                    .safeAreaInset(edge: .bottom, spacing: 0) { basket(feed) }
            } else if let problem {
                Text(problem).foregroundStyle(.red).padding()
                Spacer()
            } else {
                ProgressView("Loading TLS…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await load() }
        .onReceive(store.$problem) { problem = $0 }
        .onReceive(store.$feed) { value in
            if value == nil {
                course = ""; expanded = []; picked = []; anchor = nil; approving = []
            }
            feed = value
        }
        .sheet(isPresented: Binding(get: { !approving.isEmpty }, set: { if !$0 { approving = [] } })) {
            TLSBatchApproval(files: approving, ready: approvingReady.count) { approved, refused in
                let ready = approvingReady
                approving = []
                guard let approved else { return }
                picked.subtract((ready + approved).map(\.id))
                Task { await take(ready + approved, refused: refused) }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("TLS").font(.title.weight(.black))
                Picker("Course", selection: $course) {
                    Text("All Courses").tag("")
                    ForEach(feed?.courses ?? [], id: \.id) { Text($0.name).tag($0.id) }
                }
                .labelsHidden().fixedSize()
                Spacer()
                if let working {
                    ProgressView().controlSize(.small)
                    Text(working).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if syncing { ProgressView().controlSize(.small); Text("Checking TLS…").font(.caption).foregroundStyle(.secondary) }
                Menu {
                    Button("Check Again (every course)") { Task { await sync(force: true) } }
                    Divider()
                    Button("Reconnect TLS Account…") { Task { await reconnect() } }
                } label: {
                    Label("Sync TLS", systemImage: "arrow.triangle.2.circlepath")
                } primaryAction: {
                    Task { await sync(force: false) }
                }
                .fixedSize()
                .disabled(syncing)
                .help("Refresh courses, notices, lectures and the file list from TLS. Files are not downloaded.")
            }
            Picker("Kind", selection: $kind) {
                Text("Everything").tag(Kind.all)
                Text("Notices").tag(Kind.notices)
                Text("Files").tag(Kind.files)
                Text("Lectures").tag(Kind.lectures)
                Text("Assignments").tag(Kind.assignments)
            }
            .pickerStyle(.segmented).labelsHidden()
            if kind == .files || kind == .lectures {
                Picker("Where", selection: $place) {
                    Text("All").tag(Place.any)
                    Label("On this Mac", systemImage: "internaldrive").tag(Place.local)
                    Label("Only on TLS", systemImage: "icloud.and.arrow.down").tag(Place.remote)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if let problem, feed != nil {
                Text(problem).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    private func entries(_ feed: TLSFeed) -> [Entry] {
        var all: [Entry] = []
        if kind == .all || kind == .notices {
            all += feed.notices.map { Entry(id: $0.id, kind: .notices, courseId: $0.courseId ?? "", title: $0.title, date: parse($0.publishedAt), detail: $0.content ?? "") }
        }
        if kind == .all || kind == .files {
            all += feed.files.map { Entry(id: $0.id, kind: .files, courseId: $0.courseId, title: $0.title, date: nil, detail: $0.extension.uppercased()) }
        }
        if kind == .all || kind == .lectures {
            all += feed.lectures.map { Entry(id: $0.id, kind: .lectures, courseId: $0.courseId, title: $0.title, date: parse($0.availableUntil), detail: "") }
        }
        if kind == .all || kind == .assignments {
            let ids = Dictionary(feed.courses.map { ($0.name, $0.id) }, uniquingKeysWith: { a, _ in a })
            all += feed.assignments.map { Entry(id: $0.id, kind: .assignments, courseId: ids[$0.course] ?? "", title: $0.title, date: parse($0.dueAt), detail: $0.status ?? "") }
        }
        if place != .any, kind == .files || kind == .lectures {
            all = all.filter { entry in
                guard let file = downloadable(entry, feed: feed) else { return false }
                return file.isLocal == (place == .local)
            }
        }
        return all.filter { course.isEmpty || $0.courseId == course }
            .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }

    @ViewBuilder private func row(_ entry: Entry, feed: TLSFeed) -> some View {
        let courseName = feed.courses.first { $0.id == entry.courseId }?.name ?? ""
        HStack(alignment: .top, spacing: 10) {
            if let file = downloadable(entry, feed: feed) {
                Button { tick(entry, feed: feed) } label: {
                    Image(systemName: picked.contains(file.id) ? "checkmark.square.fill" : "square")
                        .foregroundStyle(picked.contains(file.id) ? Color.ink : .secondary)
                }
                .buttonStyle(.plain)
                .help("Shift-click to select a range")
                .accessibilityLabel(Text("Select \(entry.title)"))
            } else {
                Image(systemName: "square").hidden()
            }
            Image(systemName: icon(entry.kind)).foregroundStyle(color(entry.kind)).frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title).font(.callout.weight(.semibold))
                HStack(spacing: 6) {
                    if course.isEmpty { Text(courseName).foregroundStyle(.secondary) }
                    if let date = entry.date { Text(date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary) }
                    extra(entry, feed: feed)
                }
                .font(.caption)
                if entry.kind == .notices, !entry.detail.isEmpty {
                    Text(entry.detail).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(expanded.contains(entry.id) ? nil : 2)
                        .textSelection(.enabled)
                        .onTapGesture { if expanded.contains(entry.id) { expanded.remove(entry.id) } else { expanded.insert(entry.id) } }
                }
            }
            Spacer()
            actions(entry, feed: feed)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private func extra(_ entry: Entry, feed: TLSFeed) -> some View {
        switch entry.kind {
        case .lectures:
            if let lecture = feed.lectures.first(where: { $0.id == entry.id }) {
                let minutes = Int(lecture.durationSeconds ?? 0) / 60
                if minutes > 0 { Text("\(minutes) min") }
                if lecture.attendanceRequired == false { Text("Not counted for attendance") }
                if let video = feed.video(for: lecture) { whereabouts(video) }
                Text(lecture.completed == true ? String(localized: "Watched") : String(localized: "Watched \(Int(lecture.watchProgress ?? 0))%"))
                    .foregroundStyle(lecture.completed == true ? .green : .orange)
            }
        case .assignments:
            Text(entry.detail == "SUBMITTED" ? String(localized: "Submitted") : entry.detail == "NOT_SUBMITTED" ? String(localized: "Not submitted") : String(localized: "Unknown"))
                .foregroundStyle(entry.detail == "SUBMITTED" ? .green : entry.detail == "NOT_SUBMITTED" ? .red : .gray)
        case .files:
            let file = feed.files.first { $0.id == entry.id }
            if entry.detail != "UNKNOWN" { Text(entry.detail) }
            if file?.status == "APPROVED_COPY" { Text("Restricted · approved copy").foregroundStyle(.orange) }
            if file?.status == "PROHIBITED" { Text("Download not allowed").foregroundStyle(.red) }
            if let file { whereabouts(file) }
        default:
            EmptyView()
        }
    }

    @ViewBuilder private func actions(_ entry: Entry, feed: TLSFeed) -> some View {
        switch entry.kind {
        case .files:
            if let file = feed.files.first(where: { $0.id == entry.id }) {
                if file.status == "PROHIBITED" {
                    access(.file(file))
                } else if file.isVideo {
                    Menu("Import video") {
                        ForEach(LectureKeep.allCases, id: \.self) { keep in
                            Button(keep.label) { Task { await bring(.file(file), course: entry.courseId, keep: keep) } }
                        }
                    }.disabled(working != nil)
                } else {
                    Button("Make Note") { Task { await bring(.file(file), course: entry.courseId) } }.disabled(working != nil)
                }
            }
        case .lectures:
            if let lecture = feed.lectures.first(where: { $0.id == entry.id }) {
                if let video = feed.video(for: lecture) {
                    Button("Import video") { Task { await bring(.file(video), course: lecture.courseId, keep: .video) } }.disabled(working != nil)
                } else {
                    Menu {
                        ForEach(LectureKeep.allCases, id: \.self) { keep in
                            Button(keep.label) { Task { keepDefault = keep.rawValue; await bring(.lecture(lecture), course: lecture.courseId, keep: keep) } }
                        }
                    } label: {
                        Text("Keep as \(lectureKeep.label)")
                    } primaryAction: {
                        Task { await bring(.lecture(lecture), course: lecture.courseId, keep: lectureKeep) }
                    }
                    .fixedSize()
                    .disabled(working != nil)
                }
            }
        default:
            EmptyView()
        }
    }

    /// Whether the file is here already or would be downloaded: what the student weighs before taking it.
    @ViewBuilder private func whereabouts(_ file: TLSFeed.File) -> some View {
        if file.isLocal {
            Label("On this Mac", systemImage: "internaldrive.fill").foregroundStyle(.green)
        } else if file.status != "PROHIBITED" {
            Label("Only on TLS · downloads", systemImage: "icloud.and.arrow.down").foregroundStyle(.secondary)
        }
    }

    private func sync(force: Bool) async {
        syncing = true
        defer { syncing = false }
        do {
            _ = try await core(["turtleneck-sync"] + (force ? ["--force"] : []))
            _ = try? await core(["calendar-scan"])
            await store.load(again: true)
            problem = store.problem
        } catch {
            problem = String(localized: "TLS check failed: \(error.localizedDescription). If the login expired, use Reconnect TLS Account.")
        }
    }

    /// Turtleneck opens its own login form in the browser; the password never passes through Lapal.
    private func reconnect() async {
        do {
            _ = try await core(["turtleneck-connect"])
            problem = String(localized: "Turtleneck opened its TLS login form in your browser. After signing in there, choose Sync TLS.")
        } catch { problem = error.localizedDescription }
    }

    /// The file a row downloads: a course file, or the video file a lecture links to. Streamed lectures are left out:
    /// Turtleneck takes those one at a time, never in a batch.
    private func downloadable(_ entry: Entry, feed: TLSFeed) -> TLSFeed.File? {
        switch entry.kind {
        case .files: feed.files.first { $0.id == entry.id }
        case .lectures: feed.lectures.first { $0.id == entry.id }.flatMap(feed.video(for:))
        default: nil
        }
    }

    private func tick(_ entry: Entry, feed: TLSFeed) {
        guard let file = downloadable(entry, feed: feed) else { return }
        let rows = entries(feed)
        if NSEvent.modifierFlags.contains(.shift), let anchor,
           let a = rows.firstIndex(where: { $0.id == anchor }), let b = rows.firstIndex(where: { $0.id == entry.id }) {
            let on = !picked.contains(file.id)
            for row in rows[min(a, b)...max(a, b)] {
                guard let id = downloadable(row, feed: feed)?.id else { continue }
                if on { picked.insert(id) } else { picked.remove(id) }
            }
        } else if picked.contains(file.id) {
            picked.remove(file.id)
        } else {
            picked.insert(file.id)
        }
        anchor = entry.id
    }

    /// The bar under the list: select everything shown (a whole course when one is chosen) and download the ticked files.
    @ViewBuilder private func basket(_ feed: TLSFeed) -> some View {
        let shown = entries(feed).compactMap { downloadable($0, feed: feed)?.id }
        if !shown.isEmpty {
            let chosen = feed.files.filter { picked.contains($0.id) }
            let restricted = chosen.filter { $0.status == "PROHIBITED" }.count
            HStack(spacing: 10) {
                Button(Set(shown).isSubset(of: picked) ? "Deselect All" : "Select All") {
                    if Set(shown).isSubset(of: picked) { picked.subtract(shown) } else { picked.formUnion(shown) }
                }
                if !chosen.isEmpty {
                    let here = chosen.filter(\.isLocal).count
                    Text("\(chosen.count) selected").foregroundStyle(.secondary)
                    if here > 0 { Label("\(here) on this Mac", systemImage: "internaldrive").foregroundStyle(.green) }
                    if chosen.count - here - restricted > 0 { Label("\(chosen.count - here - restricted) to download", systemImage: "icloud.and.arrow.down").foregroundStyle(.secondary) }
                    if restricted > 0 { Label("\(restricted) need approval", systemImage: "lock.fill").foregroundStyle(.orange) }
                }
                Spacer()
                Button("Download \(chosen.count)") { download(chosen) }
                    .buttonStyle(.borderedProminent)
                    .disabled(chosen.isEmpty || working != nil)
            }
            .font(.callout)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.bar)
        }
    }

    /// Free files go straight in; download-prohibited ones first go through one approval for all of them.
    private func download(_ chosen: [TLSFeed.File]) {
        let restricted = chosen.filter { $0.status == "PROHIBITED" }
        let ready = chosen.filter { $0.status != "PROHIBITED" }
        if restricted.isEmpty {
            picked.subtract(ready.map(\.id))
            Task { await take(ready, refused: []) }
        } else {
            approvingReady = ready
            approving = restricted
        }
    }

    /// One note per file, in its course's repository, one file at a time.
    private func take(_ files: [TLSFeed.File], refused: [String]) async {
        var failed = refused
        var last: Int64?
        for file in files {
            let repository = library.repositories.values.first { $0.courseId == file.courseId }?.id
            if let note = await importer.newNote(for: .file(file), inside: repository, keep: file.isVideo ? .video : .transcript,
                                                 library: library, recording: recording) {
                last = note
            } else {
                failed.append(file.title + ": " + (importer.problem ?? ""))
            }
        }
        problem = failed.isEmpty ? nil : failed.joined(separator: "\n")
        if let last { library.selection = .note(last) }
    }

    private func access(_ item: TLSItem) -> some View {
        TLSAccess(item: item, receive: { file in
            Task { await bring(.file(file), course: file.courseId, keep: file.isVideo ? .video : .transcript) }
        }) { Text("Approved import…") }.disabled(working != nil)
    }

    private func icon(_ kind: Kind) -> String {
        switch kind {
        case .notices: "megaphone.fill"
        case .files: "doc.fill"
        case .lectures: "play.rectangle.fill"
        case .assignments: "tray.and.arrow.up.fill"
        case .all: "square.stack"
        }
    }

    private func color(_ kind: Kind) -> Color {
        switch kind {
        case .notices: .orange
        case .files: .blue
        case .lectures: .purple
        case .assignments: .green
        case .all: .gray
        }
    }

    private func parse(_ text: String?) -> Date? {
        guard let text else { return nil }
        return CalendarItem.dueParser.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    private func load() async {
        await store.load()
        feed = store.feed
        problem = store.problem
    }

    /// A new note in the course's repository (or at the top level), with the item brought in.
    private func bring(_ item: TLSItem, course: String, keep: LectureKeep = .transcript) async {
        let repository = library.repositories.values.first { $0.courseId == course }?.id
        let note = await importer.newNote(for: item, inside: repository, keep: keep, library: library, recording: recording)
        problem = importer.problem
        if let note { library.selection = .note(note) }
    }
}

/// One thing from TLS that can be brought into a note.
enum TLSItem {
    case notice(TLSFeed.Notice)
    case file(TLSFeed.File)
    case lecture(TLSFeed.Lecture)

    var reference: TLSItemReference {
        switch self {
        case .notice(let notice): .init(kind: .notice, courseID: notice.courseId ?? "", id: notice.id)
        case .file(let file): .init(kind: .file, courseID: file.courseId, id: file.id)
        case .lecture(let lecture): .init(kind: .lecture, courseID: lecture.courseId, id: lecture.id)
        }
    }

    var title: String {
        switch self {
        case .notice(let n): n.title
        case .file(let f): f.title
        case .lecture(let l): l.title
        }
    }

    var unavailable: String? {
        switch self {
        case .file(let file) where file.status == "PROHIBITED":
            String(localized: "TLS does not allow downloading \(file.title).")
        default: nil
        }
    }
}

struct TLSItemReference: Codable, Hashable, Transferable {
    enum Kind: String, Codable { case notice, file, lecture }

    let kind: Kind
    let courseID: String
    let id: String

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "com.lapal.mac.tls-item", conformingTo: .data))
    }
}

/// This term's TLS feed, read once and shared (the hub, every repository's tray).
@MainActor final class TLSStore: ObservableObject {
    static let shared = TLSStore()
    @Published private(set) var feed: TLSFeed?
    @Published private(set) var problem: String?
    private var loading: Task<Void, Never>?

    private var generation = 0

    func accountChanged() async {
        generation += 1
        loading?.cancel()
        loading = nil
        feed = nil
        problem = nil
        await load(again: true)
    }

    func load(again: Bool = false) async {
        if feed != nil, !again { return }
        if let loading { return await loading.value }
        let request = generation
        let task = Task {
            do {
                let value = try JSONDecoder().decode(TLSFeed.self, from: Data(await core(["turtleneck-feed"]).utf8))
                guard request == generation else { return }
                feed = value
                problem = nil
            } catch {
                if request == generation { problem = error.localizedDescription }
            }
        }
        loading = task
        await task.value
        if request == generation { loading = nil }
    }

    func items(in courseID: String) -> [TLSItem] {
        guard let feed else { return [] }
        return feed.notices.filter { $0.courseId == courseID }.map(TLSItem.notice)
            + feed.files.filter { $0.courseId == courseID }.map(TLSItem.file)
            + feed.lectures.filter { $0.courseId == courseID && feed.video(for: $0) == nil }.map(TLSItem.lecture)
    }

    func item(_ reference: TLSItemReference, in courseID: String) -> TLSItem? {
        guard reference.courseID == courseID else { return nil }
        return items(in: courseID).first { $0.reference == reference }
    }
}

/// Brings TLS notices, files and lectures into notes, through Turtleneck (its permission checks, one
/// lecture at a time). `working` says what is under way; `problem` what went wrong.
@MainActor final class TLSImporter: ObservableObject {
    static let shared = TLSImporter()
    @Published var working: String?
    @Published var problem: String?

    /// A new note named for the item, inside `parent` (a repository) when given, with the item in it.
    func newNote(for item: TLSItem, inside parent: Int64?, keep: LectureKeep = .transcript,
                 library: NoteLibrary, recording: RecordingController) async -> Int64? {
        guard begin(item, keep: keep) else { return nil }
        defer { working = nil }
        do {
            let made = try await core(["note-new", item.title] + (parent.map { ["\($0)"] } ?? []))
            guard let note = Int64(made) else { throw coreError(String(localized: "Note could not be created.")) }
            do {
                if case .lecture = item, keep == .audio {
                    _ = try await core(["note-ink-new", "\(note)"])
                }
                await add(item, into: note, keep: keep, library: library, recording: recording)
            } catch {
                problem = error.localizedDescription
            }
            if problem != nil {
                do {
                    let now = Int64(Date().timeIntervalSince1970 * 1000)
                    _ = try await core(["note-mark-deleted", "\(note)", "\(now)"])
                } catch {
                    library.status = error.localizedDescription
                }
            }
            await library.reload()
            return problem == nil ? note : nil
        } catch {
            problem = error.localizedDescription
            return nil
        }
    }

    /// Adds the item at the end of `note`: a notice as text, a file as its pages, a lecture in the chosen format.
    func bring(_ item: TLSItem, into note: Int64, keep: LectureKeep = .transcript,
               library: NoteLibrary, recording: RecordingController) async {
        guard begin(item, keep: keep) else { return }
        defer { working = nil }
        await add(item, into: note, keep: keep, library: library, recording: recording)
        await library.reload()
    }

    private func begin(_ item: TLSItem, keep: LectureKeep) -> Bool {
        guard working == nil else { return false }
        problem = item.unavailable
        guard problem == nil else { return false }
        working = String(localized: "Adding \(item.title)…")
        return true
    }

    private func add(_ item: TLSItem, into note: Int64, keep: LectureKeep,
                     library: NoteLibrary, recording: RecordingController) async {
        switch item {
        case .notice(let notice):
            var blocks: [[String: Any]] = [["text": notice.title, "kind": "heading2"]]
            if let date = notice.publishedAt { blocks.append(["text": String(date.prefix(16)), "kind": "quote"]) }
            blocks += (notice.content ?? "").components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .map { ["text": $0, "kind": "paragraph"] }
            do { _ = try await coreTool("add_blocks", ["note_id": note, "blocks": blocks]) } catch { problem = error.localizedDescription }
        case .file(let file):
            do {
                let path: String
                if let localPath = file.localPath, FileManager.default.fileExists(atPath: localPath) {
                    path = localPath
                } else {
                    struct Fetched: Decodable { let path: String }
                    path = try JSONDecoder().decode(Fetched.self, from: Data(await core(["turtleneck-fetch", file.id]).utf8)).path
                }
                let url = URL(fileURLWithPath: path)
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if file.isVideo {
                    // Importing a video into a note also keeps its sound as a recording (transcribed on this Mac).
                    if keep == .video {
                        if !(await library.importFile(into: note, from: url)) { problem = library.status }
                        return
                    }
                    guard #available(macOS 15, *), let export = AVAssetExportSession(asset: AVURLAsset(url: url), presetName: AVAssetExportPresetAppleM4A)
                    else { throw coreError(String(localized: "Audio extraction is unavailable.")) }
                    let audio = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
                    defer { try? FileManager.default.removeItem(at: audio) }
                    try await export.export(to: audio, as: .m4a)
                    await saveAudio(audio, title: file.title, keep: keep == .video ? .audio : keep, note: note, recording: recording)
                    return
                }
                let imported = await library.importFile(into: note, from: url)
                if !imported { problem = library.status }
            } catch {
                problem = error.localizedDescription
            }
        case .lecture(let lecture):
            await keepLecture(lecture, keep, into: note, library: library, recording: recording)
        }
    }

    /// One lecture through Turtleneck. Video is imported as a media page, while audio and transcript
    /// use the same on-device recording/transcription flow as watched lectures.
    private func keepLecture(_ lecture: TLSFeed.Lecture, _ keep: LectureKeep, into note: Int64,
                             library: NoteLibrary, recording: RecordingController) async {
        working = String(localized: "Downloading \(lecture.title)…")
        struct Saved: Decodable { let localPath: String }
        do {
            let mode = keep == .video ? "video" : "audio"
            let saved = try JSONDecoder().decode(Saved.self, from: Data(await core(["turtleneck-lecture-media", lecture.id, mode]).utf8))
            let url = URL(fileURLWithPath: saved.localPath)
            defer { try? FileManager.default.removeItem(at: url) }
            if keep == .video {
                guard await library.importFile(into: note, from: url) else {
                    problem = library.status
                    return
                }
            } else {
                await saveAudio(url, title: lecture.title, keep: keep, note: note, recording: recording)
            }
        } catch { problem = error.localizedDescription }
    }

    private func saveAudio(_ audio: URL, title: String, keep: LectureKeep, note: Int64, recording: RecordingController) async {
        switch keep {
        case .audio:
            do { try recording.importLectureAudio(audio, noteID: note) } catch { problem = error.localizedDescription }
        case .transcript:
            working = String(localized: "Transcribing \(title) on this Mac…")
            guard #available(macOS 26, *) else {
                problem = String(localized: "Transcription needs macOS 26 or later.")
                return
            }
            do {
                let lines = try await transcribeSpeech([(audio, 0)], locale: Locale(identifier: "ko-KR"))
                var blocks: [[String: Any]] = [["text": String(localized: "Lecture transcript") + " · " + title, "kind": "heading2"]]
                for minute in Dictionary(grouping: lines, by: { Int($0.start / 60) }).sorted(by: { $0.key < $1.key }) {
                    blocks.append(["text": String(format: "[%d:%02d] ", minute.key / 60, minute.key % 60) + minute.value.map(\.text).joined(separator: " "), "kind": "paragraph"])
                }
                _ = try await coreTool("add_blocks", ["note_id": note, "blocks": blocks])
            } catch {
                problem = error.localizedDescription
            }
        case .video:
            break
        }
    }
}
