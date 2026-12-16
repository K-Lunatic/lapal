import SwiftUI

/// What `concepts <repository>` returns (core/src/mcp/concepts.rs).
struct ConceptOverview: Decodable {
    struct Evidence: Decodable, Hashable { let location: String?; let quote: String?; let source: String? }
    struct Material: Decodable {
        let concept: String
        let priority: Double?
        let importance: Double?
        let weakness: Double?
        let status: String?
        let learningMaterial: String?
        let evidence: [Evidence]?
        /// A quote it rests on is in the repository's notes now (core `concepts::overview`).
        let inNotes: Bool?
    }
    struct Stressed: Decodable { let name: String; let why: String?; let weight: Int?; let evidence: [Evidence]?; let inNotes: Bool? }
    struct Moment: Decodable, Hashable { let note: String?; let seconds: Double?; let text: String }
    struct ClassNote: Decodable, Hashable { let id: String?; let lessonKey: String?; let examType: String?; let note: String; let savedAt: String? }
    struct Level: Decodable { let level: String; let note: String? }
    struct Link: Decodable, Hashable { let from: String; let to: String; let weight: Int?; let relation: String? }
    struct Analysis: Decodable, Hashable { let id: String?; let title: String?; let kind: String?; let analyzedAt: String?; let status: String? }
    struct Repository: Decodable { let id: Int64; let title: String?; let courseName: String? }

    let repository: Repository
    let material: [Material]
    let professor: [Stressed]
    let moments: [Moment]
    let classNotes: [ClassNote]
    let levels: [String: Level]
    let links: [Link]
    let analyses: [Analysis]
    let turtleneckProblem: String?
}

/// Understanding, checked with the user before practice: study starts from where they are, not from questions.
enum ConceptLevel: String, CaseIterable {
    case unchecked, unknown, confused, understood, solid

    var label: String {
        switch self {
        case .unchecked: String(localized: "Not checked")
        case .unknown: String(localized: "Don't know")
        case .confused: String(localized: "Confused")
        case .understood: String(localized: "Understand")
        case .solid: String(localized: "Solid")
        }
    }

    var color: Color {
        switch self {
        case .unchecked: .gray
        case .unknown: .red
        case .confused: .orange
        case .understood: .blue
        case .solid: .green
        }
    }

    var readyToPractice: Bool { self == .understood || self == .solid }
}

/// One concept on screen: from the material, from the professor, or both.
private struct ConceptItem: Identifiable, Hashable {
    let name: String
    var fromMaterial: ConceptOverview.Material?
    var fromProfessor: ConceptOverview.Stressed?
    var id: String { name }

    static func == (a: ConceptItem, b: ConceptItem) -> Bool { a.name == b.name }
    func hash(into hasher: inout Hasher) { hasher.combine(name) }

    /// 0–100: the material's importance, or the professor's stress (1–5) scaled.
    var weight: Double {
        max(fromMaterial?.importance ?? 0, Double(fromProfessor?.weight ?? (fromProfessor == nil ? 0 : 3)) * 20)
    }
}

/// A repository's concepts: what the material says matters and what the professor stressed, kept apart; how well the
/// user understands each; a graph of how they connect; and what Turtleneck has saved for the course. Study goes
/// check level → understand (explanation) → practice, with the user's own AI doing the talking.
struct ConceptStudy: View {
    let repository: Int64
    let ask: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: NoteLibrary
    @AppStorage("examDifficulty") private var difficulty = ExamDifficulty.standard.rawValue
    @State private var overview: ConceptOverview?
    @State private var problem: String?
    @State private var tab = 0
    @State private var chosen: String?
    @AppStorage("conceptsOnlyInNotes") private var onlyInNotes = true

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(overview?.repository.courseName ?? overview?.repository.title ?? "").font(.title2.weight(.black))
                }
                Spacer()
                Picker("View", selection: $tab) {
                    Text("Concepts").tag(0)
                    Text("Graph").tag(1)
                    Text("Saved by Turtleneck").tag(2)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Button("Done") { dismiss() }
            }
            .padding(16)
            Divider()
            if let overview {
                switch tab {
                case 1: graph(overview)
                case 2: saved(overview)
                default: concepts(overview)
                }
            } else if let problem {
                Text(problem).foregroundStyle(.red).padding()
                Spacer()
            } else {
                ProgressView("Loading concepts…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 620, idealWidth: 960, maxWidth: 1200, minHeight: 480, idealHeight: 680)
        .task { await load() }
    }

    // MARK: Concepts

    private func items(_ overview: ConceptOverview) -> [ConceptItem] {
        var byName: [String: ConceptItem] = [:]
        // Turtleneck keeps the whole course's concepts (the midterm's too); by default only those the notes hold now.
        for m in overview.material where !onlyInNotes || m.inNotes != false { byName[m.concept, default: ConceptItem(name: m.concept)].fromMaterial = m }
        for p in overview.professor where !onlyInNotes || p.inNotes != false { byName[p.name, default: ConceptItem(name: p.name)].fromProfessor = p }
        // A dictionary's iteration order is not stable. Tie-breaking by name keeps the graph and list from
        // jumping around when an assistant refreshes the same concepts.
        return byName.values.sorted {
            if $0.weight != $1.weight { return $0.weight > $1.weight }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func level(_ name: String, _ overview: ConceptOverview) -> ConceptLevel {
        overview.levels[name].flatMap { ConceptLevel(rawValue: $0.level) } ?? .unchecked
    }

    private func concepts(_ overview: ConceptOverview) -> some View {
        let all = items(overview)
        let hidden = overview.material.filter { $0.inNotes == false }.count + overview.professor.filter { $0.inNotes == false }.count
        let material = all.filter { $0.fromMaterial != nil }.sorted { ($0.fromMaterial?.priority ?? 0) > ($1.fromMaterial?.priority ?? 0) }
        let stressed = all.filter { $0.fromProfessor != nil }
        let unchecked = material.prefix(10).filter { level($0.name, overview) == .unchecked }
        return HSplitView {
            List(selection: $chosen) {
                if hidden > 0 || !onlyInNotes {
                    Toggle(isOn: $onlyInNotes) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Only what these notes cover now")
                            if onlyInNotes { Text("\(hidden) concepts from earlier material (the midterm range) hidden").font(.caption2).foregroundStyle(.secondary) }
                        }
                    }
                    .toggleStyle(.switch).controlSize(.small)
                }
                if !unchecked.isEmpty {
                    Button {
                        ask(AgentPrompt.routed(String(localized: "Check my level"), levelCheckPrompt(unchecked.map(\.name)), to: "codex"))
                        dismiss()
                    } label: {
                        Label("Find my level first (\(unchecked.count) concepts)", systemImage: "gauge.with.dots.needle.33percent")
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.vertical, 4)
                }
                Section {
                    if stressed.isEmpty, !overview.moments.isEmpty || !overview.classNotes.isEmpty {
                        Button("Organize with AI") {
                            ask(AgentPrompt.routed(String(localized: "Sort out the concepts the professor stressed"), String(localized: "Call get_course_concepts for repository \(repository). From the professor moments (lecture cues), the class notes and the lecture transcripts in its notes, find the concepts the professor stressed or said would be on the exam. Save them with save_emphasized_concepts (why, weight 1–5, evidence quotes), and link related concepts with link_concepts. Keep them apart from the material's concepts; add nothing nobody stressed."), to: "codex"))
                            dismiss()
                        }
                    }
                    ForEach(stressed) { item in row(item, overview) }
                } header: { Label("Stressed by the professor", systemImage: "person.wave.2") }
                Section {
                    ForEach(material) { item in row(item, overview) }
                } header: { Label("Key in the material", systemImage: "doc.text.magnifyingglass") }
            }
            .frame(minWidth: 320, idealWidth: 360)
            detail(overview).frame(minWidth: 420)
        }
    }

    private func row(_ item: ConceptItem, _ overview: ConceptOverview) -> some View {
        let level = level(item.name, overview)
        return HStack(spacing: 8) {
            Circle().fill(level.color).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)
                HStack(spacing: 6) {
                    if let m = item.fromMaterial {
                        Text("Importance \(Int(m.importance ?? 0))").foregroundStyle(.blue)
                        if (m.weakness ?? 0) >= 50 { Text("Weak spot").foregroundStyle(.red) }
                    }
                    if item.fromProfessor != nil, item.fromMaterial != nil { Text("Also stressed").foregroundStyle(.purple) }
                }
                .font(.caption2)
            }
        }
        .tag(item.name)
    }

    @ViewBuilder private func detail(_ overview: ConceptOverview) -> some View {
        if let name = chosen, let item = items(overview).first(where: { $0.name == name }) {
            let current = level(name, overview)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(item.name).font(.title2.weight(.bold))
                    HStack(spacing: 8) {
                        if item.fromMaterial != nil { badge(String(localized: "From the material"), .blue) }
                        if item.fromProfessor != nil { badge(String(localized: "Stressed by the professor"), .purple) }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("MY UNDERSTANDING").font(.caption2.weight(.black)).foregroundStyle(.secondary)
                        Picker("Understanding", selection: Binding(get: { current }, set: { value in
                            Task { _ = try? await core(["concept-level", "\(repository)", name, value.rawValue]); await load() }
                        })) {
                            ForEach(ConceptLevel.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.segmented).labelsHidden()
                        if let note = overview.levels[name]?.note, !note.isEmpty {
                            Text(note).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    // The three steps, in order: where I am, understanding, then practice.
                    HStack(spacing: 8) {
                        Button { ask(AgentPrompt.routed(String(localized: "Check my level: \(name)"), checkPrompt(name), to: "codex")); dismiss() } label: { Label("1 Check my level", systemImage: "gauge.with.dots.needle.33percent") }
                        Button { ask(AgentPrompt.labeled(String(localized: "Explain: \(name)"), explainPrompt(name, current))); dismiss() } label: { Label("2 Explain it", systemImage: "lightbulb") }
                        Button { ask(AgentPrompt.routed(String(localized: "Practice: \(name)"), practicePrompt(name), to: "codex")); dismiss() } label: { Label("3 Practice", systemImage: "pencil.and.list.clipboard") }
                            .disabled(!current.readyToPractice)
                            .help(current.readyToPractice ? "" : String(localized: "Practice opens once you understand it: check your level or hear the explanation first."))
                    }
                    if let m = item.fromMaterial {
                        section(String(localized: "What the material says")) {
                            if let text = m.learningMaterial { Text(text) }
                            HStack(spacing: 12) {
                                meter(String(localized: "Importance"), m.importance ?? 0, .blue)
                                meter(String(localized: "Weakness"), m.weakness ?? 0, .red)
                            }
                            quotes(m.evidence ?? [])
                        }
                    }
                    if let p = item.fromProfessor {
                        section(String(localized: "What the professor stressed")) {
                            if let why = p.why { Text(why) }
                            quotes(p.evidence ?? [])
                        }
                    }
                    let links = overview.links.filter { $0.from == name || $0.to == name }
                    if !links.isEmpty {
                        section(String(localized: "Connected concepts")) {
                            ForEach(links, id: \.self) { link in
                                let other = link.from == name ? link.to : link.from
                                Button { chosen = other } label: {
                                    Label("\(other)\(link.relation.map { $0 == "mentions" ? "" : " · \($0)" } ?? "")", systemImage: "arrow.triangle.branch")
                                }
                                .buttonStyle(.link)
                            }
                        }
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Text("Choose a concept").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func checkPrompt(_ name: String) -> String { levelCheckPrompt([name]) }

    /// Questions always go to Turtleneck's exam window, never into the chat: the student answers there, and Peer
    /// Notes reads the answers to set each concept's level (see concepts.rs `apply_exam_results`).
    private func turtleneckRequest(_ text: String) -> String {
        let notes = library.repositories[repository]?.notes.map { String($0.id) }.joined(separator: ", ") ?? ""
        return text + "\n" + String(localized: "I agree to storing these notes in Turtleneck for studying. Use import_to_turtleneck with note_id \(repository) and note_ids [\(notes)], then turtleneck_study on note_id \(repository) with delivery web. Set each question's concept to the exact concept name. Never write the questions or answers in this chat: I answer them in the exam window, which opens by itself. When the exam is ready, reply with one line.")
    }

    private func levelCheckPrompt(_ names: [String]) -> String {
        turtleneckRequest(String(localized: "Make a short level check (not an exam) for these concepts: \(names.joined(separator: ", ")). One or two short questions per concept on its definition and one step of reasoning, difficulty “기초”, no tricks."))
    }

    private func explainPrompt(_ name: String, _ level: ConceptLevel) -> String {
        String(localized: "Explain “\(name)” to me (repository \(repository)); my level now: \(level.label). Start from what the material and the professor said (get_course_concepts has the quotes), use a small example, and draw it if it is a structure. Do not quiz me here; to check, I will use the level check.")
    }

    private func practicePrompt(_ name: String) -> String {
        let level = ExamDifficulty(rawValue: difficulty) ?? .standard
        return turtleneckRequest(String(localized: "Make a short practice set (5 questions) on “\(name)”, difficulty “\(level.turtleneck)”. \(level.instruction) Weigh what the professor stressed. Include diagrams only when the question requires them."))
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func meter(_ name: String, _ value: Double, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(name) \(Int(value))").font(.caption2).foregroundStyle(.secondary)
            ProgressView(value: min(max(value, 0), 100), total: 100).tint(color).frame(width: 120)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.caption2.weight(.black)).foregroundStyle(.secondary)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    private func quotes(_ evidence: [ConceptOverview.Evidence]) -> some View {
        ForEach(evidence.prefix(5), id: \.self) { e in
            VStack(alignment: .leading, spacing: 2) {
                Text(e.quote ?? "").font(.callout).italic().textSelection(.enabled)
                Text([e.source, e.location].compactMap { $0 }.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.leading, 8)
            .overlay(alignment: .leading) { Rectangle().fill(.tertiary).frame(width: 2) }
        }
    }

    // MARK: Graph

    private func graph(_ overview: ConceptOverview) -> some View {
        ConceptGraph(items: items(overview), links: overview.links, level: { level($0, overview) }) { name in
            chosen = name
            tab = 0
        }
    }

    // MARK: Saved by Turtleneck

    private func saved(_ overview: ConceptOverview) -> some View {
        List {
            if let problem = overview.turtleneckProblem {
                Text(problem).font(.caption).foregroundStyle(.red)
            }
            Section("Analyses Turtleneck saved (\(overview.analyses.count))") {
                ForEach(overview.analyses, id: \.self) { a in
                    HStack {
                        Image(systemName: a.kind == "exam_analysis" ? "pencil.and.list.clipboard" : "brain")
                        VStack(alignment: .leading) {
                            Text(a.title ?? "").font(.callout)
                            Text("\(a.kind == "exam_analysis" ? String(localized: "Exam analysis") : String(localized: "Concept analysis")) · \(String((a.analyzedAt ?? "").prefix(10)))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(a.status ?? "").font(.caption).foregroundStyle(a.status == "complete" ? .green : .orange)
                    }
                }
            }
            Section("Class notes (\(overview.classNotes.count))") {
                ForEach(overview.classNotes, id: \.self) { n in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(n.note).font(.callout).textSelection(.enabled)
                        Text([n.lessonKey, n.examType, n.savedAt.map { String($0.prefix(10)) }].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if !overview.moments.isEmpty {
                Section("Lecture markers") {
                    ForEach(overview.moments, id: \.self) { m in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(m.text).font(.callout)
                            Text("\(m.note ?? "") · \(Int(m.seconds ?? 0) / 60):\(String(format: "%02d", Int(m.seconds ?? 0) % 60))").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func load() async {
        do {
            overview = try JSONDecoder().decode(ConceptOverview.self, from: Data(await core(["concepts", "\(repository)"]).utf8))
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// Concepts as a note graph, like Obsidian's: dots on a dark canvas, linked concepts drawn into clusters by a force
/// layout, unlinked ones orbiting outside. Size is weight, colour is where it came from, the ring is understanding.
/// Hover previews a concept's neighbourhood. Selection keeps it highlighted when the pointer leaves.
private struct ConceptGraph: View {
    let items: [ConceptItem]
    let links: [ConceptOverview.Link]
    let level: (String) -> ConceptLevel
    let open: (String) -> Void
    @State private var positions: [String: CGPoint] = [:]
    @State private var hovered: String?
    @State private var selection: String?
    @State private var zoom: CGFloat = 1
    @State private var pinch: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var dragging: CGSize = .zero

    private var focused: String? { hovered ?? selection }

    private var neighbours: Set<String> {
        guard let focused else { return [] }
        return links.reduce(into: [focused]) { nodes, link in
            if link.from == focused { nodes.insert(link.to) }
            if link.to == focused { nodes.insert(link.from) }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let lit = neighbours
            ZStack {
                Color(white: 0.12)
                    .contentShape(Rectangle())
                    .onTapGesture { selection = nil }
                    .gesture(DragGesture().onChanged { dragging = $0.translation }.onEnded { _ in
                        pan.width += dragging.width; pan.height += dragging.height; dragging = .zero
                    })
                Canvas { context, _ in
                    for link in links {
                        guard let a = point(link.from, size), let b = point(link.to, size) else { continue }
                        var path = Path()
                        path.move(to: a)
                        path.addLine(to: b)
                        let on = lit.contains(link.from) && lit.contains(link.to)
                        let alpha = on ? 0.85 : focused == nil ? 0.20 : 0.04
                        context.stroke(path, with: .color((on ? Color.purple : Color.white).opacity(alpha)),
                                       lineWidth: (on ? 1.4 : 0.7) * min(CGFloat(link.weight ?? 1), 3) * 0.7)
                    }
                }
                .allowsHitTesting(false)
                ForEach(items) { item in
                    if let p = point(item.name, size) {
                        node(item, lit: lit)
                            .position(p)
                            .zIndex(focused == item.name ? 2 : lit.contains(item.name) ? 1 : 0)
                    }
                }
            }
            .clipped()
            .gesture(MagnifyGesture().onChanged { pinch = $0.magnification }.onEnded { _ in
                zoom = min(max(zoom * pinch, 0.4), 5); pinch = 1
            })
            .background(ScrollZoom { delta in zoom = min(max(zoom * (1 + delta * 0.01), 0.4), 5) })
            .task(id: items.map(\.name)) { positions = layout() }
            .onExitCommand { selection = nil }
        }
        .overlay(alignment: .bottomLeading) {
            HStack(spacing: 12) {
                legend(Color(red: 0.62, green: 0.6, blue: 0.95), String(localized: "From the material"))
                legend(.pink, String(localized: "Stressed by the professor"))
                legend(.purple, String(localized: "Both"))
                Text("Ring: my understanding · size: weight").font(.caption2).foregroundStyle(.white.opacity(0.6))
            }
            .padding(10)
            .allowsHitTesting(false)
        }
        .overlay {
            if items.isEmpty {
                Text("No concepts yet. Turtleneck lists a course's concepts once it has analyzed its files.")
                    .font(.callout).foregroundStyle(.white.opacity(0.6)).multilineTextAlignment(.center).padding(40)
            }
        }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 8) {
                if let selection {
                    Button { open(selection) } label: {
                        Label(selection, systemImage: "arrow.up.right")
                            .lineLimit(1)
                            .frame(maxWidth: 180)
                    }
                    .help("Open concept")
                }
                Button("Fit") { zoom = 1; pan = .zero }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .environment(\.colorScheme, .dark)
            .padding(10)
        }
    }

    private func node(_ item: ConceptItem, lit: Set<String>) -> some View {
        let radius = 3.5 + item.weight / 22
        let emphasized = focused == item.name
        let selected = selection == item.name
        let color: Color = item.fromProfessor != nil && item.fromMaterial != nil ? .purple
            : item.fromProfessor != nil ? .pink : Color(red: 0.62, green: 0.6, blue: 0.95)
        let showLabel = lit.contains(item.name) || selected || (focused == nil && (zoom * pinch > 1.6 || item.weight >= 75))
        let understanding = level(item.name)
        return Button {
            selection = selected ? nil : item.name
        } label: {
            Circle().fill(color)
                .overlay(Circle().strokeBorder(understanding.color.opacity(understanding == .unchecked ? 0 : 1), lineWidth: 2))
                .frame(width: radius * 2, height: radius * 2)
                .overlay {
                    if selected { Circle().strokeBorder(.white, lineWidth: 1.5).padding(-4) }
                }
                .shadow(color: color.opacity(emphasized ? 0.9 : 0.4), radius: emphasized ? 8 : 3)
                .frame(width: 26, height: 26)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.name)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .onHover { inside in
            if inside { hovered = item.name }
            else if hovered == item.name { hovered = nil }
        }
        .overlay(alignment: .bottom) {
            if showLabel {
                Text(item.name)
                    .font(.system(size: emphasized ? 12 : 10, weight: emphasized ? .semibold : .regular))
                    .foregroundStyle(.white.opacity(emphasized ? 1 : 0.8))
                    .lineLimit(1).fixedSize()
                    .offset(y: 11)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .opacity(focused != nil && !lit.contains(item.name) && !selected ? 0.18 : 1)
    }

    private func legend(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 4) { Circle().fill(color).frame(width: 8, height: 8); Text(text).font(.caption2).foregroundStyle(.white.opacity(0.8)) }
    }

    /// Layout positions are fitted to the view, then zoomed about the centre and panned.
    private func point(_ name: String, _ size: CGSize) -> CGPoint? {
        guard let p = positions[name] else { return nil }
        let scale = zoom * pinch
        let fitted = CGPoint(x: 40 + p.x * (size.width - 80), y: 30 + p.y * (size.height - 90))
        return CGPoint(x: size.width / 2 + (fitted.x - size.width / 2) * scale + pan.width + dragging.width,
                       y: size.height / 2 + (fitted.y - size.height / 2) * scale + pan.height + dragging.height)
    }

    /// A force layout tuned on real course concepts: every pair pushes apart (inverse square), links pull like springs
    /// (harder for heavier links), and a weak pull to the centre keeps unlinked concepts orbiting nearby. The result
    /// is scaled to fit 0…1 instead of being clamped, so nothing piles up on the border.
    private func layout() -> [String: CGPoint] {
        let names = items.map(\.name)
        guard !names.isEmpty else { return [:] }
        let index = Dictionary(names.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let edges = links.compactMap { link -> (Int, Int, Double)? in
            guard let a = index[link.from], let b = index[link.to], a != b else { return nil }
            return (a, b, 1 + 0.3 * Double((link.weight ?? 1) - 1))
        }
        // A sunflower spiral to start: deterministic, so the same concepts always land the same way.
        var x = names.indices.map { cos(Double($0) * 2.4) * sqrt(Double($0) + 1) * 0.05 }
        var y = names.indices.map { sin(Double($0) * 2.4) * sqrt(Double($0) + 1) * 0.05 }
        var heat = 0.05
        for _ in 0..<300 {
            var dx = [Double](repeating: 0, count: names.count), dy = dx
            for a in names.indices {
                for b in (a + 1)..<names.count {
                    let ex = x[a] - x[b], ey = y[a] - y[b]
                    let force = 0.0005 / max(ex * ex + ey * ey, 0.0001)
                    dx[a] += ex * force; dy[a] += ey * force
                    dx[b] -= ex * force; dy[b] -= ey * force
                }
            }
            for (a, b, weight) in edges {
                let ex = x[a] - x[b], ey = y[a] - y[b], force = 0.05 * weight
                dx[a] -= ex * force; dy[a] -= ey * force
                dx[b] += ex * force; dy[b] += ey * force
            }
            for i in names.indices {
                dx[i] -= x[i] * 0.05; dy[i] -= y[i] * 0.05
                let length = max((dx[i] * dx[i] + dy[i] * dy[i]).squareRoot(), 1e-9)
                let step = min(length, heat) / length
                x[i] += dx[i] * step; y[i] += dy[i] * step
            }
            heat *= 0.985
        }
        let (minX, maxX, minY, maxY) = (x.min()!, x.max()!, y.min()!, y.max()!)
        let span = max(maxX - minX, maxY - minY, 0.001)
        return Dictionary(names.indices.map { i in
            (names[i], CGPoint(x: 0.5 + (x[i] - (minX + maxX) / 2) / span, y: 0.5 + (y[i] - (minY + maxY) / 2) / span))
        }, uniquingKeysWith: { a, _ in a })
    }
}

/// Scroll-wheel and trackpad scrolling over the graph zoom it, as in a note graph.
private struct ScrollZoom: NSViewRepresentable {
    let changed: (CGFloat) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak view] event in
            guard let view, let window = view.window, event.window == window,
                  view.bounds.contains(view.convert(event.locationInWindow, from: nil)) else { return event }
            context.coordinator.changed(event.scrollingDeltaY)
            return nil
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) { context.coordinator.changed = changed }
    func makeCoordinator() -> Coordinator { Coordinator(changed: changed) }
    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }

    final class Coordinator {
        var changed: (CGFloat) -> Void
        var monitor: Any?
        init(changed: @escaping (CGFloat) -> Void) { self.changed = changed }
    }
}
