import SwiftUI

struct TLSCourse: Decodable, Hashable, Identifiable {
    let id: String
    let name: String
}

/// A note that gathers a course's notes (자료구조 → its lecture notes), bound to a TLS course. Its exams cover the notes
/// chosen as the exam's scope, together, so the AI can weigh what the professor stressed across the whole course.
struct RepositoryInfo: Decodable {
    struct Inside: Decodable, Identifiable, Hashable {
        let id: Int64
        let title: String
        let pages: Int?
        let parentId: Int64?
    }

    let id: Int64
    let title: String
    let courseId: String?
    let courseName: String?
    let notes: [Inside]
}

extension NoteLibrary {
    func repositoryChild(for block: Block, in repository: Int64) -> Int64? {
        guard repositories[repository] != nil, block.kind == .page, let id = block.pageID,
              notes.contains(where: { $0.id == id && $0.parent_id == repository && $0.deleted_at == nil }) else { return nil }
        return id
    }

    func loadRepositories() async {
        struct Listing: Decodable { let repositories: [RepositoryInfo] }
        guard let output = try? await core(["repository-list"]),
              let listing = try? JSONDecoder().decode(Listing.self, from: Data(output.utf8)) else { return }
        repositories = Dictionary(uniqueKeysWithValues: listing.repositories.map { ($0.id, $0) })
    }

    func loadCourses() async {
        guard courses.isEmpty else { return }
        struct Listing: Decodable { let courses: [TLSCourse] }
        if let output = try? await core(["turtleneck-courses"]),
           let listing = try? JSONDecoder().decode(Listing.self, from: Data(output.utf8)) {
            courses = listing.courses
        }
    }

    /// Makes `id` a repository for `course`, or (nil) an ordinary note again.
    func setRepository(_ id: Int64, course: TLSCourse?) async {
        do {
            if let course {
                _ = try await core(["repository-set", "\(id)", "on", course.id, course.name])
            } else {
                _ = try await core(["repository-set", "\(id)", "off"])
            }
        } catch {
            status = String(localized: "The repository could not be changed: \(error.localizedDescription)")
        }
        await loadRepositories()
    }

    /// A new repository named after its course, ready for notes to go inside.
    /// A new repository named as the user likes, linked to a course (for its TLS material and exams) or to none.
    func createRepository(named name: String, course: TLSCourse?) async {
        guard let id = await create() else { return }
        _ = try? await core(["note-rename", "\(id)", name])
        do {
            _ = try await core(["repository-set", "\(id)", "on", course?.id ?? "", course?.name ?? ""])
        } catch {
            status = String(localized: "The repository could not be changed: \(error.localizedDescription)")
        }
        await loadRepositories()
        await reload()
        selection = .note(id)
    }
}

/// Sidebar: a new repository for one of this term's courses.
struct NewRepositoryMenu: View {
    @State private var naming = false

    var body: some View {
        Button { naming = true } label: { Label("New Repository", systemImage: "books.vertical") }
            .buttonStyle(.borderless)
            .help("A repository gathers one course's notes, so exams can cover several of them")
            .sheet(isPresented: $naming) { NewRepositorySheet() }
    }
}

/// Name a repository freely; linking this term's course is optional and suggests its name.
private struct NewRepositorySheet: View {
    @EnvironmentObject private var library: NoteLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var course: TLSCourse?
    @FocusState private var naming: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Repository").font(.title2.weight(.bold))
            TextField("Repository name", text: $name)
                .textFieldStyle(.roundedBorder).font(.title3).focused($naming)
                .onSubmit(create)
            VStack(alignment: .leading, spacing: 6) {
                Text("Course (optional)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text("Linking a course brings in its TLS material, concepts and the professor's past exams.")
                    .font(.caption).foregroundStyle(.secondary)
                if library.courses.isEmpty {
                    ProgressView().controlSize(.small)
                } else {
                    FlowChips(items: library.courses, selected: course?.id) { picked in
                        let suggested = course.map(Self.plainName)
                        course = course?.id == picked.id ? nil : picked
                        // The course's name fills the field only while the user has not typed their own.
                        if name.isEmpty || name == suggested { name = course.map(Self.plainName) ?? "" }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create", action: create).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 460)
        .task { naming = true; await library.loadCourses() }
    }

    static func plainName(_ course: TLSCourse) -> String {
        course.name.replacingOccurrences(of: #"\s*\(\d+\)$"#, with: "", options: .regularExpression)
    }

    private func create() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        Task { await library.createRepository(named: trimmed, course: course) }
        dismiss()
    }
}

/// Courses as wrapping chips; tapping one picks it, tapping it again clears it.
private struct FlowChips: View {
    let items: [TLSCourse]
    let selected: String?
    let pick: (TLSCourse) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(items) { course in
                let on = course.id == selected
                Button { pick(course) } label: {
                    Text(NewRepositorySheet.plainName(course)).lineLimit(1).font(.callout)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(on ? Color.ink : Color.secondary.opacity(0.12), in: Capsule())
                        .foregroundStyle(on ? .white : .primary)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// A note's menu: make it a course repository, or an ordinary note again.
struct RepositoryActions: View {
    let id: Int64
    @EnvironmentObject private var library: NoteLibrary

    var body: some View {
        if library.repositories[id] != nil {
            Button("Make Ordinary Note", systemImage: "books.vertical") { Task { await library.setRepository(id, course: nil) } }
        } else {
            Menu("Make Repository for…") {
                Button("No Course") {
                    Task { _ = try? await core(["repository-set", "\(id)", "on", "", ""]); await library.loadRepositories() }
                }
                Divider()
                if library.courses.isEmpty { Text("Loading courses…") }
                ForEach(library.courses) { course in
                    Button(course.name) { Task { await library.setRepository(id, course: course) } }
                }
            }
            .task { await library.loadCourses() }
        }
    }
}

/// A repository’s course, concept map and concept-based exam planner.
struct RepositoryBanner: View {
    let id: Int64
    let openAI: (String) -> Void
    @EnvironmentObject private var library: NoteLibrary
    @State private var planning = false
    @State private var studying = false

    var body: some View {
        if let repository = library.repositories[id] {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "books.vertical.fill").font(.title2).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Repository").font(.caption2.weight(.black)).foregroundStyle(.secondary)
                        Text("\(repository.courseName.flatMap { $0.isEmpty ? nil : $0 } ?? repository.title) · \(repository.notes.count) notes")
                            .font(.callout.weight(.semibold)).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    Button { studying = true } label: { Label("Concepts", systemImage: "point.3.connected.trianglepath.dotted").fixedSize() }
                    Button { planning = true } label: { Label("Exam by Concept…", systemImage: "checklist").fixedSize() }
                        .buttonStyle(.borderedProminent)

                }
            }
            .padding(14)
            .background(Color.ink.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
            .sheet(isPresented: $planning) {
                ExamPlanSheet(repository: repository) { prompt in openAI(prompt) }
            }
            .sheet(isPresented: $studying) {
                ConceptStudy(repository: id) { prompt in openAI(prompt) }
            }
        }
    }
}

private struct ExamPlanSheet: View {
    let repository: RepositoryInfo
    let start: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var prep = StudyPreparation.shared
    @ObservedObject private var hub = AgentHub.shared
    @AppStorage("examDifficulty") private var difficulty = ExamDifficulty.standard.rawValue

    struct Topic: Decodable, Identifiable {
        let name: String
        let pages, minutes: Int
        /// Where it first appears; topics come in that (teaching) order.
        let first: String?
        var id: String { name }
    }
    struct Result: Decodable {
        let topics: [Topic]?
        let key, pending, document: String?
    }
    struct Draft: Codable, Equatable {
        var chosen = Set<String>()
        var keywords = Set<String>()
        var count = 20
        var focus = ""
        var document: String?
        var lastPrompt: String?
    }
    @State private var draft = Draft()
    @State private var topics: [Topic] = []
    @State private var query = ""
    @State private var pending: String?
    @State private var key = ""
    @State private var busy = false
    @State private var error: String?
    private var chatBusy: Bool { hub.working[repository.id] != nil || hub.pending[repository.id] != nil }
    private var storage: String { "conceptExam.\(lapalDirectory).\(repository.id)" }
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var visible: [Topic] { topics.filter { term.isEmpty || $0.name.localizedStandardContains(term) } }
    private var valid: Set<String> { draft.chosen.intersection(topics.map(\.name)) }
    private var language: String { prep.jobs[repository.id]?.language ?? (Bundle.main.preferredLocalizations.first == "ko" ? "ko" : "en") }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Choose exam concepts").font(.title2.bold())
            Text("Only pages and recording excerpts linked to the selected concepts are saved in Turtleneck for this exam.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let pending, pending == draft.document, let previous = draft.lastPrompt {
                Button("Resume unfinished exam") {
                    start(AgentPrompt.labeled(String(localized: "Continue the unfinished exam"), String(localized: "Continue this exam with turtleneck_study status on note_id \(repository.id). Keep saved work. Do not send a new request. Original plan: \(previous)")))
                    dismiss()
                }.disabled(busy || chatBusy)
            }
            HStack {
                TextField("Search concepts or enter a keyword", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if !busy && !term.isEmpty { addKeyword() } }
                Button("Find in sources") { addKeyword() }.disabled(term.isEmpty || busy)
            }
            HStack {
                Button("Select visible") { draft.chosen.formUnion(visible.map(\.name)) }.disabled(visible.isEmpty)
                Button("None") { draft.chosen.removeAll() }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Text("\(valid.count) of \(topics.count) concepts").foregroundStyle(.secondary)
            }
            List(visible) { topic in
                Toggle(isOn: Binding(get: { draft.chosen.contains(topic.name) }, set: { on in
                    if on { draft.chosen.insert(topic.name) } else { draft.chosen.remove(topic.name) }
                })) {
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(topic.name)
                            if let first = topic.first { Text(first).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                        }
                        Spacer()
                        if topic.pages > 0 { Label("\(topic.pages) pages", systemImage: "doc.text") }
                        if topic.minutes > 0 { Label("\(topic.minutes) clips", systemImage: "waveform") }
                    }
                }
            }
            .overlay {
                if visible.isEmpty && !busy {
                    Text("Run preparation in Exams or search your notes and transcripts above.")
                        .foregroundStyle(.secondary).padding()
                }
            }.frame(minHeight: 150)
            if let error { Text(error).font(.caption).foregroundStyle(.red).lineLimit(3) }
            Stepper("Questions: \(draft.count)", value: $draft.count, in: 1...100)
            Picker("Difficulty", selection: $difficulty) {
                ForEach(ExamDifficulty.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
            }.pickerStyle(.segmented)
            TextField("What the professor stressed, the exam's format… (optional)", text: $draft.focus, axis: .vertical).lineLimit(2...3)
            HStack {
                Button("Refresh") { Task { await load() } }.disabled(busy)
                if chatBusy { Text("AI is busy").font(.caption) }
                Spacer()
                Button("Cancel") { dismiss() }.disabled(busy)
                Button("Ask AI to Make It") { Task { await submit() } }
                    .buttonStyle(.borderedProminent).disabled(busy || chatBusy || valid.isEmpty || key.isEmpty)
            }
        }
        .padding(20).frame(width: 570, height: 610)
        .interactiveDismissDisabled(busy)
        .task {
            if let data = UserDefaults.standard.data(forKey: storage), let saved = try? JSONDecoder().decode(Draft.self, from: data) { draft = saved }
            await load()
        }
        .onChange(of: draft) { save() }
    }

    private func save() { UserDefaults.standard.set(try? JSONEncoder().encode(draft), forKey: storage) }
    private func addKeyword() {
        let name = term
        draft.keywords.insert(name)
        Task { await load(adding: name) }
    }

    private func request(_ action: String) async throws -> Result {
        let input: [String: Any] = ["action": action, "language": language, "repository": true, "keywords": draft.keywords.sorted(),
                                    "key": key, "selected": valid.sorted(), "consent": action == "scope"]
        let data = try JSONSerialization.data(withJSONObject: input)
        let text = try await core(["study-prep", String(repository.id)], stdin: String(decoding: data, as: UTF8.self))
        return try JSONDecoder().decode(Result.self, from: Data(text.utf8))
    }

    private func load(adding name: String? = nil) async {
        busy = true
        defer { busy = false }
        error = nil
        do {
            let result = try await request("concepts")
            topics = result.topics ?? []
            key = result.key ?? ""
            pending = result.pending
            if let name {
                if topics.contains(where: { $0.name == name }) { draft.chosen.insert(name); query = "" }
                else { draft.keywords.remove(name); error = String(localized: "No matching source text.") }
            }
        } catch { self.error = error.localizedDescription }
    }

    private func submit() async {
        busy = true
        defer { busy = false }
        do {
            let result = try await request("scope")
            guard let doc = result.document else { throw coreError(String(localized: "Sources changed. Refresh the list.")) }
            let level = ExamDifficulty(rawValue: difficulty) ?? .standard
            let names = valid.sorted().joined(separator: ", ")
            var prompt = String(localized: "Make up to \(draft.count) questions only about these concepts: \(names). Use turtleneck_study on note_id \(repository.id) with selection.sourceDocumentId \(doc). Use only the selected evidence. Do not import whole notes or fill gaps with other topics.")
            prompt += "\n" + String(localized: "Difficulty: set Turtleneck's settings.difficulty to “\(level.turtleneck)”. \(level.instruction)")
            prompt += "\n" + String(localized: "Use a diagram, table or code only when the learner needs it to solve the question. Verify each answer against the cited material and remove equivalent questions before assembling.")
            if !draft.focus.isEmpty { prompt += "\n" + String(localized: "About this exam: \(draft.focus)") }
            draft.document = doc
            draft.lastPrompt = prompt
            save()
            start(AgentPrompt.labeled(String(localized: "Exam by concept: \(valid.count) concepts, \(draft.count) questions"), prompt))
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

/// How hard an exam is. `turtleneck` is the value Turtleneck's study settings take as `difficulty`.
enum ExamDifficulty: String, CaseIterable {
    case basic, standard, advanced, real

    var label: String {
        switch self {
        case .basic: String(localized: "Basics")
        case .standard: String(localized: "Standard")
        case .advanced: String(localized: "Advanced")
        case .real: String(localized: "Real Exam")
        }
    }

    var detail: String {
        switch self {
        case .basic: String(localized: "Definitions and core ideas, to check understanding.")
        case .standard: String(localized: "Applying the concepts, as in regular class quizzes.")
        case .advanced: String(localized: "Combining concepts, tracing and edge cases.")
        case .real: String(localized: "The professor's own style and level, from past exams.")
        }
    }

    var turtleneck: String {
        switch self {
        case .basic: "기초"
        case .standard: "기본 개념"
        case .advanced: "심화"
        case .real: "실전"
        }
    }

    var instruction: String {
        switch self {
        case .basic: String(localized: "Ask for definitions and single-step reasoning only.")
        case .standard: String(localized: "Mix recall with applying one concept at a time.")
        case .advanced: String(localized: "Most questions combine concepts, trace operations step by step or test edge cases.")
        case .real: String(localized: "Match the professor's past exams in format, wording and difficulty as closely as the records allow.")
        }
    }
}
