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
    /// Several exams at once (⌘/⇧-click, ⌘A): shared as one page, or deleted together.
    @State private var selected: Set<String> = []
    @State private var paused: Set<String> = []
    @State private var confirmingDelete: [Exam] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let problem {
                Text(problem).foregroundStyle(.secondary)
            } else if exams.isEmpty {
                Text(noteID == nil ? "No exams saved in Turtleneck yet."
                                   : "No exams from this note yet. Ask Claude or Codex: “Make a Turtleneck exam from this note.”")
                    .foregroundStyle(.secondary)
            }
            if !selected.isEmpty { selectionBar }
            List(exams, selection: $selected) { exam in
                HStack {
                    Image(systemName: exam.status == "finished" ? "checkmark.seal" : "pencil.and.list.clipboard")
                        .foregroundStyle(exam.status == "finished" ? Color.green : Color.ink)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(exam.title).lineLimit(2)
                        Text("\(exam.questionCount ?? 0) questions · \(exam.date) · \(paused.contains(exam.id) ? String(localized: "Paused") : exam.statusText)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if noteID == nil, let note = exam.noteId, let title = library.title(of: note) {
                        Button { library.selection = .note(note) } label: { Label(title, systemImage: "doc.text").lineLimit(1) }
                            .buttonStyle(.borderless).font(.caption).help("Open the note this exam was made from")
                    }
                    Button(exam.status == "finished" ? "Review" : paused.contains(exam.id) ? "Resume" : "Open") { Task { await open(exam) }; paused.remove(exam.id) }
                        .disabled(launcher == nil)
                    Menu {
                        Button("Practise My Mistakes", systemImage: "arrow.triangle.2.circlepath") { Task { await practise(exam) } }
                            .disabled(exam.noteId == nil)
                        Divider()
                        Button("Share as a Page…", systemImage: "square.and.arrow.up") { Task { await share([exam]) } }
                        Divider()
                        Button("Delete Exam…", systemImage: "trash", role: .destructive) { confirmingDelete = [exam] }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                }
                .padding(.vertical, 2)
            }
            .contextMenu(forSelectionType: String.self) { ids in
                let chosen = exams.filter { ids.contains($0.id) }
                if chosen.count == 1, let exam = chosen.first {
                    Button("Practise My Mistakes") { Task { await practise(exam) } }.disabled(exam.noteId == nil)
                }
                Button(chosen.count > 1 ? "Share \(chosen.count) Exams as a Page…" : "Share as a Page…") { Task { await share(chosen) } }
                Divider()
                Button(chosen.count > 1 ? "Delete \(chosen.count) Exams…" : "Delete Exam…", role: .destructive) { confirmingDelete = chosen }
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
        .confirmationDialog(confirmingDelete.count > 1 ? "Delete \(confirmingDelete.count) exams?" : "Delete this exam?",
                            isPresented: Binding(get: { !confirmingDelete.isEmpty }, set: { if !$0 { confirmingDelete = [] } })) {
            Button("Delete", role: .destructive) { let chosen = confirmingDelete; Task { await delete(chosen) } }
        } message: {
            Text(confirmingDelete.count > 1 ? "They and their answers move to Recently Deleted below, where you can restore them."
                 : "“\(confirmingDelete.first?.title ?? "")” and its answers move to Recently Deleted below, where you can restore them.")
        }
    }

    /// What is selected, and what to do with it all at once.
    private var selectionBar: some View {
        let chosen = exams.filter { selected.contains($0.id) }
        return HStack(spacing: 10) {
            Text("\(chosen.count) selected").font(.callout.weight(.semibold))
            Spacer()
            Button("Share as a Page…", systemImage: "square.and.arrow.up") { Task { await share(chosen) } }
            Button("Delete…", systemImage: "trash", role: .destructive) { confirmingDelete = chosen }
            Button("Deselect") { selected = [] }.buttonStyle(.link)
        }
        .controlSize(.small)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    private func delete(_ chosen: [Exam]) async {
        for exam in chosen {
            do { _ = try await core(["turtleneck-delete-exam", exam.examId]) } catch { problem = error.localizedDescription; break }
        }
        selected.subtract(chosen.map(\.id))
        await load()
    }

    /// One HTML page with the chosen exams (questions, answers behind a tap, nothing the student answered), handed to
    /// macOS sharing: AirDrop, Messages, Mail, or saved anywhere.
    private func share(_ chosen: [Exam]) async {
        guard !chosen.isEmpty else { return }
        let name = (chosen.count == 1 ? chosen[0].title : String(localized: "\(chosen[0].title) and \(chosen.count - 1) more"))
            .replacingOccurrences(of: "/", with: "-")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-share-\(UUID().uuidString)", isDirectory: true)
        let page = folder.appendingPathComponent(String(localized: "Lapal exam - \(name).html"))
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            _ = try await core(["turtleneck-share-exams", page.path] + chosen.map(\.examId))
        } catch {
            problem = error.localizedDescription
            return
        }
        guard let view = NSApp.keyWindow?.contentView else { NSWorkspace.shared.activateFileViewerSelecting([page]); return }
        NSSharingServicePicker(items: [page]).show(relativeTo: NSRect(x: view.bounds.midX, y: view.bounds.maxY - 80, width: 1, height: 1),
                                                   of: view, preferredEdge: .minY)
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
            AgentHub.shared.pending[note] = AgentPrompt.labeled(String(localized: "Review exam from my mistakes in “\(exam.title)”"), String(localized: """
                Make a Turtleneck review exam for the concepts I got wrong in “\(exam.title)” (exam \(exam.examId)). \
                Write two new questions per concept that test the same idea with different numbers, code or structures, \
                never the same question again. My wrong answers:
                \(list)
                """))
            UserDefaults.standard.set(true, forKey: "showingAgent")
            library.selection = .note(note)
            done()
        } catch {
            problem = error.localizedDescription
        }
    }

    private func load() async {
        struct Paused: Decodable { let paused: [String] }
        if let found = try? JSONDecoder().decode(Paused.self, from: Data(await core(["turtleneck-paused-exams"]).utf8)) { paused = Set(found.paused) }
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

    /// Same rule as the note's exam cards: a saved exam that is not its chat's newest would open read-only in
    /// Turtleneck, so an unfinished one is sat again; a finished one opens on its results.
    private func open(_ exam: Exam) async {
        guard let launcher else { return }
        do {
            var exam = exam
            if exam.open.contains("--exam-id") && exam.status != "finished" {
                exam = try JSONDecoder().decode(Exam.self, from: Data(try await core(["turtleneck-retake-exam", exam.sourceExamId ?? exam.examId]).utf8))
            }
            try ExamServer.open(exam, launcher: launcher)
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}

/// The exams made from this note (or citing it, from the course repository it sits in) as cards at the top of the
/// note, each showing whether it was sat, so an exam opens from its material with one click.
struct ExamShelf: View {
    let noteID: Int64
    @State private var exams: [Exam] = []
    @State private var launcher: ExamLauncher?
    @State private var showingAll = false
    @State private var problem: String?

    var body: some View {
        if launcher != nil, !exams.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Exams from this material").font(.caption).foregroundStyle(.secondary)
                ForEach(showingAll ? exams : Array(exams.prefix(3))) { exam in card(exam) }
                if exams.count > 3 {
                    Button(showingAll ? String(localized: "Show fewer") : String(localized: "Show all \(exams.count)")) { showingAll.toggle() }
                        .buttonStyle(.link).font(.caption)
                }
                if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
            }
        }
        Color.clear.frame(height: 0)
            .task(id: noteID) { await load() }
            // An exam window closing (paused or finished) changes what the cards say.
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in
                Task { try? await Task.sleep(for: .seconds(1)); await load() }
            }
    }

    private func card(_ exam: Exam) -> some View {
        let (label, icon, tint) = state(exam)
        return Button {
            // A saved exam that is not its chat's newest opens read-only in Turtleneck: sit it again instead.
            Task { await open(exam, again: exam.open.contains("--exam-id") && exam.status != "finished") }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 20)).foregroundStyle(tint)
                    .frame(width: 44, height: 44).background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 3) {
                    Text(kind(exam)).font(.headline).lineLimit(1)
                    if let topics = exam.topics, !topics.isEmpty {
                        Text(topics.joined(separator: " · ")).font(.callout).foregroundStyle(.primary.opacity(0.75)).lineLimit(1)
                    }
                    Text(([String(localized: "\(exam.questionCount ?? 0) questions")] + [level(exam.difficulty)].compactMap { $0 } + [exam.date]).joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Text(label).font(.caption.weight(.semibold)).foregroundStyle(tint)
                    .padding(.horizontal, 8).padding(.vertical, 3).background(tint.opacity(0.12), in: Capsule())
            }
            .padding(10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.black.opacity(0.11)).allowsHitTesting(false) }
        .help(exam.title)
        .contextMenu {
            Button("Take Again") { Task { await open(exam, again: true) } }
        }
    }

    /// Made from one material, or a combined exam over several, said plainly.
    private func kind(_ exam: Exam) -> String {
        if let material = exam.material {
            let course = exam.title.components(separatedBy: " · ").first ?? ""
            let name = material.hasPrefix(course + " · ") ? String(material.dropFirst(course.count + 3)) : material
            return String(localized: "\(name) questions")
        }
        if let count = exam.materials, count > 1 { return String(localized: "Combined exam · \(count) materials") }
        // Made from the repository as one document: its questions name no single material.
        if exam.materials == 0, !exam.title.contains(", ") { return String(localized: "\(exam.title) · all materials") }
        return Self.shortTitle(exam.title)
    }

    private func level(_ difficulty: String?) -> String? {
        switch difficulty {
        case "easy": String(localized: "Easy")
        case "medium", "normal": String(localized: "Medium")
        case "hard": String(localized: "Hard")
        case let other?: other.isEmpty ? nil : other
        case nil: nil
        }
    }

    private func open(_ exam: Exam, again: Bool) async {
        guard let launcher else { return }
        do {
            var exam = exam
            if again {
                exam = try JSONDecoder().decode(Exam.self, from: Data(try await core(["turtleneck-retake-exam", exam.sourceExamId ?? exam.examId]).utf8))
            }
            try ExamServer.open(exam, launcher: launcher)
            problem = nil
        } catch { problem = error.localizedDescription }
    }

    /// Turtleneck titles an exam over several notes "자료구조 · 자료구조 · 8주차 …, 자료구조 · 9주차 …": the course and
    /// how many materials it spans read better. A one-note title stays as it is.
    static func shortTitle(_ title: String) -> String {
        let materials = title.components(separatedBy: ", ")
        guard materials.count > 1, let course = title.components(separatedBy: " · ").first else { return title }
        return String(localized: "\(course) exam · \(materials.count) materials")
    }

    /// What the card says about sitting it, and how it looks.
    private func state(_ exam: Exam) -> (String, String, Color) {
        switch exam.status {
        case "finished": (exam.score.map { String(localized: "Taken · \(Int($0.rounded())) points") } ?? String(localized: "Taken"), "checkmark.seal.fill", .green)
        case "grading": (String(localized: "Grading"), "hourglass", .orange)
        default:
            if exam.paused == true { (String(localized: "Paused"), "pause.circle.fill", .orange) }
            else if exam.started == true { (String(localized: "In progress"), "pencil.line", .ink) }
            else { (String(localized: "Not taken"), "pencil.and.list.clipboard", .secondary) }
        }
    }

    private func load() async {
        guard let listing = try? JSONDecoder().decode(ExamListing.self, from: Data(await core(["turtleneck-material-exams", String(noteID)]).utf8)) else { return }
        exams = listing.exams
        launcher = listing.launcher
    }
}

/// Serves an exam with Turtleneck and shows it in the exam window.
@MainActor enum ExamServer {
    /// Opens each exam an AI finishes (the core leaves `notes/mcp-exam-opens/<id>.open` when one is assembled), from
    /// the app's chat or any other assistant, for as long as the app runs. Requests older than ten minutes are
    /// dropped: the app was closed then, and the exam waits under the note's 시험 menu.
    static func followNewExams() async {
        let folder = URL(fileURLWithPath: lapalDirectory).appendingPathComponent("notes/mcp-exam-opens", isDirectory: true)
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

    /// The exam on screen, so the exam window can pause and resume it.
    static var current: (exam: Exam, launcher: ExamLauncher)?

    static func open(_ exam: Exam, launcher: ExamLauncher) throws {
        stopServer()
        // Time paused, or away with nothing done, no longer counts against the student (core `resume_exam`).
        _ = try? runCore(lapalDirectory, ["turtleneck-resume-exam", exam.examId])
        current = (exam, launcher)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launcher.python)
        // --no-open: Turtleneck serves the exam and prints its local address, which opens in a Lapal window.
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

    /// Stops the clock: Turtleneck has already saved every answer typed so far; the page server stops so nothing
    /// writes while the exam waits.
    static func pause() {
        guard let exam = current?.exam, examServer != nil else { return }
        _ = try? runCore(lapalDirectory, ["turtleneck-pause-exam", exam.examId])
        stopServer()
    }

    static var running: Bool { examServer != nil }

    private static func stopServer() {
        guard let server = examServer else { return }
        server.terminate()
        server.waitUntilExit()
        examServer = nil
    }
}

/// An exam page from Turtleneck's local server, in its own Lapal window rather than the browser. A Pause button in
/// the title bar stops the clock and covers the questions; closing the window pauses too. Resume picks up where it was.
@MainActor enum ExamWindow {
    private static var window: NSWindow?
    private static let closer = Closer()

    static func show(_ url: URL, title: String) {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addUserScript(WKUserScript(source: unsureScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        configuration.userContentController.addUserScript(WKUserScript(source: "window.lapalHasNote = \(ExamServer.current?.exam.noteId != nil);",
                                                                       injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController.addUserScript(WKUserScript(source: reviewScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        configuration.userContentController.add(unsure, name: "lapalUnsure")
        configuration.userContentController.add(review, name: "lapalGrade")
        configuration.userContentController.add(review, name: "lapalConcept")
        let web = WKWebView(frame: .zero, configuration: configuration)
        unsure.web = web
        review.web = web
        web.load(URLRequest(url: url))
        let window = self.window ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 760),
                                             styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
        window.contentView = web
        window.delegate = closer
        if window.titlebarAccessoryViewControllers.isEmpty {
            let accessory = NSTitlebarAccessoryViewController()
            accessory.view = NSHostingView(rootView: PauseButton().tint(.ink))
            accessory.view.frame.size = NSSize(width: 120, height: 28)
            accessory.layoutAttribute = .trailing
            window.addTitlebarAccessoryViewController(accessory)
        }
        if self.window == nil { window.center() }
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }

    static func pause() {
        guard ExamServer.running, let window, let current = ExamServer.current else { return }
        ExamServer.pause()
        window.contentView = NSHostingView(rootView: PausedExam(title: current.exam.title) {
            try? ExamServer.open(current.exam, launcher: current.launcher)
        }.tint(.ink))
    }

    private static let unsure = Unsure()

    /// "I don't know": beside each question's submit button, without submitting a guess. Turtleneck marks the
    /// question as confusing (its own confusion mark); Lapal shows the answer and explanation under it from the saved
    /// exam. The question stays unanswered, so it is graded as no answer and comes back in review.
    private static let unsureScript = """
    (() => {
      const style = document.createElement('style');
      style.textContent = `.lapal-unsure { margin-left: 8px; } .lapal-reveal { margin-top: 12px; padding: 12px 14px; border-radius: 10px;
        border: 1px dashed currentColor; opacity: .92; } .lapal-reveal b { display: block; margin-bottom: 4px; }
        .lapal-reveal p { margin: 4px 0 0; white-space: pre-wrap; } .lapal-reveal button { margin-top: 10px; }`;
      document.head.append(style);
      const decorate = () => {
        if (typeof exam === 'undefined' || !exam || exam.status !== 'question' || exam.readOnly) return;
        exam.questions.forEach((q, index) => {
          const item = document.getElementById('q-' + index);
          const submit = item && item.querySelector('.question-submit');
          if (!submit || item.querySelector('.lapal-unsure')) return;
          const button = document.createElement('button');
          button.type = 'button'; button.className = 'button lapal-unsure'; button.textContent = '모르겠어요 · 정답 보기';
          button.addEventListener('click', async () => {
            button.disabled = true;
            try { await api('/api/confusion', {examId: exam.examId, questionId: q.id, confused: true}); } catch (_) {}
            window.webkit.messageHandlers.lapalUnsure.postMessage({examId: exam.examId, questionId: q.id, index});
          });
          submit.after(button);
        });
      };
      new MutationObserver(decorate).observe(document.documentElement, {childList: true, subtree: true});
      window.lapalReveal = (index, answer, explanation) => {
        const item = document.getElementById('q-' + index);
        if (!item || item.querySelector('.lapal-reveal')) return;
        const box = document.createElement('div'); box.className = 'lapal-reveal';
        const title = document.createElement('b'); title.textContent = '정답 · ' + answer;
        const why = document.createElement('p'); why.textContent = explanation;
        const note = document.createElement('p'); note.textContent = '헷갈린 문항으로 표시했어요. 답을 내지 않았으니 미응답으로 채점되고, 복습에 다시 나와요.';
        box.append(title, why, note);
        const next = document.getElementById('jump-' + (index + 1));
        if (next) { const go = document.createElement('button'); go.type = 'button'; go.className = 'button'; go.textContent = '다음 문제';
          go.addEventListener('click', () => next.click()); box.append(go); }
        (item.querySelector('.body') || item).append(box);
      };
    })();
    """

    private static let review = Review()

    /// Grading and review on the exam page. Submitted written answers are graded at once (core `turtleneck-grade-exam`,
    /// the connected Claude CLI) instead of waiting for a chat; O/X questions, which Turtleneck gives a text box, get
    /// O and X buttons; once marked, the paper can show only what went wrong or was confusing, each with 개념 자세히,
    /// which asks the note's AI to explain that concept from the material.
    private static let reviewScript = """
    (() => {
      const style = document.createElement('style');
      style.textContent = `.lapal-ox { display: flex; gap: 10px; margin-top: 10px; }
        .lapal-ox button { min-width: 88px; padding: 10px 18px; font-size: 20px; font-weight: 700; border-radius: 12px; }
        .lapal-ox button.chosen { outline: 3px solid currentColor; }
        .lapal-only { display: flex; align-items: center; gap: 8px; margin: 0 0 14px; font-weight: 600; }
        .lapal-hidden { display: none !important; } .lapal-concept { margin-top: 10px; }
        .lapal-grade-error button { margin-left: 8px; }`;
      document.head.append(style);
      const post = (name, body) => window.webkit.messageHandlers[name].postMessage(body);
      let asked = null, onlyMistakes = false;
      const truthy = text => /^(o|참|맞|true|yes)/i.test((text || '').trim());
      const falsy = text => /^(x|거짓|틀|false|no)/i.test((text || '').trim());
      const decorate = () => {
        if (typeof exam === 'undefined' || !exam || !exam.questions) return;
        const feedback = Object.fromEntries((exam.feedback || []).map(f => [f.questionId, f]));
        exam.questions.forEach((q, index) => {
          const item = document.getElementById('q-' + index);
          if (!item) return;
          // O/X in place of the text box, writing O or X into it so drafts and submission work as before.
          const field = item.querySelector('.answer-field');
          if (q.type === 'truefalse' && field && !item.querySelector('.lapal-ox')) {
            const input = field.querySelector('textarea, input');
            const row = document.createElement('div'); row.className = 'lapal-ox'; row.setAttribute('role', 'radiogroup');
            const mark = () => row.querySelectorAll('button').forEach(b => b.classList.toggle('chosen',
              b.dataset.value === 'O' ? truthy(input.value) : falsy(input.value)));
            ['O', 'X'].forEach(value => {
              const button = document.createElement('button'); button.type = 'button'; button.className = 'button';
              button.dataset.value = value; button.textContent = value; button.setAttribute('aria-label', value === 'O' ? '참 (O)' : '거짓 (X)');
              button.addEventListener('click', () => { input.value = value; input.dispatchEvent(new Event('input', {bubbles: true})); mark(); });
              row.append(button);
            });
            field.style.display = 'none'; field.after(row); mark();
          }
          const result = item.querySelector('.result');
          const f = feedback[q.id], confused = (exam.confusedIds || []).includes(q.id);
          const missed = f && f.outcome !== 'correct' && f.outcome !== 'pending';
          if (result && (missed || confused) && window.lapalHasNote && !result.querySelector('.lapal-concept')) {
            const button = document.createElement('button'); button.type = 'button'; button.className = 'button lapal-concept';
            const concept = q.concept || (f && f.concept) || '';
            button.textContent = '개념 자세히 · ' + (concept || '이 문제');
            button.addEventListener('click', () => post('lapalConcept', {concept, question: q.question || '',
              answer: f ? String(f.answer || '') : '', explanation: f ? String(f.explanation || '') : '',
              submitted: String((typeof drafts !== 'undefined' && drafts[q.id]) || (f && f.submitted) || '')}));
            result.append(button);
          }
          item.classList.toggle('lapal-hidden', onlyMistakes && !!f && f.outcome === 'correct' && !confused);
        });
        // Only what went wrong or was confusing, once results are in.
        const list = document.getElementById('q-0')?.parentElement;
        if (list && (exam.feedback || []).length && !document.querySelector('.lapal-only')) {
          const label = document.createElement('label'); label.className = 'lapal-only';
          const box = document.createElement('input'); box.type = 'checkbox'; box.checked = onlyMistakes;
          box.addEventListener('change', () => { onlyMistakes = box.checked; decorate(); });
          label.append(box, document.createTextNode('틀리거나 헷갈린 문제만 보기'));
          list.before(label);
        }
        // Written answers waiting for marks: grade them now, once per exam.
        const notice = document.getElementById('notice');
        if (exam.status === 'grading') {
          if (asked !== exam.examId) { asked = exam.examId; post('lapalGrade', {examId: exam.examId}); }
          const working = '서술형 답안을 AI가 채점하고 있어요. 보통 10~30초 걸리고, 끝나면 이 화면에 결과가 나와요.';
          if (notice && !notice.classList.contains('lapal-grade-error') && notice.textContent !== working) notice.textContent = working;
        }
      };
      new MutationObserver(() => decorate()).observe(document.documentElement, {childList: true, subtree: true});
      window.lapalGradeFailed = message => {
        const notice = document.getElementById('notice');
        if (!notice) return;
        notice.classList.add('lapal-grade-error'); notice.textContent = '자동 채점을 하지 못했어요: ' + message;
        const again = document.createElement('button'); again.type = 'button'; again.className = 'button'; again.textContent = '다시 채점';
        again.addEventListener('click', () => { notice.classList.remove('lapal-grade-error'); asked = null; decorate(); });
        notice.append(again);
      };
    })();
    """

    private final class Review: NSObject, WKScriptMessageHandler {
        weak var web: WKWebView?
        private var grading: Set<String> = []

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            MainActor.assumeIsolated {
                guard let current = ExamServer.current, let body = message.body as? [String: Any] else { return }
                if message.name == "lapalGrade" { grade(current.exam) } else { explain(body, in: current.exam) }
            }
        }

        /// The exam's own conversation, from the arguments that opened it.
        private func conversation(of exam: Exam) -> String? {
            exam.open.firstIndex(of: "--conversation").flatMap { exam.open.indices.contains($0 + 1) ? exam.open[$0 + 1] : nil }
        }

        @MainActor private func grade(_ exam: Exam) {
            guard let chat = conversation(of: exam), grading.insert(chat).inserted else { return }
            Task { @MainActor in
                defer { grading.remove(chat) }
                do { _ = try await core(["turtleneck-grade-exam", chat]) } catch {
                    let message = (try? JSONSerialization.data(withJSONObject: [error.localizedDescription])).flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
                    _ = try? await web?.evaluateJavaScript("lapalGradeFailed(...\(message))")
                }
            }
        }

        @MainActor private func explain(_ body: [String: Any], in exam: Exam) {
            guard let note = exam.noteId else { return }
            let text = { (key: String) in (body[key] as? String) ?? "" }
            let concept = text("concept").isEmpty ? String(localized: "this question") : text("concept")
            AgentHub.shared.pending[note] = AgentPrompt.labeled(String(localized: "Explain in detail · \(concept)"), """
                시험 “\(exam.title)”에서 틀렸거나 헷갈린 문제의 개념 “\(concept)”을 자세히 설명해줘. 이 노트의 자료에서 해당 부분을 찾아 \
                근거(페이지·녹음 위치)와 함께, 핵심 정의 → 왜 그런지 → 내가 틀린 지점 → 자주 하는 실수 → 비슷한 예제 하나 순서로 정리해줘.
                문제: \(text("question"))
                내 답: \(text("submitted").isEmpty ? "(답하지 않음)" : text("submitted"))
                정답: \(text("answer"))
                해설: \(text("explanation"))
                """)
            UserDefaults.standard.set(true, forKey: "showingAgent")
            Go.to("note:\(note)")
        }
    }

    private final class Unsure: NSObject, WKScriptMessageHandler {
        weak var web: WKWebView?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let exam = body["examId"] as? String,
                  let question = body["questionId"] as? String, let index = body["index"] as? Int else { return }
            Task { @MainActor in
                struct Found: Decodable { let answer: String; let explanation: String }
                guard let found = try? JSONDecoder().decode(Found.self, from: Data(await core(["turtleneck-exam-answer", exam, question]).utf8)),
                      let arguments = try? JSONSerialization.data(withJSONObject: [index, found.answer, found.explanation] as [Any]),
                      let list = String(data: arguments, encoding: .utf8) else { return }
                _ = try? await self.web?.evaluateJavaScript("lapalReveal(...\(list))")
            }
        }
    }

    private final class Closer: NSObject, NSWindowDelegate {
        func windowWillClose(_ notification: Notification) {
            MainActor.assumeIsolated { ExamServer.pause() }
        }
    }

    private struct PauseButton: View {
        var body: some View {
            Button { ExamWindow.pause() } label: { Label("Pause", systemImage: "pause.fill") }
                .controlSize(.small)
                .help("Stop the clock. Your answers are saved; resume any time.")
                .padding(.trailing, 8)
        }
    }

    private struct PausedExam: View {
        let title: String
        let resume: () -> Void
        var body: some View {
            VStack(spacing: 14) {
                Image(systemName: "pause.circle").font(.system(size: 54, weight: .light)).foregroundStyle(.secondary)
                Text("Paused").font(.title2.weight(.semibold))
                Text("The clock has stopped and your answers are saved. “\(title)” continues from where you left it.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 360)
                Button("Resume", action: resume).buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
            }
            .padding(40)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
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
    /// The Lapal note it was made from, if any.
    let noteId: Int64?
    /// From `turtleneck-material-exams`: begun, and paused in the exam window.
    var started: Bool? = nil
    var paused: Bool? = nil
    /// How many materials its questions cite (and which, when one), the concepts asked most, the difficulty.
    var materials: Int? = nil
    var material: String? = nil
    var topics: [String]? = nil
    var difficulty: String? = nil
    /// Set when the card shows a retake: the saved exam it was sat again from.
    var sourceExamId: String? = nil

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
