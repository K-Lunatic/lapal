import AppKit
import SwiftUI
import WebKit

/// Turtleneck exams made from a note. Turtleneck stores, opens and grades them; an assistant makes them over MCP
/// (import_to_turtleneck, then turtleneck_study), in the note's own Turtleneck conversation.
struct ExamsSheet: View {
    let noteID: Int64
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Exams").font(.title2.bold())
            PreparationControls(note: noteID)
            ExamsList(noteID: noteID, done: { dismiss() })
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding()
        .frame(width: 520, height: 440)
    }
}

/// Turtleneck's exams: those made from one note, or with `noteID` nil every saved exam, from any chat.
struct ExamsList: View {
    let noteID: Int64?
    /// Closes the sheet holding the list, when a review hands over to the AI panel.
    var done: () -> Void = {}
    @EnvironmentObject private var library: NoteLibrary
    @State private var exams: [Exam] = []
    @State private var deleted: [DeletedExam] = []
    @State private var problem: String?
    @State private var launcher: ExamLauncher?
    @State private var confirmingDelete: Exam?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let problem {
                Text(problem).foregroundStyle(.secondary)
            } else if exams.isEmpty {
                Text(noteID == nil ? "No exams saved in Turtleneck yet."
                                   : "No exams from this note yet. Ask Claude or Codex: “Make a Turtleneck exam from this note.”")
                    .foregroundStyle(.secondary)
            }
            List(exams) { exam in
                HStack {
                    Image(systemName: exam.status == "finished" ? "checkmark.seal" : "pencil.and.list.clipboard")
                        .foregroundStyle(exam.status == "finished" ? Color.green : Color.accentColor)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(exam.title).lineLimit(2)
                        Text("\(exam.questionCount ?? 0) questions · \(exam.date) · \(exam.statusText)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if noteID == nil, let note = exam.noteId, let title = library.title(of: note) {
                        Button { library.selection = .note(note) } label: { Label(title, systemImage: "doc.text").lineLimit(1) }
                            .buttonStyle(.borderless).font(.caption).help("Open the note this exam was made from")
                    }
                    Button(exam.open.contains("--exam-id") ? "Review" : "Open") { open(exam) }
                        .disabled(launcher == nil)
                    Menu {
                        Button("Practise My Mistakes", systemImage: "arrow.triangle.2.circlepath") { Task { await practise(exam) } }
                            .disabled(exam.noteId == nil)
                        Divider()
                        Button("Delete Exam…", systemImage: "trash", role: .destructive) { confirmingDelete = exam }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                }
                .padding(.vertical, 2)
                .contextMenu {
                    Button("Practise My Mistakes") { Task { await practise(exam) } }.disabled(exam.noteId == nil)
                    Button("Delete Exam…", role: .destructive) { confirmingDelete = exam }
                }
            }
            .frame(minHeight: 160)
            if !deleted.isEmpty {
                DisclosureGroup("Recently Deleted (\(deleted.count))") {
                    ForEach(deleted) { exam in
                        HStack {
                            Text(exam.title).lineLimit(1)
                            Text("\(exam.questionCount ?? 0) questions").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Restore") { Task { await restore(exam) } }
                        }
                    }
                }
                .font(.callout)
            }
        }
        .task { await load() }
        .confirmationDialog("Delete this exam?", isPresented: Binding(get: { confirmingDelete != nil }, set: { if !$0 { confirmingDelete = nil } }),
                            presenting: confirmingDelete) { exam in
            Button("Delete", role: .destructive) { Task { await delete(exam) } }
        } message: { exam in
            Text("“\(exam.title)” and its answers move to Recently Deleted below, where you can restore them.")
        }
    }

    private func delete(_ exam: Exam) async {
        do { _ = try await core(["turtleneck-delete-exam", exam.examId]) } catch { problem = error.localizedDescription }
        await load()
    }

    private func restore(_ exam: DeletedExam) async {
        do { _ = try await core(["turtleneck-restore-exam", exam.examId]) } catch { problem = error.localizedDescription }
        await load()
    }

    /// Hands the exam's wrong answers to the note's AI, which makes a new exam on just those concepts.
    private func practise(_ exam: Exam) async {
        guard let note = exam.noteId else { return }
        do {
            let found = try JSONDecoder().decode(ExamMistakes.self, from: Data(try await core(["turtleneck-exam-mistakes", exam.examId]).utf8))
            guard !found.mistakes.isEmpty else {
                problem = String(localized: "No wrong answers in “\(exam.title)” yet.")
                return
            }
            let list = found.mistakes.enumerated().map { index, m in
                "\(index + 1). [\(m.concept ?? "")] \(m.question ?? "")\n   student: \(m.submitted ?? "–") · answer: \(m.answer ?? "")"
            }.joined(separator: "\n")
            AgentHub.shared.pending[note] = String(localized: """
                Make a Turtleneck review exam for the concepts I got wrong in “\(exam.title)” (exam \(exam.examId)). \
                Write two new questions per concept that test the same idea with different numbers, code or structures, \
                never the same question again. My wrong answers:
                \(list)
                """)
            UserDefaults.standard.set(true, forKey: "showingAgent")
            library.selection = .note(note)
            done()
        } catch {
            problem = error.localizedDescription
        }
    }

    private func load() async {
        if let listing = try? JSONDecoder().decode(DeletedListing.self, from: Data(await core(["turtleneck-deleted-exams"]).utf8)) {
            deleted = listing.exams.filter { noteID == nil || $0.noteId == noteID }
        }
        do {
            let listing = try JSONDecoder().decode(ExamListing.self, from: Data(try await core(["turtleneck-exams", noteID.map(String.init) ?? "all"]).utf8))
            exams = listing.exams
            launcher = listing.launcher
            if launcher == nil { problem = String(localized: "Turtleneck is not installed on this Mac.") }
        } catch {
            problem = error.localizedDescription
        }
    }

    private func open(_ exam: Exam) {
        guard let launcher else { return }
        do { try ExamServer.open(exam, launcher: launcher) } catch { problem = error.localizedDescription }
    }
}

/// Serves an exam with Turtleneck and shows it in the exam window.
@MainActor enum ExamServer {
    /// Opens each exam an AI finishes (the core leaves `notes/mcp-exam-opens/<id>.open` when one is assembled), from
    /// the app's chat or any other assistant, for as long as the app runs. Requests older than ten minutes are
    /// dropped: the app was closed then, and the exam waits under the note's 시험 menu.
    static func followNewExams() async {
        let folder = URL(fileURLWithPath: peerNotesDirectory).appendingPathComponent("notes/mcp-exam-opens", isDirectory: true)
        struct Request: Decodable { let examId: String; let created_ms: Int64 }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { continue }
            for name in names where name.hasSuffix(".open") {
                let file = folder.appendingPathComponent(name)
                let request = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Request.self, from: $0) }
                try? FileManager.default.removeItem(at: file)
                guard let request, Int64(Date().timeIntervalSince1970 * 1000) - request.created_ms < 600_000,
                      let listing = try? JSONDecoder().decode(ExamListing.self, from: Data(await core(["turtleneck-exams", "all"]).utf8)),
                      let launcher = listing.launcher, let exam = listing.exams.first(where: { $0.examId == request.examId }) else { continue }
                try? open(exam, launcher: launcher)
            }
        }
    }

    static func open(_ exam: Exam, launcher: ExamLauncher) throws {
        examServer?.terminate()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launcher.python)
        // --no-open: Turtleneck serves the exam and prints its local address, which opens in a Twill window.
        process.arguments = [launcher.script] + exam.open + ["--no-open"]
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = launcher.pythonPath
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let title = exam.title
        let reader = output.fileHandleForReading
        Task.detached {
            // The first line naming a local address is the exam page. Reading goes on after it, so the server
            // (which keeps printing as answers are submitted) never blocks on a full pipe.
            var shown = false
            for try await line in reader.bytes.lines where !shown {
                guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let address = object["url"] as? String, let url = URL(string: address),
                      ["127.0.0.1", "localhost"].contains(url.host ?? "") else { continue }
                await ExamWindow.show(url, title: title)
                shown = true
            }
        }
        try process.run()
        examServer = process
    }
}

/// An exam page from Turtleneck's local server, in its own Twill window rather than the browser.
@MainActor enum ExamWindow {
    private static var window: NSWindow?

    static func show(_ url: URL, title: String) {
        let web = WKWebView()
        web.load(URLRequest(url: url))
        let window = self.window ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 760),
                                             styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
        window.contentView = web
        if self.window == nil { window.center() }
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }
}

/// The running exam page server; one at a time, stopped when the app quits.
@MainActor private var examServer: Process? {
    didSet { _ = stopOnQuit }
}

@MainActor private let stopOnQuit: Any = NotificationCenter.default.addObserver(
    forName: NSApplication.willTerminateNotification, object: nil, queue: .main
) { _ in MainActor.assumeIsolated { examServer?.terminate() } }

struct ExamMistakes: Decodable {
    struct Mistake: Decodable { let concept: String?; let question: String?; let submitted: String?; let answer: String? }
    let mistakes: [Mistake]
}

struct DeletedListing: Decodable { let exams: [DeletedExam] }

struct DeletedExam: Decodable, Identifiable {
    let examId: String
    let title: String
    let questionCount: Int?
    let noteId: Int64?
    var id: String { examId }
}

struct ExamListing: Decodable {
    let exams: [Exam]
    let launcher: ExamLauncher?
}

struct ExamLauncher: Decodable {
    let python: String
    let script: String
    let pythonPath: String
}

struct Exam: Decodable, Identifiable {
    let examId: String
    let createdAt: String
    let title: String
    let questionCount: Int?
    let status: String
    let score: Double?
    let open: [String]
    /// The Twill note it was made from, if any.
    let noteId: Int64?

    var id: String { examId }
    var date: String {
        (try? Date(createdAt, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .colon)))?
            .formatted(date: .abbreviated, time: .shortened) ?? String(createdAt.prefix(10))
    }
    var statusText: String {
        if status == "finished" { return score.map { String(localized: "Score \(Int($0.rounded()))") } ?? String(localized: "Finished") }
        return String(localized: "Not finished")
    }
}
