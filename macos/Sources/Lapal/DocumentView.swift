import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// A note as one continuous document: title, then its pages one after another. Pages load when scrolled near.
struct NoteView: View {
    let noteID: Int64
    @EnvironmentObject private var library: NoteLibrary
    @EnvironmentObject private var recording: RecordingController
    @Environment(\.openWindow) private var openWindow
    @State private var title: String
    @State private var savedTitle: String
    @State private var pages: [PageInfo] = []
    /// The replayed moment, or nil while editing.
    private var moment: Date? { recording.replaySession == nil ? nil : recording.replayMoment }
    @State private var tool = InkTool.type
    @State private var shape = InkShape.rectangle
    /// The page a search just opened, outlined briefly.
    @State private var flashed: Int64?
    /// The search that opened the note: its pages with the text, and which one is shown. ⌘G steps through them.
    @State private var finding: PageTarget?
    @State private var findIndex = 0
    /// Where the searched text is on the shown match page, read from the page as drawn.
    @State private var findBoxes: [Int64: [CGRect]] = [:]
    /// Width and colour per drawing tool (keyed by its raw value), kept across tool switches and launches.
    @State private var widths = UserDefaults.standard.dictionary(forKey: "inkWidths") as? [String: Double] ?? [:]
    @State private var colors = UserDefaults.standard.dictionary(forKey: "inkColors") as? [String: String] ?? [:]
    @State private var importing = false
    @AppStorage("lectureKeep") private var tlsLectureKeep = LectureKeep.transcript.rawValue

    private var tlsCourseID: String? {
        guard !cleaningUp, moment == nil, let courseID = library.repositories[noteID]?.courseId,
              !courseID.isEmpty else { return nil }
        return courseID
    }
    @State private var pageToDelete: PageInfo?
    @State private var showingShortcuts = false
    @State private var showingExams = false
    @State private var showingTurtleneck = false
    @State private var showingPages = false
    @State private var hoveredPage: Int64?
    @AppStorage("showingAgent") private var showingAgent = false
    @AppStorage("liveCaptions") private var showingCaptions = true
    /// How large the note column (and so every PDF, image and ink page in it) is drawn, kept across launches.
    @AppStorage("noteZoom") private var zoom = 1.0
    @State private var pinch: CGFloat = 1
    @ObservedObject private var live = LiveLecture.shared
    /// Which notes to clean up, once confirmed: this one, or all of them.
    @State private var confirmingCleanUp: [Int64]?
    /// Pages are taken off screen (saving them) while clean-up rewrites them.
    @State private var cleaningUp = false
    /// Where each page and the scroll view are on screen, to tell which page is in view.
    @State private var pageFrames: [Int64: CGRect] = [:]
    @State private var viewport: CGRect = .zero
    @ObservedObject private var agents = AgentHub.shared

    init(noteID: Int64, title: String) {
        self.noteID = noteID
        _title = State(initialValue: title)
        _savedTitle = State(initialValue: title)
    }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 6) {
                    let path = library.path(to: noteID)
                    if !path.isEmpty {
                        // Where the note is, as in Notion: each note it is inside opens on click.
                        HStack(spacing: 4) {
                            ForEach(path) { note in
                                Button(note.title) { library.selection = .note(note.id) }.buttonStyle(.plain)
                                Image(systemName: "chevron.right").font(.caption2)
                            }
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    TextField("Untitled", text: $title, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.system(size: 36, weight: .bold))
                    RepositoryBanner(id: noteID) { prompt in
                        AgentHub.shared.pending[noteID] = prompt
                        showingAgent = true
                    }
                }
                .dropDestination(for: TLSItemReference.self) { items, _ in acceptTLS(items) }
                ExamShelf(noteID: noteID)
                ForEach(cleaningUp ? [] : pages.filter { $0.present(at: moment) || $0.upcoming(at: moment) }) { page in
                    pageRow(page)
                }
                HStack(spacing: 20) {
                    Button { Task { await library.addBlankPage(to: noteID) } } label: {
                        Label("Add page", systemImage: "plus")
                    }
                    Button {
                        Task { if let child = await library.create(parent: noteID) { library.selection = .note(child) } }
                    } label: { Label("New note inside", systemImage: "doc.badge.plus") }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .dropDestination(for: TLSItemReference.self) { items, _ in acceptTLS(items) }
                let children = library.children(of: noteID)
                if !children.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Notes inside").font(.caption).foregroundStyle(.secondary).padding(.bottom, 4)
                        ForEach(children) { child in
                            Button { library.selection = .note(child.id) } label: {
                                Label(child.title, systemImage: "doc.text")
                                    .padding(.vertical, 4)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .dropDestination(for: TLSItemReference.self) { items, _ in
                                acceptTLS(items, into: child.id)
                            }
                        }
                    }
                }
            }
            // Zoom widens the column rather than scaling the drawing, so taps and ink land where they show.
            .frame(maxWidth: columnWidth)
            .padding(.horizontal, 32)
            .padding(.vertical, 40)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .onChange(of: pages) { reveal(proxy) }
        .sheet(isPresented: $showingPages) {
            PageOverview(noteID: noteID, pages: pages.filter { $0.deleted_at == nil }) { show($0, proxy) }
        }
        .onChange(of: library.reveal) { reveal(proxy) }
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { viewport = $0 }
        .onChange(of: viewingPage) { agents.viewing[noteID] = viewingPage }
        .environment(\.findQuery, finding?.query)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let tlsCourseID {
                TLSRepositoryTray(courseID: tlsCourseID) { item in
                    _ = acceptTLS([item.reference], approved: item)
                }
                .id(tlsCourseID)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                // Replay first, then the writing tools, as in Notability: both always in reach at the top.
                // The full player only while a recording replays; otherwise its menu sits at the end of the tool bar.
                if !recording.isRecording, recording.replaySession != nil {
                    ReplayBar(sessions: recording.sessions(noteID: noteID))
                    Divider()
                }
                inkBar
                Divider()
                if let finding {
                    FindBar(query: finding.query, index: findIndex, count: finding.matches.count,
                            step: { step($0, proxy) }, close: { self.finding = nil; findBoxes = [:] })
                }
            }
        }
        }
        .navigationTitle(savedTitle)
        .simultaneousGesture(MagnifyGesture()
            .onChanged { pinch = $0.magnification }
            .onEnded { _ in setZoom(zoom * pinch); pinch = 1 })
        .toolbar {
            ToolbarItemGroup {
                ControlGroup {
                    Button("Zoom Out", systemImage: "minus.magnifyingglass") { setZoom(zoom - 0.1) }
                        .keyboardShortcut("-", modifiers: .command)
                        .disabled(zoom <= Self.zoomRange.lowerBound + 0.001)
                    Button { setZoom(1) } label: { Text("\(Int((zoom * pinch * 100).rounded()))%").monospacedDigit().frame(minWidth: 38) }
                        .keyboardShortcut("0", modifiers: .command)
                        .help("Actual size")
                    Button("Zoom In", systemImage: "plus.magnifyingglass") { setZoom(zoom + 0.1) }
                        .keyboardShortcut("=", modifiers: .command)
                        .disabled(zoom >= Self.zoomRange.upperBound - 0.001)
                }
                .help("Zoom the note's pages (⌘+ ⌘− ⌘0, or pinch)")
                Menu {
                    Button("Blank page") { Task { await library.addBlankPage(to: noteID) } }
                    Button("PDF, image or document…") { importing = true }
                    Button("TLS File from Turtleneck…") { showingTurtleneck = true }
                } label: { Label("Insert", systemImage: "plus") }
                Button(recording.isRecording ? "Stop · \(clock(recording.elapsed))" : "Record",
                       systemImage: recording.isRecording ? "stop.circle.fill" : "record.circle") {
                    if recording.isRecording { recording.stop() } else { recording.closeReplay(); Task { await recording.start(noteID: noteID) } }
                }
                .foregroundStyle(recording.isRecording ? .red : .primary)
                Button("Pages", systemImage: "square.grid.2x2") { showingPages = true }
                    .help("See all pages")
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                Button("Live Captions", systemImage: showingCaptions ? "captions.bubble.fill" : "captions.bubble") { showingCaptions.toggle() }
                    .help("Live captions and highlights while recording")
                Button("AI", systemImage: "sparkles") { showingAgent.toggle() }
                    .help("Chat with your own AI about this note")
                Button("Exams", systemImage: "checklist") { showingExams = true }
                    .help("Turtleneck exams made from this note")
                Menu {
                    let deleted = pages.filter { $0.deleted_at != nil }
                    Menu("Deleted pages") {
                        ForEach(deleted) { page in
                            let when = Date(timeIntervalSince1970: Double(page.deleted_at ?? 0) / 1000)
                            Button("Restore page \(page.position + 1) · deleted \(when.formatted(date: .abbreviated, time: .shortened))") {
                                Task { await library.restorePage(page.id, of: noteID) }
                            }
                        }
                    }
                    .disabled(deleted.isEmpty)
                    Button("Move Note to Recently Deleted", systemImage: "trash", role: .destructive) {
                        Task { await library.moveToRecentlyDeleted(noteID) }
                    }
                    Divider()
                    Button("Read text in pages again") {
                        Task { await library.recognizeText(in: noteID, again: true) }
                    }
                    .disabled(cleaningUp)
                    .help("Reads the text of every page again, from PDFs, pictures and handwriting, so search finds it")
                    Button("Clean up deleted items…") { confirmingCleanUp = [noteID] }.disabled(cleaningUp)
                    Button("Clean up deleted items in all notes…") { confirmingCleanUp = library.notes.map(\.id) }.disabled(cleaningUp)
                    Button("Keyboard shortcuts") { showingShortcuts = true }
                    Divider()
                    Button("Move Note to Recently Deleted", systemImage: "trash") {
                        Task { await library.moveToRecentlyDeleted(noteID) }
                    }
                    Divider()
                    Button("Export Note as PDF…") { Task { await library.exportNotePDF(noteID) } }
                    Button("Export Note as HTML…") { Task { await library.exportNoteHTML(noteID) } }
                    Button("Export note metadata…") { Task { await library.exportManifest() } }
                    Button("Back up all notes…") { openWindow(id: "backup") }
                } label: { Label("More", systemImage: "ellipsis.circle") }
            }
        }
        .background {
            HiddenShortcut("1", modifiers: .command) { tool = .type }
            HiddenShortcut("2", modifiers: .command) { tool = .pen }
            HiddenShortcut("3", modifiers: .command) { tool = .eraser }
            HiddenShortcut("4", modifiers: .command) { tool = .highlighter }
            HiddenShortcut("5", modifiers: .command) { tool = .pencil }
            HiddenShortcut("6", modifiers: .command) { tool = .lasso }
            HiddenShortcut("7", modifiers: .command) { tool = .shape }
            HiddenShortcut("r", modifiers: [.command, .shift]) {
                if recording.isRecording { recording.stop() } else { recording.closeReplay(); Task { await recording.start(noteID: noteID) } }
            }
            HiddenShortcut(.return, modifiers: [.command, .shift]) { Task { await library.addBlankPage(to: noteID) } }
        }
        .sheet(isPresented: $showingShortcuts) { ShortcutsSheet() }
        .sheet(isPresented: $showingExams) { ExamsSheet(noteID: noteID).environmentObject(library) }
        .sheet(isPresented: $showingTurtleneck) { TurtleneckSheet(target: noteID).environmentObject(library) }
        .safeAreaInset(edge: .trailing, spacing: 0) {
            if showingCaptions && (recording.isRecording || !live.lines.isEmpty) {
                HStack(spacing: 0) {
                    Divider()
                    LiveLecturePanel(noteID: noteID).frame(width: 300)
                }
                .background(.background)
            }
        }
        .inspector(isPresented: $showingAgent) {
            AgentPanel(noteID: noteID, title: savedTitle).inspectorColumnWidth(min: 300, ideal: 380, max: 600)
        }
        .alert(confirmingCleanUp == [noteID] ? "Clean up deleted items in this note?" : "Clean up deleted items in all notes?",
               isPresented: Binding(get: { confirmingCleanUp != nil }, set: { if !$0 { confirmingCleanUp = nil } }),
               presenting: confirmingCleanUp) { notes in
            Button("Clean Up", role: .destructive) {
                Task { await offScreen { await library.cleanUpDeleted(in: notes) { id in recording.sessions.first { $0.id == id }?.startedAt } } }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Deleted pages (with their PDFs and images), deleted blocks and text, deleted table rows and columns, and erased handwriting are removed for good. Replays will no longer show them being deleted. This can't be undone.")
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                let message = library.status.isEmpty ? (recording.isRecording ? recording.status : "") : library.status
                if !message.isEmpty {
                    Text(message).font(.caption).foregroundStyle(.secondary).padding(6).textSelection(.enabled)
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.pdf, .image, .movie, .audio] + ["pptx", "docx", "xlsx", "ppt", "doc", "odp", "hwpx", "webm"].compactMap { UTType(filenameExtension: $0) }) { result in
            if case .success(let url) = result {
                Task {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    await library.importFile(into: noteID, from: url)
                }
            }
        }
        // ⌫ / ⌘⌫ / ⌦: a selected picture first; ⌘⌫ / ⌦ otherwise delete the page under the pointer (asks; restorable from Deleted pages).
        .background(DeleteKeyMonitor { _, plain in
            if let delete = PageObjects.deleteSelected { delete(); return true }
            guard !plain, let id = hoveredPage, let page = pages.first(where: { $0.id == id && $0.deleted_at == nil }) else { return false }
            pageToDelete = page
            return true
        })
        .alert("Delete this page?", isPresented: Binding(get: { pageToDelete != nil }, set: { if !$0 { pageToDelete = nil } })) {
            Button("Delete", role: .destructive) {
                if let page = pageToDelete { Task { await library.deletePage(page.id, of: noteID) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The page is removed from the note. Replays of recordings made before now still show it.")
        }
        .task(id: library.pagesVersion) { await loadPages() }
        .task(id: title) {
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled { await rename() }
        }
        .onDisappear { Task { await rename() } }
        .onChange(of: widths) { UserDefaults.standard.set(widths, forKey: "inkWidths") }
        .onChange(of: colors) { UserDefaults.standard.set(colors, forKey: "inkColors") }
    }

    /// The writing tools in their own bar: tool, then colours and width for drawing tools, one click each.
    private var inkBar: some View {
        HStack(spacing: 8) {
            // Scrolls sideways in a narrow window instead of making the whole note wider than the window.
            ScrollView(.horizontal, showsIndicators: false) { inkTools.padding(.vertical, 1) }
            if !recording.isRecording, recording.replaySession == nil, !recording.sessions(noteID: noteID).isEmpty {
                ReplayBar(sessions: recording.sessions(noteID: noteID), compact: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private var inkTools: some View {
        HStack(spacing: 14) {
            // Icons only, as in Notability and GoodNotes; the name and shortcut show on hover.
            HStack(spacing: 2) {
                toolButton(.type, "character.cursor.ibeam", "Type", "1")
                toolButton(.pen, "pencil.tip", "Pen", "2")
                toolButton(.pencil, "pencil", "Pencil", "5")
                toolButton(.highlighter, "highlighter", "Highlighter", "4")
                toolButton(.shape, "rectangle", "Shapes", "7")
                toolButton(.eraser, "eraser", "Eraser", "3")
                toolButton(.lasso, "lasso", "Lasso: select, move, copy or read", "6")
            }
            .padding(2)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            if tool == .type {
                Divider().frame(height: 18)
                FormatBar()
            }
            if tool.drawing {
                Divider().frame(height: 18)
                if tool == .shape {
                    Menu {
                        ForEach(InkShape.allCases, id: \.self) { choice in
                            Button { shape = choice } label: {
                                Label(choice.label, systemImage: choice.symbol)
                            }
                        }
                    } label: {
                        Label(shape.label, systemImage: shape.symbol)
                            .labelStyle(.iconOnly)
                            .frame(width: 28, height: 24)
                    }
                    .menuStyle(.borderlessButton)
                    .help("Choose a shape")
                }
                HStack(spacing: 6) {
                    ForEach(tool.palette, id: \.hex) { swatch in
                        Button { colors[tool.rawValue] = swatch.hex } label: {
                            Image(nsImage: swatchImage(swatch.hex))
                                .padding(2)
                                .overlay { if color(tool) == swatch.hex { Circle().stroke(Color.ink, lineWidth: 2) } }
                        }
                        .buttonStyle(.plain)
                        .help(swatch.name)
                    }
                }
                Divider().frame(height: 18)
                Image(systemName: "lineweight").foregroundStyle(.secondary)
                Slider(value: Binding(get: { width(tool) }, set: { widths[tool.rawValue] = $0 }), in: tool.widths) {
                    Text("Width")
                }
                .labelsHidden()
                .frame(width: 110)
                .help("Width")
            }
        }
    }

    private func toolButton(_ choice: InkTool, _ symbol: String, _ name: LocalizedStringKey, _ key: String) -> some View {
        Button { tool = choice } label: {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: tool == choice ? .semibold : .regular))
                .frame(width: 30, height: 24)
                .foregroundStyle(tool == choice ? Color.white : Color.primary)
                .background(tool == choice ? Color.ink : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text(name) + Text(" (⌘\(key))"))
        .accessibilityLabel(Text(name))
        .accessibilityAddTraits(tool == choice ? .isSelected : [])
    }

    /// The page across the middle of the view (else the one nearest it).
    private var viewingPage: Int64? {
        let middle = viewport.midY
        return pageFrames.filter { $0.value.minY <= middle && $0.value.maxY >= middle }.first?.key
            ?? pageFrames.min { abs($0.value.midY - middle) < abs($1.value.midY - middle) }?.key
    }

    private func acceptTLS(_ references: [TLSItemReference], approved: TLSItem? = nil, into target: Int64? = nil,
                           insertLink: ((Block) async -> Bool)? = nil) -> Bool {
        guard let courseID = tlsCourseID, references.count == 1, let reference = references.first,
              let item = approved ?? TLSStore.shared.item(reference, in: courseID), item.reference.courseID == courseID, item.unavailable == nil,
              TLSImporter.shared.working == nil else { return false }
        let keep: LectureKeep
        if case .file(let file) = item, file.isVideo { keep = .video }
        else { keep = tlsLectureKeep == LectureKeep.audio.rawValue ? .audio : .transcript }
        Task {
            let importer = TLSImporter.shared
            if let target {
                guard library.children(of: noteID).contains(where: { $0.id == target }) else {
                    importer.problem = String(localized: "This note is no longer in the repository.")
                    return
                }
                await importer.bring(item, into: target, keep: keep, library: library, recording: recording)
            } else {
                // The new note's card appears on the repository's first page by itself (core `cards::sync`).
                _ = await importer.newNote(for: item, inside: noteID, keep: keep, library: library, recording: recording)
            }
        }
        return true
    }

    private func pageRow(_ page: PageInfo) -> some View {
        PageView(noteID: noteID, page: page, tool: tool, lineWidth: width(tool), color: color(tool), inkShape: shape,
                 importPDF: { importing = true }, acceptsTLS: tlsCourseID != nil, onTLSDrop: { acceptTLS($0, into: $1, insertLink: $2) })
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { pageFrames[page.id] = $0 }
            .onDisappear { pageFrames[page.id] = nil }
            // Where you are and where the AI is: a quiet frame for the page in view (while the AI panel is open), and a
            // coloured one with the AI's name on the page it is reading or editing.
            .overlay {
                if let ai = agents.working[noteID], ai.page == page.id {
                    RoundedRectangle(cornerRadius: 6).stroke(Color.purple, lineWidth: 3).padding(-4).allowsHitTesting(false)
                } else if showingAgent, viewingPage == page.id {
                    RoundedRectangle(cornerRadius: 6).stroke(Color.ink.opacity(0.45), lineWidth: 2).padding(-4).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topLeading) {
                if let ai = agents.working[noteID], ai.page == page.id {
                    Label(String(localized: "\(ai.agent) is working here"), systemImage: "sparkles")
                        .font(.caption.weight(.semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.purple, in: Capsule()).offset(x: 8, y: -12)
                } else if showingAgent, viewingPage == page.id {
                    Label("You're here", systemImage: "eye")
                        .font(.caption.weight(.semibold)).foregroundStyle(Color.ink)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.regularMaterial, in: Capsule()).offset(x: 8, y: -12)
                }
            }
            .overlay(alignment: .topTrailing) {
                if let ai = agents.working[noteID], ai.page == page.id {
                    AIWorkCursor(agent: ai.agent)
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
            // A page added later in the recording shows faintly until the replay reaches it.
            .opacity(page.upcoming(at: moment) ? 0.3 : 1)
            .overlay {
                if page.upcoming(at: moment), let added = page.created_at {
                    // Clicking a page added later plays from when it was added.
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture { recording.jump(toClock: Double(added) / 1000, noteID: noteID) }
                        .help("Play from when this page was added")
                }
            }
            .overlay {
                if flashed == page.id {
                    RoundedRectangle(cornerRadius: 4).stroke(Color.ink, lineWidth: 3).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topLeading) {
                if let boxes = findBoxes[page.id], !boxes.isEmpty { FindHighlights(boxes: boxes) }
            }
            .overlay(alignment: .topTrailing) {
                if hoveredPage == page.id && !page.upcoming(at: moment) {
                    // The page's actions, findable without knowing about right-click.
                    HStack(spacing: 6) {
                        Button { pageToDelete = page } label: { Image(systemName: "trash.circle.fill").font(.title2) }
                            .buttonStyle(.plain).foregroundStyle(.red.opacity(0.8)).help("Delete page…")
                        Menu { pageActions(page) } label: { Image(systemName: "ellipsis.circle.fill").font(.title2) }
                            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                            .foregroundStyle(.secondary).help("Page actions")
                    }
                    .padding(8)
                }
            }
            .onHover { hoveredPage = $0 ? page.id : (hoveredPage == page.id ? nil : hoveredPage) }
            .contextMenu { pageActions(page) }
    }

    @ViewBuilder private func pageActions(_ page: PageInfo) -> some View {
        Button("See all pages") { showingPages = true }
        Divider()
        Button("Move up") { Task { await library.movePage(page, from: noteID, to: noteID, at: page.position - 1) } }
            .disabled(page.position == 0)
        Button("Move down") { Task { await library.movePage(page, from: noteID, to: noteID, at: page.position + 1) } }
            .disabled(page.position >= pages.count - 1)
        Button("Rotate right") { Task { await library.rotatePage(page, of: noteID) } }
            .disabled(page.mime_type != "application/pdf" && page.mime_type != "image/png" && page.mime_type != "image/jpeg")
        Menu("Move to note") {
            ForEach(library.notes.filter { $0.id != noteID && $0.deleted_at == nil }) { target in
                Button(target.title) { Task { await library.movePage(page, from: noteID, to: target.id, at: target.page_count) } }
            }
        }
        Button("Export page…") { Task { await library.exportPage(page, of: noteID) } }
        Divider()
        Button("Delete page…", role: .destructive) { pageToDelete = page }
    }

    /// Scrolls to the page a search found, once the page list has it, and outlines the page for a moment.
    static let zoomRange = 0.5...2.0

    /// The column grows with zoom but never past the window, so pages never scroll sideways.
    private var columnWidth: CGFloat {
        let wanted = 760 * zoom * pinch
        guard viewport.width > 0 else { return wanted }
        return min(wanted, max(320, viewport.width - 64))
    }

    private func setZoom(_ value: Double) {
        zoom = min(max((value * 10).rounded() / 10, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
    }

    private func reveal(_ proxy: ScrollViewProxy) {
        guard let target = library.reveal, target.note == noteID,
              pages.contains(where: { $0.id == target.page && $0.deleted_at == nil }) else { return }
        library.reveal = nil
        let shown = target.matches.filter { id in pages.contains { $0.id == id && $0.deleted_at == nil } }
        if shown.count > 1 || !target.query.isEmpty {
            finding = PageTarget(note: noteID, page: target.page, matches: shown, query: target.query)
            findIndex = shown.firstIndex(of: target.page) ?? 0
        }
        show(target.page, proxy)
    }

    /// Moves to the next (or previous) page with the searched text, wrapping around.
    private func step(_ by: Int, _ proxy: ScrollViewProxy) {
        guard let finding, !finding.matches.isEmpty else { return }
        findIndex = (findIndex + by + finding.matches.count) % finding.matches.count
        show(finding.matches[findIndex], proxy)
    }

    private func show(_ page: Int64, _ proxy: ScrollViewProxy) {
        withAnimation { proxy.scrollTo(page, anchor: .top) }
        flashed = page
        if let query = finding?.query, !query.isEmpty, let info = pages.first(where: { $0.id == page }), findBoxes[page] == nil {
            Task {
                let boxes = await library.locate(query, on: info, in: noteID)
                if finding?.query == query { findBoxes[page] = boxes }
            }
        }
        Task {
            // Pages above it may have changed height as they rendered: land on it again.
            try? await Task.sleep(for: .milliseconds(400))
            proxy.scrollTo(page, anchor: .top)
            try? await Task.sleep(for: .seconds(1.6))
            withAnimation { if flashed == page { flashed = nil } }
        }
    }

    private func width(_ tool: InkTool) -> Double {
        widths[tool.rawValue].map { min(max($0, tool.widths.lowerBound), tool.widths.upperBound) } ?? tool.defaultWidth
    }

    private func color(_ tool: InkTool) -> String {
        colors[tool.rawValue].flatMap { hex in tool.palette.first { $0.hex == hex }?.hex } ?? tool.palette[0].hex
    }

    /// Runs work that rewrites pages' rows while the pages are off screen, so an open page can't save over it.
    private func offScreen(_ work: () async -> Void) async {
        cleaningUp = true
        defer { cleaningUp = false }
        // Let the pages just taken off screen finish saving first.
        try? await Task.sleep(for: .milliseconds(300))
        while library.savesInFlight > 0 { try? await Task.sleep(for: .milliseconds(100)) }
        await work()
    }

    private func loadPages() async {
        do {
            pages = try JSONDecoder().decode([PageInfo].self, from: Data(await core(["note-pages", "\(noteID)"]).utf8))
            if !pages.contains(where: { $0.deleted_at == nil }) { await library.addBlankPage(to: noteID) }
        } catch { library.status = String(localized: "Pages could not be loaded: \(error.localizedDescription)") }
    }

    private func rename() async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != savedTitle else { return }
        savedTitle = trimmed
        await library.rename(noteID, to: trimmed)
    }
}

/// A non-invasive cursor/marker for streamed assistant tool calls. It never moves the user's real pointer.
private struct AIWorkCursor: View {
    let agent: String
    @State private var pulsing = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "cursorarrow.click.2")
                .font(.caption.weight(.semibold))
                .scaleEffect(pulsing ? 1.12 : 0.9)
            ProgressView().controlSize(.mini)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.purple.opacity(0.92), in: Capsule())
        .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
        .accessibilityLabel(Text("\(agent) is working on this page"))
        .onAppear {
            withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { pulsing = true }
        }
    }
}

/// A filled circle in the colour. A drawn image rather than a symbol: toolbars and menus tint symbols one colour.
func swatchImage(_ hex: String) -> NSImage {
    let colour = rgb(hex).map { NSColor(red: $0.red, green: $0.green, blue: $0.blue, alpha: 1) } ?? .black
    let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
        colour.setFill()
        NSBezierPath(ovalIn: rect.insetBy(dx: 1.5, dy: 1.5)).fill()
        NSColor.black.withAlphaComponent(0.15).setStroke()
        NSBezierPath(ovalIn: rect.insetBy(dx: 1.5, dy: 1.5)).stroke()
        return true
    }
    image.isTemplate = false
    return image
}

func clock(_ seconds: Double) -> String {
    let total = Int(seconds)
    return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
                         : String(format: "%d:%02d", total / 60, total % 60)
}

// MARK: - Page

/// Each page's height when last shown. A page scrolled back into view keeps it until it has loaded again, so the
/// pages above do not change size under the reader (at the end of a note that pulled the view back down).
@MainActor private var shownHeights: [Int64: CGFloat] = [:]

/// One page: a PDF or image if it has one, its text blocks, and an ink layer over all of it.
/// Text and ink load once; the PDF/image bitmap is dropped when the page scrolls away.
struct PageView: View {
    let noteID: Int64
    let page: PageInfo
    let tool: InkTool
    let lineWidth: Double
    let color: String
    let inkShape: InkShape
    let importPDF: () -> Void
    let acceptsTLS: Bool
    let onTLSDrop: ([TLSItemReference], Int64?, ((Block) async -> Bool)?) -> Bool
    @EnvironmentObject private var recording: RecordingController
    @EnvironmentObject private var library: NoteLibrary
    @State private var blocks: [Block] = []
    @State private var ink = InkDocument(width: 1024, height: 1365)
    /// Blank pages keep their ink as the page body; PDF and image pages keep it in an `ink` block.
    @State private var inkInPage = false
    @State private var inkRowID: Int64?
    /// What the lasso read, shown until dismissed.
    @State private var lassoText: String?
    @State private var hasImage = false
    @State private var image: NSImage?
    /// Height over width of the image, kept when the image is dropped off screen so the page keeps its size.
    @State private var imageRatio: Double?
    @State private var editingTextIndex: Int?
    @State private var imageText = ""
    @FocusState private var imageTextFocused: Bool
    @State private var legacyText: String?
    @State private var loaded = false
    @State private var saved: ([Block], InkDocument)?
    @State private var saving = false
    @State private var visible = false
    @State private var blockFrames: [UUID: CGRect] = [:]
    @State private var tlsTargeted = false
    @State private var problem: String?
    @State private var importingMedia = false
    @State private var selectedObject: UUID?
    @State private var shownWidth: CGFloat = 0
    @Environment(\.undoManager) private var undoManager
    /// The page as it last was, so a change that is not typing (a stroke, an erase, a picture moved, resized or
    /// deleted, a block deleted or moved) can be undone with ⌘Z. Typing has the text view's own undo.
    @State private var lastState: (blocks: [Block], strokes: [InkStroke])?
    /// Set while an undo or redo puts the page back, so that change is not recorded again.
    @State private var restoring = false

    /// What an undo step covers: everything about the page except the words typed in it.
    private struct Shape: Equatable {
        struct Item: Equatable { let id: UUID; let kind: Block.Kind; let deletedAt: Date?; let placement: Placement?; let checked: Bool }
        let items: [Item]
        let strokes: [InkStroke]
    }

    private func shape(_ blocks: [Block], _ strokes: [InkStroke]) -> Shape {
        Shape(items: blocks.map { .init(id: $0.id, kind: $0.kind, deletedAt: $0.deletedAt, placement: $0.placement, checked: $0.checked) }, strokes: strokes)
    }

    private func recordUndo() {
        defer { lastState = (blocks, ink.strokes) }
        guard loaded, let last = lastState else { return }
        if restoring { restoring = false; return }
        guard shape(last.blocks, last.strokes) != shape(blocks, ink.strokes) else { return }
        let now = (blocks, ink.strokes)
        Undo.record(String(localized: "Change"), in: undoManager, undo: { putBack(last) }, redo: { putBack(now) })
    }

    /// Puts the page's shape back as it was, keeping the words typed since in blocks that are still there.
    private func putBack(_ state: (blocks: [Block], strokes: [InkStroke])) {
        let current = Dictionary(blocks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        restoring = true
        blocks = state.blocks.map { old in
            guard let now = current[old.id] else { return old }
            var kept = old
            (kept.text, kept.charTimes, kept.charStarts, kept.cells, kept.style) = (now.text, now.charTimes, now.charStarts, now.cells, now.style)
            return kept
        }
        ink.strokes = state.strokes
        selectedObject = nil
    }

    /// Lowest edge of the page's floating pictures and embeds, in page units: the page grows to hold them.
    private var objectsBottom: Double {
        blocks.filter { $0.kind == .embed && $0.deletedAt == nil }.compactMap(\.placement)
            .map { $0.y + ($0.height ?? $0.width * 0.75) + 40 }.max() ?? 0
    }

    /// Where a newly added picture goes: under the ones already on the page.
    private func newPlacement() -> Placement {
        let below = blocks.filter { $0.kind == .embed && $0.deletedAt == nil }.compactMap(\.placement)
            .map { $0.y + ($0.height ?? $0.width * 0.75) + 24 }.max()
        return Placement(x: 48, y: below ?? 60, width: min(600, ink.width - 96))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            imageContent
            pageBodyContent
            Button { importingMedia = true } label: { Label("Add image or video element", systemImage: "photo.on.rectangle") }
                .font(.caption).buttonStyle(.plain).foregroundStyle(.secondary).padding(.horizontal, hasImage ? 24 : 48).padding(.bottom, 12)
            problemContent
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(minHeight: shownWidth > 0 ? objectsBottom * shownWidth / ink.width : 0, alignment: .top)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { shownWidth = $0 }
        .frame(height: loaded ? nil : shownHeights[page.id], alignment: .top)
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { if loaded { shownHeights[page.id] = $0 } }
        .background(.white)
        .overlay(alignment: .topLeading) { objectsOverlay }
        .overlay { inkOverlay }
        .coordinateSpace(name: page.id)
        .onPreferenceChange(TLSBlockFrames.self) { blockFrames = $0 }
        .dropDestination(for: TLSItemReference.self, action: dropTLS) { tlsTargeted = $0 && acceptsTLS && loaded }
        .dropDestination(for: RepositoryBlockDrag.self, action: dropBlocks)
        .overlay {
            if tlsTargeted {
                RoundedRectangle(cornerRadius: 4).strokeBorder(Color.ink, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .environment(\.colorScheme, .light) // paper stays white with dark ink in dark mode
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
        .contextMenu {
            Button("Add image or video element…") { importingMedia = true }
            if hasImage { Button("Add text below") { blocks.append(Block()) } }
            if hasImage { Button("Copy page text") { Task { await copyPageText() } } }
        }
        .alert(lassoText?.isEmpty == false ? "Text in the selection" : "No text found in the selection",
               isPresented: Binding(get: { lassoText != nil }, set: { if !$0 { lassoText = nil } }),
               presenting: lassoText) { text in
            if !text.isEmpty {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                Button("Add as text block") { blocks.append(Block(kind: .paragraph, text: text)) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { text in Text(text) }
        .onChange(of: image) { if let image, image.size.width > 0 { imageRatio = image.size.height / image.size.width } }
        .fileImporter(isPresented: $importingMedia, allowedContentTypes: [.image, .movie]) { result in
            Task { @MainActor in
                do {
                    let url = try result.get()
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let asset = try await core(["media-import", url.path]).trimmingCharacters(in: .whitespacesAndNewlines)
                    var added = Block(kind: .embed, text: "asset:" + asset)
                    added.placement = newPlacement()
                    blocks.append(added)
                    selectedObject = added.id
                } catch { problem = String(localized: "Media could not be added: \(error.localizedDescription)") }
            }
        }
        .onChange(of: tool) { if tool != .type { selectedObject = nil } }
        .onChange(of: imageTextFocused) { if !imageTextFocused { finishImageText() } }
        .onChange(of: tool) { if tool != .type { imageTextFocused = false } }
        .onAppear { visible = true; Task { await load() } }
        .onChange(of: library.assistantEdits) {
            // An assistant changed this page: show its version (see `followAssistantEdits`).
            guard loaded, library.assistantEdits.pages.contains(page.id) else { return }
            loaded = false
            saved = nil
            Task { await load() }
        }
        .onDisappear {
            pageDisappeared()
        }
        .task(id: SaveKey(blocks: blocks, ink: ink)) {
            recordUndo()
            guard loaded else { return }
            try? await Task.sleep(for: .milliseconds(800))
            if !Task.isCancelled { await save() }
        }
    }

    private var displayedBlocks: [Block] {
        blocks.filter { $0.deletedAt == nil && blockFrames[$0.id]?.isEmpty == false }
    }

    private func blockFollowing(_ point: CGPoint) -> UUID? {
        displayedBlocks.first { block in blockFrames[block.id].map { point.y < $0.midY } ?? false }?.id
    }

    private func dropBlocks(_ items: [RepositoryBlockDrag], at point: CGPoint) -> Bool {
        guard loaded, library.repositories[noteID] != nil, recording.replaySession == nil,
              items.count == 1, let drag = items.first, drag.pageID == page.id else { return false }
        let visible = Set(displayedBlocks.map(\.id))
        let ids = Set(drag.ids)
        guard !ids.isEmpty, ids.isSubset(of: visible) else { return false }
        return moveBlocks(ids, before: blockFollowing(point), in: &blocks)
    }

    private func dropTLS(_ items: [TLSItemReference], at point: CGPoint) -> Bool {
        guard acceptsTLS, loaded, page.deleted_at == nil else { return false }
        if let link = displayedBlocks.first(where: {
            $0.kind == .page && blockFrames[$0.id]?.contains(point) == true
        }), let target = link.pageID, library.parent(of: target) == noteID {
            return onTLSDrop(items, target, nil)
        }
        let below = blockFollowing(point)
        return onTLSDrop(items, nil) { link in
            guard visible, loaded, library.selection == .note(noteID) else { return false }
            let index = below.flatMap { id in blocks.firstIndex { $0.id == id } } ?? blocks.endIndex
            blocks.insert(link, at: index)
            await save()
            return true
        }
    }

    private func beginImageText(at location: CGPoint, width: CGFloat) {
        guard width > 0 else { return }
        finishImageText()
        let scale = width / ink.width
        let x = min(max(location.x / scale, 0), max(0, ink.width - 160 / scale))
        let y = max(location.y / scale, 0)
        if let index = ink.textEvents.indices.reversed().first(where: {
            let event = ink.textEvents[$0]
            return x >= event.x - 10 && x <= event.x + min(ink.width - event.x, max(40, Double(event.text.count) * 14))
                && abs(event.y - y) < 30
        }) {
            editingTextIndex = index
            imageText = ink.textEvents[index].text
        } else {
            ink.textEvents.append(InkTextEvent(text: "", x: x, y: y, charTimes: []))
            editingTextIndex = ink.textEvents.count - 1
            imageText = ""
        }
        DispatchQueue.main.async { imageTextFocused = true }
    }

    private func updateImageText() {
        guard let index = editingTextIndex, ink.textEvents.indices.contains(index) else { return }
        let old = ink.textEvents[index]
        let common = zip(old.text, imageText).prefix { $0 == $1 }.count
        let times = Array(old.charTimes.prefix(common)) + Array(repeating: recording.timelineNow().timeIntervalSince1970, count: max(0, imageText.count - common))
        ink.textEvents[index] = InkTextEvent(text: imageText, x: old.x, y: old.y, charTimes: times)
    }

    private func finishImageText() {
        if let index = editingTextIndex, ink.textEvents.indices.contains(index), ink.textEvents[index].text.isEmpty {
            ink.textEvents.remove(at: index)
        }
        editingTextIndex = nil
    }

    private func pageDisappeared() {
        visible = false
        finishImageText()
        image = nil
        Task { await save() }
    }

    private func imageTextEditor(_ event: InkTextEvent, scale: CGFloat, availableWidth: CGFloat) -> some View {
        TextField("Type on page", text: $imageText, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(size: 24 * scale))
            .foregroundStyle(.black)
            .frame(width: max(100, availableWidth - event.x * scale - 8), alignment: .leading)
            .offset(x: event.x * scale, y: event.y * scale)
            .focused($imageTextFocused)
            .onSubmit { imageTextFocused = false }
            .onChange(of: imageText) { updateImageText() }
    }

    @ViewBuilder private var legacyTextContent: some View {
        if let legacyText { Text(legacyText).textSelection(.enabled) }
    }

    @ViewBuilder private var problemContent: some View {
        if let problem { Text(problem).font(.caption).foregroundStyle(.red).padding(8) }
    }

    @ViewBuilder private var pageBlockEditor: some View {
        if !hasImage || !blocks.isEmpty {
            BlockEditor(noteID: noteID, blocks: $blocks, importPDF: importPDF,
                        repositoryPage: library.repositories[noteID] != nil ? page.id : nil)
        }
    }

    @ViewBuilder private var imageContent: some View {
        if hasImage {
            Color.white
                .aspectRatio(ink.width / max(imageHeight, 1), contentMode: .fit)
                .overlay { if let image { Image(nsImage: image).resizable() } }
                .overlay { imageInteraction }
        }
    }

    private var pageBodyContent: some View {
        ZStack(alignment: .topLeading) {
            if !hasImage {
                Color.clear.aspectRatio(ink.width / ink.height, contentMode: .fit)
            }
            VStack(alignment: .leading, spacing: 8) {
                legacyTextContent
                pageBlockEditor
            }
            .padding(hasImage ? 24 : 48)
        }
    }

    @ViewBuilder private var objectsOverlay: some View {
        if loaded { PageObjects(blocks: $blocks, pageWidth: ink.width, interactive: tool == .type, selected: $selectedObject) }
    }

    @ViewBuilder private var inkOverlay: some View {
        if loaded {
            InkLayer(document: $ink, tool: tool, lineWidth: lineWidth, color: color, shape: inkShape,
                     onLasso: lassoAction, editingTextIndex: editingTextIndex)
        }
    }

    private var imageInteraction: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                if tool == .type && loaded {
                    Color.clear.contentShape(Rectangle())
                        .gesture(SpatialTapGesture().onEnded { tap in
                            beginImageText(at: tap.location, width: geometry.size.width)
                        })
                }
                if let index = editingTextIndex, ink.textEvents.indices.contains(index) {
                    imageTextEditor(ink.textEvents[index], scale: geometry.size.width / ink.width,
                                    availableWidth: geometry.size.width)
                }
            }
        }
    }

    /// Read when asked: recognition may finish after the page loaded.
    private func copyPageText() async {
        struct Row: Decodable { let kind: String; let content: String }
        let rows = (try? JSONDecoder().decode([Row].self, from: Data(await core(["block-dump", "\(page.id)"]).utf8))) ?? []
        guard let text = rows.first(where: { $0.kind == "pagetext" }).flatMap({ Data(base64Encoded: $0.content) })
                .map({ String(decoding: $0, as: UTF8.self) }), !text.isEmpty else {
            library.status = String(localized: "No text has been recognized on this page yet.")
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        library.status = String(localized: "Copied the page's text.")
    }

    private func lassoAction(_ action: LassoAction, _ loop: [InkPoint]) {
        switch action {
        case .readText: readLasso(loop)
        case .copyPicture, .addPicture:
            guard let picture = lassoPicture(loop, ink: ink, page: hasImage ? image : nil, pageHeight: imageHeight, asShown: true),
                  let png = NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:]) else { return }
            if action == .copyPicture {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setData(png, forType: .png)
                library.status = String(localized: "Copied the selection as a picture.")
                return
            }
            Task { @MainActor in
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-lasso-\(UUID().uuidString).png")
                defer { try? FileManager.default.removeItem(at: url) }
                do {
                    try png.write(to: url)
                    let asset = try await core(["media-import", url.path]).trimmingCharacters(in: .whitespacesAndNewlines)
                    var added = Block(kind: .embed, text: "asset:" + asset)
                    added.placement = newPlacement()
                    blocks.append(added)
                } catch { problem = String(localized: "Media could not be added: \(error.localizedDescription)") }
            }
        }
    }

    private func readLasso(_ loop: [InkPoint]) {
        guard let picture = lassoPicture(loop, ink: ink, page: hasImage ? image : nil, pageHeight: imageHeight) else { return }
        // The first recognition after installing compiles Apple's model, which can take most of a minute.
        library.status = String(localized: "Reading text in the selection…")
        Task {
            defer { library.status = "" }
            lassoText = await Task.detached(priority: .userInitiated) {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-lasso-\(UUID().uuidString).png")
                defer { try? FileManager.default.removeItem(at: url) }
                guard let png = NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:]),
                      (try? png.write(to: url)) != nil else { return "" }
                return (try? recognizeInHelper(fileAt: url, pdf: false)) ?? ""
            }.value
        }
    }

    private struct SaveKey: Equatable { let blocks: [Block]; let ink: InkDocument }

    /// Height of the PDF/image area in ink coordinates.
    private var imageHeight: Double {
        guard let image, image.size.width > 0 else { return ink.width * (imageRatio ?? 1.294) }
        return ink.width * image.size.height / image.size.width
    }

    private func load() async {
        if loaded {
            if hasImage, image == nil { image = try? await loadImage() }
            return
        }
        do {
            struct Row: Decodable { let id: Int64; let kind: String; let content: String }
            let rows = try JSONDecoder().decode([Row].self, from: Data(await core(["block-dump", "\(page.id)"]).utf8))
            var loadedBlocks: [Block] = []
            for row in rows {
                guard let data = Data(base64Encoded: row.content) else { continue }
                if row.kind == "ink" {
                    if let document = try? JSONDecoder().decode(InkDocument.self, from: data) { ink = onClock(document); inkRowID = row.id }
                } else if row.kind == "pagetext" {
                    continue // recognized text: its own row, kept by the core, read by `copyPageText`
                } else {
                    loadedBlocks.append(Block.decode(rowID: row.id, kind: row.kind, content: data) { id in
                        recording.sessions.first { $0.id == id }?.startedAt
                    })
                }
            }
            if page.storage_kind == "external" || page.mime_type?.hasPrefix("image/") == true {
                hasImage = true
                image = try await loadImage()
                if inkRowID == nil, let image, image.size.width > 0 {
                    ink = InkDocument(width: 1024, height: 1024 * image.size.height / image.size.width + 400)
                }
            } else {
                let body = Data(base64Encoded: try await core(["note-read", "\(noteID)", "\(page.id)"])) ?? Data()
                if let document = try? JSONDecoder().decode(InkDocument.self, from: body), document.kind == "ink" {
                    ink = onClock(document)
                    inkInPage = true
                } else if let migrated = migrateEarlierPrototype(body) {
                    loadedBlocks += migrated
                    inkInPage = true
                } else if let image = NSImage(data: body) {
                    hasImage = true
                    self.image = image
                } else {
                    legacyText = String(decoding: body, as: UTF8.self)
                }
            }
            // Embeds without a place (older ones, ones an AI added) get one; that counts as an unsaved change.
            let placed = PageObjects.place(&loadedBlocks, pageWidth: ink.width)
            blocks = loadedBlocks
            saved = migratedPending || placed ? nil : (blocks, ink)
            loaded = true
        } catch { problem = String(localized: "This page could not be opened: \(error.localizedDescription)") }
    }

    @State private var migratedPending = false

    private func onClock(_ document: InkDocument) -> InkDocument {
        document.movedOntoClock { id in recording.sessions.first { $0.id == id }?.startedAt }
    }

    /// Pages written by the earlier one-document prototype hold `{"blocks":[…]}`; turn them into block rows.
    private func migrateEarlierPrototype(_ body: Data) -> [Block]? {
        struct Earlier: Decodable { struct Item: Decodable { let kind: String; let text: String; let checked: Bool? }; let blocks: [Item] }
        guard let earlier = try? JSONDecoder().decode(Earlier.self, from: body) else { return nil }
        migratedPending = true
        return earlier.blocks.map { item in
            Block(kind: Block.Kind(rawValue: item.kind == "text" ? "paragraph" : item.kind) ?? .paragraph,
                  text: item.text, checked: item.checked ?? false)
        }
    }

    /// Renders this page's PDF page or image. External files are copied out by the core, read, then deleted.
    private func loadImage() async throws -> NSImage? {
        guard page.storage_kind == "external" else {
            let body = Data(base64Encoded: try await core(["note-read", "\(noteID)", "\(page.id)"])) ?? Data()
            return NSImage(data: body).map { rotatedPageImage($0, degrees: page.rotation) }
        }
        if page.mime_type == "application/pdf", let asset = page.asset, let index = page.pdf_page {
            let key = "\(asset)#\(index)#\(page.rotation)" as NSString
            if let drawn = renderedPages.object(forKey: key) { return drawn }
            let document = try await SharedPDFs.document(asset) { url in _ = try await core(["note-copy", "\(noteID)", "\(page.id)", url.path]) }
            guard let pdf = document?.page(at: index) else { return nil }
            // Drawn off the main thread: a 1400-pixel render per page otherwise freezes scrolling and opening notes.
            let unsafe = UnsafeSendable(pdf), rotation = page.rotation
            let drawn = await Task.detached(priority: .userInitiated) { rotatedPageImage(renderPDFPage(unsafe.value), degrees: rotation) }.value
            renderedPages.setObject(drawn, forKey: key)
            return drawn
        }
        let ext = page.mime_type == "application/pdf" ? "pdf" : "asset"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-page-\(UUID().uuidString).\(ext)")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await core(["note-copy", "\(noteID)", "\(page.id)", url.path])
        if page.mime_type == "application/pdf" {
            // The document is held while drawing: a page whose document is gone renders blank.
            guard let document = PDFDocument(url: url), let pdf = document.page(at: 0) else { return nil }
            return rotatedPageImage(pageImage(pdf), degrees: page.rotation)
        }
        return NSImage(contentsOf: url).map { rotatedPageImage($0, degrees: page.rotation) }
    }

    private func pageImage(_ pdf: PDFPage) -> NSImage { renderPDFPage(pdf) }

    /// Saves text blocks (and ink) in one core call. Calls that arrive mid-save run again afterwards.
    private func save() async {
        guard loaded else { return }
        if let saved, saved.0 == blocks, saved.1 == ink { return }
        guard !saving else { return }
        saving = true
        library.savesInFlight += 1
        defer { saving = false; library.savesInFlight -= 1 }
        let snapshot = blocks
        let inkSnapshot = ink
        do {
            if inkInPage {
                _ = try await core(["note-ink-save", "\(noteID)", "\(page.id)"], body: JSONEncoder().encode(inkSnapshot))
            }
            struct Write: Encodable { let id: Int64?; let kind: String; let content: String }
            var rows = snapshot.map { Write(id: $0.rowID, kind: $0.kind.rawValue, content: $0.encoded()) }
            let keepInkRow = !inkInPage && (inkRowID != nil || !inkSnapshot.strokes.isEmpty || !inkSnapshot.textEvents.isEmpty)
            if keepInkRow {
                rows.append(Write(id: inkRowID, kind: "ink", content: String(decoding: try JSONEncoder().encode(inkSnapshot), as: UTF8.self)))
            }
            let ids = try JSONDecoder().decode([Int64].self, from: Data(await core(["block-sync", "\(page.id)"], body: JSONEncoder().encode(rows)).utf8))
            for (block, rowID) in zip(snapshot, ids) {
                if let index = blocks.firstIndex(where: { $0.id == block.id }) { blocks[index].rowID = rowID }
            }
            if keepInkRow { inkRowID = ids.last }
            if let saved, saved.1.strokes != inkSnapshot.strokes { library.handwritingChanged(on: page.id, in: noteID) }
            saved = (snapshot.map { block in var copy = block; copy.rowID = blocks.first { $0.id == block.id }?.rowID; return copy }, inkSnapshot)
            migratedPending = false
            problem = nil
        } catch { problem = String(localized: "Not saved: \(error.localizedDescription)") }
        // Edits made while saving.
        if let saved, saved.0 != blocks || saved.1 != ink { Task { await save() } }
    }
}

/// PDFs whose pages share one stored file, copied out of the private store once and kept open while their pages
/// show. The last few used stay open; each has one temporary copy, named by its stored file, overwritten when reopened.
@MainActor enum SharedPDFs {
    private static var open: [(asset: String, document: PDFDocument)] = []
    private static var loading: [String: Task<URL, Error>] = [:]

    static func document(_ asset: String, copy: @escaping @Sendable (URL) async throws -> Void) async throws -> PDFDocument? {
        if let index = open.firstIndex(where: { $0.asset == asset }) {
            let item = open.remove(at: index)
            open.append(item)
            return item.document
        }
        // Pages of one PDF appearing together wait for a single copy.
        let task = loading[asset] ?? Task {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-shared-\(asset)")
            try await copy(url)
            return url
        }
        loading[asset] = task
        let url = try await task.value
        loading[asset] = nil
        if let item = open.first(where: { $0.asset == asset }) { return item.document }
        guard let document = PDFDocument(url: url) else { return nil }
        open.append((asset, document))
        while open.count > 3 {
            let closed = open.removeFirst()
            try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("lapal-shared-\(closed.asset)"))
        }
        return document
    }
}

// MARK: - Blocks

private struct TLSBlockFrames: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]

    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct RepositoryBlockDrag: Codable, Transferable {
    let pageID: Int64
    let ids: [UUID]

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "com.lapal.mac.repository-block", conformingTo: .data))
    }
}

struct BlockEditor: View {
    let noteID: Int64
    @Binding var blocks: [Block]
    let importPDF: () -> Void
    let repositoryPage: Int64?
    @EnvironmentObject private var library: NoteLibrary
    @EnvironmentObject private var recording: RecordingController
    @Environment(\.undoManager) private var undoManager
    @State private var focus: FocusRequest?
    @State private var linkSelection = NoteLinkSelection()

    private var visibleLinks: [UUID] {
        blocks.compactMap { block in
            guard block.kind == .page, block.deletedAt == nil, let target = block.pageID,
                  library.notes.contains(where: { $0.id == target && $0.deleted_at == nil }) else { return nil }
            return block.id
        }
    }

    private func drag(_ id: UUID, selection: Set<UUID>) -> RepositoryBlockDrag? {
        guard let repositoryPage, recording.replaySession == nil else { return nil }
        return RepositoryBlockDrag(pageID: repositoryPage, ids: selection.contains(id) ? Array(selection) : [id])
    }

    var body: some View {
        let links = repositoryPage == nil ? [] : visibleLinks
        let selected = linkSelection.ids.intersection(links)
        // During replay only the block typed into last shows the cursor, like a real caret.
        let cursorBlock = recording.replaySession.flatMap { session in
            blocks.map { ($0.id, replayText($0, at: recording.replayMoment ?? session.startedAt)) }
                .filter { $0.1.cursor != nil }
                .max { $0.1.lastKeystroke < $1.1.lastKeystroke }?.0
        }
        VStack(alignment: .leading, spacing: 6) {
            ForEach($blocks) { $block in
                let id = block.id
                let focused = focus.flatMap { request in
                    request.id == id || block.cells.joined().contains { $0.id == request.id } ? request : nil
                }
                BlockRow(block: $block, noteID: noteID, focus: focused, showsCursor: cursorBlock == id,
                         number: listNumber(id),
                         onEdit: { edited(id, old: $0, new: $1) },
                         onCellEdit: { cellEdited(id, $0, $1, old: $2, new: $3) },
                         onCellMove: { cellMoved(id, $0, $1, $2) },
                         onReturn: { returned(id, at: $0) },
                         onArrow: { moved(id, $0, column: $1) },
                         onFocus: { focusEnd($0) },
                         onAction: { perform($0, on: id) },
                         onLinkSelect: repositoryPage != nil && recording.replaySession == nil ? {
                             linkSelection.click(id, in: links, modifiers: NSEvent.modifierFlags)
                         } : nil,
                         linkSelected: selected.contains(id),
                         blockDrag: drag(id, selection: selected))
                    .background {
                        if let repositoryPage, block.deletedAt == nil, block.placement == nil {
                            GeometryReader { geometry in
                                Color.clear.preference(key: TLSBlockFrames.self,
                                    value: [id: geometry.frame(in: .named(repositoryPage))])
                            }
                        }
                    }
            }
            // Clicking below the last block continues writing, as in Notion.
            Text(blocks.allSatisfy { $0.deletedAt != nil } ? "Type, or press / for commands" : " ")
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    linkSelection = NoteLinkSelection()
                    let last = blocks.last { $0.deletedAt == nil }
                    if last.map({ $0.kind != .paragraph || !$0.text.isEmpty }) ?? true { blocks.append(Block()) }
                    if let target = blocks.last(where: { $0.deletedAt == nil }) {
                        focus = FocusRequest(id: target.id, offset: target.text.count)
                    }
                }
        }
    }

    /// A change typed by the person: keeps one start and finish time per character for replay, then applies shortcuts.
    private func edited(_ id: UUID, old: String, new: String) {
        guard let index = blocks.firstIndex(where: { $0.id == id }),
              let full = wholeText(blocks[index], old: old, new: new) else { return }
        blocks[index] = timed(blocks[index], old: blocks[index].text, new: full)
        if let next = applyEdit(to: &blocks, at: index) { focus = FocusRequest(id: next, offset: 0) }
    }

    private func cellEdited(_ id: UUID, _ row: Int, _ column: Int, old: String, new: String) {
        guard let index = blocks.firstIndex(where: { $0.id == id }),
              blocks[index].cells.indices.contains(row), blocks[index].cells[row].indices.contains(column) else { return }
        let cell = blocks[index].cells[row][column]
        guard let full = wholeText(cell, old: old, new: new) else { return }
        blocks[index].cells[row][column] = timed(cell, old: cell.text, new: full)
    }

    /// The block's whole text after an edit of what it showed. During replay only the replayed part is shown (and
    /// edited); the rest is kept around the edit. Nil if the shown text can't be matched, so nothing is lost.
    private func wholeText(_ block: Block, old: String, new: String) -> String? {
        guard recording.replaySession != nil, old != block.text else { return new }
        let characters = Array(block.text)
        let shown = Array(replayOrder(block).prefix(old.count)).sorted()
        guard String(shown.map { characters[$0] }) == old else { return nil }
        return spliceVisibleEdit(full: block.text, shown: shown, old: old, new: new)
    }

    private func cellMoved(_ id: UUID, _ row: Int, _ column: Int, _ move: TableMove) {
        guard let index = blocks.firstIndex(where: { $0.id == id }),
              let target = tableStep(&blocks[index], row: row, column: column, move) else { return }
        focus = FocusRequest(id: target, offset: 0)
    }

    private func timed(_ block: Block, old: String, new: String) -> Block {
        var block = block
        block.text = new
        // Clock time, from the recorder or player while one runs, so any recording can replay this block.
        // Deleted characters are kept as ghosts so replay shows them typed and then deleted.
        recordEdit(&block, old: old, new: new, now: recording.timelineNow().timeIntervalSince1970,
                   unknown: block.writtenAt?.timeIntervalSince1970 ?? 0)
        if block.writtenAt == nil, !new.isEmpty { block.writtenAt = timelineClock() }
        return block
    }

    private func moved(_ id: UUID, _ direction: ArrowDirection, column: Int) -> Bool {
        guard let index = blocks.firstIndex(where: { $0.id == id }),
              let (target, offset) = arrowTarget(blocks, from: index, direction, column: column) else { return false }
        focus = FocusRequest(id: target, offset: offset)
        return true
    }

    /// 1, 2, 3… along a run of numbered blocks.
    private func listNumber(_ id: UUID) -> Int {
        guard let index = blocks.firstIndex(where: { $0.id == id }) else { return 1 }
        let above = blocks[..<index].filter { $0.deletedAt == nil }
        return above.reversed().prefix { $0.kind == .numbered }.count + 1
    }

    /// Return: runs the first / command, or starts a new block with the text after the cursor.
    private func returned(_ id: UUID, at visibleOffset: Int) {
        guard let index = blocks.firstIndex(where: { $0.id == id }) else { return }
        let offset = recording.visibleCharacters(blocks[index]).map { visibleToFull(visibleOffset, shown: $0) } ?? visibleOffset
        if blocks[index].kind == .paragraph, let first = slashMatches(blocks[index].text)?.first {
            perform(.command(first), on: id)
        } else if blocks[index].kind == .paragraph, let rows = markdownTable(blocks[index].text) {
            makeTableBlock(index, rows: rows)
        } else if let next = splitBlock(&blocks, at: index, offset: offset) {
            focus = FocusRequest(id: next, offset: 0)
        }
    }

    /// Turns block `index` into a table (from markdown rows, or an empty 3×2) and puts the cursor in it.
    private func makeTableBlock(_ index: Int, rows: [[String]]?) {
        blocks[index].convert(to: .table, consuming: blocks[index].text.count)
        blocks[index].cells = rows.map { makeTable($0) } ?? makeTable()
        if let cell = rows == nil ? blocks[index].cells.first?.first : blocks[index].cells.last?.first {
            focus = FocusRequest(id: cell.id, offset: 0)
        }
    }

    /// Puts the cursor at the end of a block or table cell (clicking text during replay to edit it).
    private func focusEnd(_ id: UUID) {
        linkSelection = NoteLinkSelection()
        let text = blocks.first { $0.id == id }?.text ?? blocks.flatMap { $0.cells.joined() }.first { $0.id == id }?.text ?? ""
        focus = FocusRequest(id: id, offset: text.count)
    }

    private func actionBlocks(_ id: UUID) -> Set<UUID> {
        let selected = linkSelection.ids.intersection(visibleLinks)
        return selected.contains(id) ? selected : [id]
    }

    private func perform(_ action: BlockRow.Action, on id: UUID) {
        guard let index = blocks.firstIndex(where: { $0.id == id }) else { return }
        switch action {
        case .command(let command):
            // A typed /command is kept with the block for replay rather than deleted.
            let slash = blocks[index].kind == .paragraph && blocks[index].text.hasPrefix("/") ? blocks[index].text.count : 0
            switch command {
            case "page":
                Task {
                    guard let child = await library.create(parent: noteID),
                          let at = blocks.firstIndex(where: { $0.id == id }) else { return }
                    blocks[at].convert(to: .page, consuming: slash)
                    blocks[at].pageID = child
                    library.selection = .note(child)
                }
            case "pdf":
                blocks[index].convert(to: .paragraph, consuming: slash)
                importPDF()
            case "divider":
                focus = FocusRequest(id: insertDivider(&blocks, at: index), offset: 0)
            case "table":
                makeTableBlock(index, rows: nil)
            default:
                if let kind = Block.Kind(rawValue: command), kind != blocks[index].kind || slash > 0 {
                    blocks[index].convert(to: kind, consuming: slash)
                }
                focus = FocusRequest(id: id, offset: blocks[index].text.count)
            }
        case .turnInto(let kind, let start, let end):
            let shown = recording.visibleCharacters(blocks[index])
            let full = { (offset: Int) in shown.map { visibleToFull(offset, shown: $0) } ?? offset }
            let made = turnIntoBlock(&blocks, at: index, from: full(start), to: full(end), kind: kind)
            if let at = blocks.firstIndex(where: { $0.id == made }) { focus = FocusRequest(id: made, offset: blocks[at].text.count) }
        case .moveUp, .moveDown:
            let selected = actionBlocks(id)
            let visibleNotes = Set(visibleLinks)
            let visible = Set(blocks.filter { block in
                block.deletedAt == nil && block.placement == nil &&
                    (repositoryPage == nil || block.kind != .page || visibleNotes.contains(block.id))
            }.map(\.id))
            let down: Bool
            if case .moveDown = action { down = true } else { down = false }
            stepBlocks(selected, visible: visible, down: down, in: &blocks)
        case .delete:
            let selected = actionBlocks(id)
            var notes: Set<Int64> = []
            for at in blocks.indices where selected.contains(blocks[at].id) {
                if let child = library.repositoryChild(for: blocks[at], in: noteID) {
                    notes.insert(child)
                } else {
                    // Kept, hidden, so replays before now still show it.
                    blocks[at].deletedAt = timelineClock()
                }
            }
            if !notes.isEmpty {
                // The links follow the notes' trash state, so restoring them reveals the original blocks.
                let ids = notes.sorted()
                Task { await library.trashSelection(ids, repository: noteID, undoManager: undoManager) }
            }
            linkSelection = NoteLinkSelection()
            if let above = liveIndex(before: index, in: blocks) {
                focus = FocusRequest(id: blocks[above].id, offset: blocks[above].text.count)
            }
        case .toggleCheck where blocks[index].kind == .todo:
            blocks[index].checked.toggle()
            blocks[index].checkedAt = blocks[index].checked ? timelineClock() : nil
        case .focusAt(let offset):
            focus = FocusRequest(id: id, offset: offset)
        case .duplicate:
            let selected = actionBlocks(id)
            if selected.count > 1 {
                let copies = blocks.filter { selected.contains($0.id) }.map(duplicate)
                guard let last = blocks.lastIndex(where: { selected.contains($0.id) }) else { return }
                blocks.insert(contentsOf: copies, at: last + 1)
            } else {
                let copy = duplicate(blocks[index])
                blocks.insert(copy, at: index + 1)
                focus = FocusRequest(id: copy.id, offset: copy.text.count)
            }
        case .backspaceAtStart:
            if let (target, offset) = mergeBackward(&blocks, at: index) { focus = FocusRequest(id: target, offset: offset) }
        default: break
        }
    }
}

private struct BlockRow: View {
    enum Action { case command(String), moveUp, moveDown, delete, backspaceAtStart, toggleCheck, duplicate, focusAt(Int), turnInto(Block.Kind, Int, Int) }

    @Binding var block: Block
    let noteID: Int64
    let focus: FocusRequest?
    let showsCursor: Bool
    let number: Int
    let onEdit: (String, String) -> Void
    let onCellEdit: (Int, Int, String, String) -> Void
    let onCellMove: (Int, Int, TableMove) -> Void
    let onReturn: (Int) -> Void
    let onArrow: (ArrowDirection, Int) -> Bool
    let onFocus: (UUID) -> Void
    let onAction: (Action) -> Void
    let onLinkSelect: (() -> Void)?
    let linkSelected: Bool
    let blockDrag: RepositoryBlockDrag?
    @EnvironmentObject private var library: NoteLibrary
    @EnvironmentObject private var recording: RecordingController
    @State private var hovering = false
    @State private var subpagePreview = ""
    @State private var subpagePicture: NSImage?

    /// The replayed moment, or nil while editing.
    private var moment: Date? { recording.replaySession == nil ? nil : recording.replayMoment }
    private var shownKind: Block.Kind { block.shown(at: moment).kind }
    /// During replay the block being edited shows its live text; the rest show the replayed moment.
    private var replaying: Bool { moment != nil && focus?.id != block.id }

    private var hiddenRepositoryLink: Bool {
        guard library.repositories[noteID] != nil, block.kind == .page, let id = block.pageID else { return false }
        guard let target = library.notes.first(where: { $0.id == id }) else { return true }
        guard let deletedAt = target.deleted_at else { return false }
        return moment.map { Double(deletedAt) <= $0.timeIntervalSince1970 * 1000 } ?? true
    }

    var body: some View {
        // In replay a block shows from when it was made until it was deleted; while editing, deleted blocks are hidden.
        if hiddenRepositoryLink || (block.deletedAt.map { deletedAt in moment.map { deletedAt <= $0 } ?? true } ?? false) {
            EmptyView()
        } else if block.kind == .embed, block.placement != nil {
            // Floating on the page (PageObjects draws it), not in the text flow.
            EmptyView()
        } else if let moment, let created = block.createdAt, created > moment {
            // Made later in the recording: shown faintly, filled in when the replay reaches it. Clicking it plays
            // from there.
            row.opacity(0.3)
                .overlay {
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture { replayStart?() }
                        .help("Play from when this was written")
                }
        } else {
            row
        }
    }

    private var row: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            // Notion-style: the grip and the replay button only show for the block under the mouse.
            HStack(spacing: 0) {
                if let blockDrag {
                    Image(systemName: "circle.grid.2x3.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 22)
                        .contentShape(Rectangle())
                        .help("Drag to move")
                        .draggable(blockDrag) {
                            Label(block.kind == .page ? (block.pageID.flatMap(library.title(of:)) ?? block.kind.label) : block.kind.label,
                                  systemImage: "circle.grid.2x3.fill")
                                .padding(8)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                        }
                }
                handle
            }
            .opacity(hovering || linkSelected ? 1 : 0)
            switch shownKind {
            case .page: pageLink
            case .embed:
                EmbedBlock(block: $block)
                    .overlay(alignment: .topTrailing) {
                        if hovering {
                            // Pictures and videos are deleted with one visible button, not only from the grip menu.
                            Button { onAction(.delete) } label: { Image(systemName: "trash.circle.fill").font(.title2) }
                                .buttonStyle(.plain).foregroundStyle(.red.opacity(0.8)).padding(6).help("Delete")
                        }
                    }
            case .table: TableBlock(block: $block, focus: focus, onCellEdit: onCellEdit, onCellMove: onCellMove, onFocus: onFocus)
            case .divider: Divider().frame(maxWidth: .infinity).padding(.vertical, 8)
            default: textBlock
            }
            if let jump = replayStart, !recording.isRecording, hovering {
                Button("Play from here", systemImage: "play.circle") { jump() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Play the recording from when this was typed")
            }
        }
        .padding(.top, shownKind == .heading1 ? 12 : shownKind == .heading2 || shownKind == .heading3 ? 6 : 0)
        .contentShape(Rectangle())
        .onHover { inside in withAnimation(.easeOut(duration: 0.12)) { hovering = inside } }
    }

    /// Plays a recording from a little before this block was typed; during replay, from before its next faint
    /// (not yet typed) part when it has one.
    private var replayStart: (() -> Void)? {
        let times = (block.charStarts.isEmpty ? block.charTimes : block.charStarts).filter { $0 > 0 }
        let upcoming = moment.flatMap { now in times.filter { $0 > now.timeIntervalSince1970 }.min() }
        guard let target = upcoming ?? times.min() ?? block.createdAt.map({ $0.timeIntervalSince1970 }),
              recording.sessions.contains(where: { target >= $0.startedAt.timeIntervalSince1970 && target <= $0.startedAt.timeIntervalSince1970 + $0.duration })
        else { return nil }
        return { recording.jump(toClock: target, noteID: noteID) }
    }

    private var handle: some View {
        Menu {
            if Block.Kind.textKinds.contains(block.kind) {
                ForEach(Block.Kind.textKinds, id: \.self) { kind in
                    Button(kind.label) { onAction(.command(kind.rawValue)) }
                }
                Divider()
            }
            Button("Duplicate") { onAction(.duplicate) }
            Button("Move up") { onAction(.moveUp) }
            Button("Move down") { onAction(.moveDown) }
            Button(role: .destructive) { onAction(.delete) } label: {
                if library.repositoryChild(for: block, in: noteID) != nil {
                    Text("Move to Recently Deleted")
                } else {
                    Text("Delete")
                }
            }
        } label: {
            Image(systemName: blockDrag == nil ? "circle.grid.2x3.fill" : "ellipsis")
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .frame(width: 18, height: 22)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Block options")
    }

    private func openSubpage() {
        if let id = block.pageID,
           library.notes.contains(where: { $0.id == id && $0.deleted_at == nil }) {
            library.selection = .note(id)
        }
    }

    private var pageLink: some View {
        HStack(spacing: 0) {
            Button {
                if let onLinkSelect { onLinkSelect() } else { openSubpage() }
            } label: {
                HStack(spacing: 12) {
                    if let subpagePicture {
                        Image(nsImage: subpagePicture).resizable().scaledToFill().frame(width: 100, height: 76).clipped()
                    } else {
                        Image(systemName: "doc.richtext").font(.system(size: 28)).frame(width: 100, height: 76)
                            .background(Color.ink.opacity(0.08))
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text(block.pageID.flatMap(library.title(of:)) ?? "Missing page").font(.headline).lineLimit(1)
                        if !subpagePreview.isEmpty {
                            Text(subpagePreview).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    Spacer()
                    if onLinkSelect == nil {
                        Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(linkSelected ? [.isSelected] : [])
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                if onLinkSelect != nil { openSubpage() }
            })
            if onLinkSelect != nil {
                Button("Open subpage", systemImage: "arrow.up.right", action: openSubpage)
                    .labelStyle(.iconOnly)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 10)
                    .help("Open subpage")
            }
        }
        .buttonStyle(.plain)
        .background(linkSelected ? Color.ink.opacity(0.08) : .white, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(linkSelected ? Color.ink : .black.opacity(0.11))
                .allowsHitTesting(false)
        }
        .task(id: block.pageID) {
            guard let child = block.pageID,
                  let pageJSON = try? await core(["note-pages", "\(child)"]),
                  let pages = try? JSONDecoder().decode([PageInfo].self, from: Data(pageJSON.utf8)) else { return }
            guard let first = pages.first(where: { $0.deleted_at == nil }),
                  let blockJSON = try? await core(["block-dump", "\(first.id)"]),
                  let rows = try? JSONDecoder().decode([PreviewRow].self, from: Data(blockJSON.utf8)) else { return }
            let visible = rows.compactMap { row -> Block? in
                guard let bytes = Data(base64Encoded: row.content), Block.Kind(rawValue: row.kind) != nil else { return nil }
                return Block.decode(rowID: 0, kind: row.kind, content: bytes)
            }
            subpagePreview = visible.first(where: { !$0.text.isEmpty && $0.kind != .embed })?.text ?? ""
            if let asset = visible.first(where: { $0.kind == .embed }).flatMap({ localMediaURL($0.text) }),
               ["png", "jpg", "jpeg"].contains(asset.pathExtension.lowercased()) {
                subpagePicture = NSImage(contentsOf: asset)
            }
        }
    }

    private struct PreviewRow: Decodable { let kind: String; let content: String }

    private var textBlock: some View {
        let shown = block.shown(at: moment)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                switch shown.kind {
                case .bullet: Text("•")
                case .numbered: Text("\(number).").monospacedDigit()
                case .todo:
                    Button {
                        block.checked.toggle()
                        block.checkedAt = block.checked ? timelineClock() : nil
                    } label: {
                        Image(systemName: shown.checked ? "checkmark.square.fill" : "square")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(shown.checked ? "Done" : "Not done")
                case .quote: Rectangle().fill(.secondary).frame(width: 3, height: 18)
                default: EmptyView()
                }
                Group {
                    if replaying {
                        ReplayText(block: shown, font: nsFont, showsCursor: showsCursor, struck: shown.kind == .todo && shown.checked)
                            .contentShape(Rectangle())
                            .onTapGesture { onFocus(block.id) }
                    } else {
                        BlockTextView(text: recording.visibleText(block), font: nsFont, struck: block.kind == .todo && block.checked,
                                      placeholder: block.kind == .paragraph ? String(localized: "Type, or press / for commands") : block.kind.label,
                                      focus: focus, onEdit: onEdit, onReturn: onReturn,
                                      onBackspaceAtStart: { onAction(.backspaceAtStart) },
                                      returnBreaksLine: block.kind == .code, onArrow: onArrow,
                                      onShortcut: { shortcut, caret in
                                          switch shortcut {
                                          case .kind(let kind): onAction(.command(kind.rawValue))
                                          case .toggleCheck: onAction(.toggleCheck)
                                          case .duplicate: onAction(.duplicate); return
                                          case .moveUp: onAction(.moveUp)
                                          case .moveDown: onAction(.moveDown)
                                          }
                                          // The block may be redrawn elsewhere; put the caret back where it was.
                                          onAction(.focusAt(caret))
                                      },
                                      style: block.style,
                                      onFocusIn: { [binding = $block] in
                                          TextFormatTarget.shared.attach(binding.wrappedValue.style) { binding.wrappedValue.style = $0 }
                                      },
                                      onTurnInto: { kind, start, end in onAction(.turnInto(kind, start, end)) })
                        .alignmentGuide(.firstTextBaseline) { [ascender = nsFont.ascender] _ in ascender }
                    }
                }
                .padding(shown.kind == .code ? 10 : 0)
                .background(shown.kind == .code ? Color.black.opacity(0.04) : .clear, in: RoundedRectangle(cornerRadius: 4))
            }
            if !replaying, block.kind == .paragraph, let matches = slashMatches(block.text) {
                SlashMenu(matches: matches) { onAction(.command($0)) }
            }
        }
    }

    private var nsFont: NSFont { block.style.font(from: kindFont) }

    private var kindFont: NSFont {
        switch shownKind {
        case .heading1: .systemFont(ofSize: 26, weight: .bold)
        case .heading2: .systemFont(ofSize: 20, weight: .semibold)
        case .heading3: .systemFont(ofSize: 17, weight: .semibold)
        case .code: .monospacedSystemFont(ofSize: 13, weight: .regular)
        case .quote: NSFontManager.shared.convert(.systemFont(ofSize: 15), toHaveTrait: .italicFontMask)
        default: .systemFont(ofSize: 15)
        }
    }
}

struct SlashMenu: View {
    let matches: [String]
    let choose: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if matches.isEmpty { Text("No matching command").foregroundStyle(.secondary).padding(8) }
            ForEach(Array(matches.enumerated()), id: \.element) { index, command in
                Button { choose(command) } label: {
                    HStack {
                        Image(systemName: symbol(command)).frame(width: 22)
                        Text(Block.Kind(rawValue: command)?.label ?? String(localized: "PDF or image"))
                        Spacer()
                        if index == 0 { Text("↵").foregroundStyle(.secondary) }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(index == 0 ? Color.ink.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .frame(width: 240)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
    }

    private func symbol(_ command: String) -> String {
        switch command {
        case "heading1": "textformat.size.larger"
        case "heading2": "textformat.size"
        case "heading3": "textformat.size.smaller"
        case "numbered": "list.number"
        case "code": "chevron.left.forwardslash.chevron.right"
        case "divider": "minus"
        case "table": "tablecells"
        case "embed": "globe"
        case "bullet": "list.bullet"
        case "todo": "checkmark.square"
        case "quote": "text.quote"
        case "page": "doc.text"
        case "pdf": "doc.richtext"
        default: "textformat"
        }
    }
}

// MARK: - Replay

/// Plays a recording made in this note; pages show handwriting and typing as they were at the playing moment.
/// Where a search's matches are in the note: the searched text, which matching page is shown, and buttons
/// (⌘G, ⇧⌘G) to step through the pages that have it.
/// The searched text marked on a page; `boxes` are fractions of the page's width from its top-left.
struct FindHighlights: View {
    let boxes: [CGRect]

    var body: some View {
        GeometryReader { geometry in
            let scale = geometry.size.width
            ForEach(Array(boxes.enumerated()), id: \.offset) { _, box in
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.yellow.opacity(0.4))
                    .frame(width: box.width * scale + 4, height: box.height * scale + 4)
                    .position(x: box.midX * scale, y: box.midY * scale)
            }
        }
        .allowsHitTesting(false)
    }
}

private struct FindQueryKey: EnvironmentKey { static let defaultValue: String? = nil }

extension EnvironmentValues {
    /// Text a search is looking for in the open note; text blocks mark it.
    var findQuery: String? {
        get { self[FindQueryKey.self] }
        set { self[FindQueryKey.self] = newValue }
    }
}

struct FindBar: View {
    let query: String
    let index: Int
    let count: Int
    let step: (Int) -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            Text(verbatim: "“\(query)”").lineLimit(1)
            Text("Page \(index + 1) of \(count) with it").foregroundStyle(.secondary).monospacedDigit()
            Spacer()
            Button("Previous match", systemImage: "chevron.up") { step(-1) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(count < 2)
            Button("Next match", systemImage: "chevron.down") { step(1) }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(count < 2)
            Button("Close search", systemImage: "xmark", action: close)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

struct ReplayBar: View {
    let sessions: [RecordingInfo]
    /// Only the menu of recordings, for the end of the tool bar.
    var compact = false
    @EnvironmentObject private var recording: RecordingController
    @State private var confirmingDelete: RecordingInfo?

    var body: some View {
        if compact { controls.deleteRecordingAlert($confirmingDelete) } else { full }
    }

    private var full: some View {
        VStack(alignment: .leading, spacing: 4) {
            controls
            // What is being said now, from the recording's transcript.
            if let session = recording.replaySession, let line = recording.line(in: session.id, at: recording.playbackTime) {
                Text(line.text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
        .deleteRecordingAlert($confirmingDelete)
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Menu {
                ForEach(sessions) { session in
                    Button("\(session.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(clock(session.duration))") {
                        recording.play(session)
                    }
                }
                if let session = recording.replaySession {
                    Divider()
                    Button("Delete This Recording…", role: .destructive) { confirmingDelete = session }
                }
            } label: {
                Label(recording.replaySession?.startedAt.formatted(date: .omitted, time: .shortened) ?? "Replay a recording",
                      systemImage: "waveform")
            }
            .fixedSize()
            if let session = recording.replaySession {
                Button("Back 5 seconds", systemImage: "gobackward.5") { recording.seek(to: recording.playbackTime - 5) }
                    .labelStyle(.iconOnly)
                    .keyboardShortcut("[", modifiers: .command)
                Button(recording.isPlaying ? "Pause" : "Play", systemImage: recording.isPlaying ? "pause.fill" : "play.fill") {
                    recording.isPlaying ? recording.pause() : recording.resume()
                }
                .labelStyle(.iconOnly)
                .keyboardShortcut("p", modifiers: [.command, .shift])
                Button("Forward 5 seconds", systemImage: "goforward.5") { recording.seek(to: recording.playbackTime + 5) }
                    .labelStyle(.iconOnly)
                    .keyboardShortcut("]", modifiers: .command)
                Slider(value: Binding(get: { recording.playbackTime }, set: { recording.seek(to: $0) }),
                       in: 0...max(session.duration, 1))
                Text("\(clock(recording.playbackTime)) / \(clock(session.duration))").monospacedDigit().font(.caption)
                Button("Close replay", systemImage: "xmark") { recording.closeReplay() }.labelStyle(.iconOnly)
            }
        }
    }
}

extension View {
    /// Asks before deleting a recording, then deletes it.
    func deleteRecordingAlert(_ session: Binding<RecordingInfo?>) -> some View {
        modifier(DeleteRecordingAlert(session: session))
    }
}

private struct DeleteRecordingAlert: ViewModifier {
    @Binding var session: RecordingInfo?
    @EnvironmentObject private var recording: RecordingController

    func body(content: Content) -> some View {
        content.alert("Delete the recording from \(session?.startedAt.formatted(date: .abbreviated, time: .shortened) ?? "")?",
                      isPresented: Binding(get: { session != nil }, set: { if !$0 { session = nil } }), presenting: session) { item in
            Button("Delete", role: .destructive) {
                do { try recording.delete(item) } catch { recording.showStatus(String(localized: "Recording not deleted: \(error.localizedDescription)")) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("Its \(clock(item.duration)) of audio and its transcript are deleted for good. What you wrote during it stays, but can't be replayed with this audio any more.")
        }
    }
}

struct ShortcutsSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let groups: [(String, [(String, String)])] = [
        ("Blocks", [("⌘⌥0", "Text"), ("⌘⌥1 / 2 / 3", "Heading 1 / 2 / 3"), ("⌘⌥4", "To-do"), ("⌘⌥5", "Bulleted list"),
                    ("⌘⌥6", "Numbered list"), ("⌘⌥7", "Quote"), ("⌘⌥8", "Code"), ("⌘↩", "Check or uncheck a to-do"),
                    ("⌘D", "Duplicate block"), ("⌘⇧↑ / ↓", "Move block up / down"), ("↩ / ⇧↩", "New block / line break"),
                    ("/", "Commands"), ("Tab / ⇧Tab", "Next / previous table cell")]),
        ("Markdown", [("# ## ###", "Headings"), ("- * +", "Bulleted list"), ("1.", "Numbered list"), ("[] [x]", "To-do"),
                      ("> \"", "Quote"), ("```", "Code"), ("---", "Divider"), ("| a | b |", "Table")]),
        ("Note", [("⌘N", "New note"), ("⌘P / ⌘F", "Find and open a note"), ("⌘1 / 2 / 3", "Type / Pen / Eraser"), ("⌘4 / 5 / 6", "Highlighter / Pencil / Lasso (read text)"), ("⌘⇧↩", "Add page"), ("⌘⇧R", "Record or stop"), ("⌘⇧T", "See all pages")]),
        ("Replay", [("⌘⇧P", "Play or pause"), ("⌘[ / ⌘]", "Back / forward 5 seconds")]),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Keyboard shortcuts").font(.title2.bold())
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
                ForEach(groups, id: \.0) { group in
                    GridRow { Text(LocalizedStringKey(group.0)).font(.headline).padding(.top, 8) }
                    ForEach(group.1, id: \.0) { key, meaning in
                        GridRow {
                            Text(key).monospaced().foregroundStyle(.secondary)
                            Text(LocalizedStringKey(meaning))
                        }
                    }
                }
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(24)
        .frame(minWidth: 420)
    }
}

/// Word- and Hangul-style text formatting for the block the cursor is in: font, size, bold, italic, underline,
/// colour and alignment.
struct FormatBar: View {
    @ObservedObject private var target = TextFormatTarget.shared
    private static let sizes: [Double] = [8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24, 28, 32, 36, 48, 60, 72]
    private static let colors: [(String, LocalizedStringKey)] = [
        ("#1F1F1F", "Black"), ("#7A7A7A", "Grey"), ("#D93025", "Red"), ("#E8710A", "Orange"),
        ("#188038", "Green"), ("#1A73E8", "Blue"), ("#8E24AA", "Purple"),
    ]

    var body: some View {
        let style = target.style ?? TextStyle()
        HStack(spacing: 10) {
            Menu {
                Button("Default Font") { target.change { $0.font = nil } }
                Divider()
                ForEach(NSFontManager.shared.availableFontFamilies.filter { !$0.hasPrefix(".") }, id: \.self) { family in
                    Button { target.change { $0.font = family } } label: { Text(family).font(.custom(family, size: 13)) }
                }
            } label: {
                Text(style.font ?? String(localized: "Default Font")).lineLimit(1)
            }
            .frame(width: 130)
            .help("Font")

            HStack(spacing: 2) {
                Button { step(-1) } label: { Image(systemName: "textformat.size.smaller") }.help("Smaller")
                Menu {
                    Button("Default Size") { target.change { $0.size = nil } }
                    Divider()
                    ForEach(Self.sizes, id: \.self) { size in Button("\(Int(size))") { target.change { $0.size = size } } }
                } label: {
                    Text(style.size.map { "\(Int($0))" } ?? String(localized: "Auto")).monospacedDigit()
                }
                .frame(width: 64)
                .help("Size")
                Button { step(1) } label: { Image(systemName: "textformat.size.larger") }.help("Larger")
            }
            .buttonStyle(.borderless)

            HStack(spacing: 2) {
                toggle("bold", "Bold", "b", \.bold)
                toggle("italic", "Italic", "i", \.italic)
                toggle("underline", "Underline", "u", \.underline)
            }

            Menu {
                ForEach(Self.colors, id: \.0) { hex, name in
                    Toggle(isOn: Binding(get: { (style.color ?? "#1F1F1F") == hex },
                                         set: { if $0 { target.change { $0.color = hex == "#1F1F1F" ? nil : hex } } })) {
                        Label { Text(name) } icon: { Image(nsImage: swatchImage(hex)) }
                    }
                }
            } label: {
                Image(nsImage: swatchImage(style.color ?? "#1F1F1F"))
            }
            .fixedSize()
            .help("Text Colour")

            Picker("Alignment", selection: Binding(get: { style.align ?? "left" }, set: { value in target.change { $0.align = value == "left" ? nil : value } })) {
                Image(systemName: "text.alignleft").tag("left")
                Image(systemName: "text.aligncenter").tag("center")
                Image(systemName: "text.alignright").tag("right")
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .help("Alignment")

            Button { target.change { $0 = TextStyle() } } label: { Image(systemName: "eraser.line.dashed") }
                .buttonStyle(.borderless)
                .help("Clear Formatting")
        }
        .disabled(target.style == nil)
        .help(target.style == nil ? Text("Click in the text to format it") : Text(""))
    }

    private func toggle(_ symbol: String, _ name: LocalizedStringKey, _ key: KeyEquivalent, _ path: WritableKeyPath<TextStyle, Bool?>) -> some View {
        let on = target.style?[keyPath: path] == true
        return Button { target.change { $0[keyPath: path] = on ? nil : true } } label: {
            Image(systemName: symbol).frame(width: 22, height: 20)
                .background(on ? Color.ink.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.borderless)
        .keyboardShortcut(key, modifiers: .command)
        .help(name)
    }

    /// One size up or down the list, as Word's grow and shrink font buttons do.
    private func step(_ direction: Int) {
        target.change { style in
            let current = style.size ?? 15
            let next = direction > 0 ? Self.sizes.first { $0 > current } : Self.sizes.last { $0 < current }
            style.size = next ?? current
        }
    }
}

/// Drawn PDF pages, so a note opened again shows at once. NSCache lets macOS drop them under memory pressure.
private nonisolated(unsafe) let renderedPages: NSCache<NSString, NSImage> = {
    let cache = NSCache<NSString, NSImage>()
    cache.countLimit = 300
    return cache
}()

struct UnsafeSendable<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// A PDF page as a 1400-pixel-wide image, any thread.
nonisolated func renderPDFPage(_ pdf: PDFPage) -> NSImage {
    let box = pdf.bounds(for: .mediaBox).size
    let turned = pdf.rotation % 180 != 0
    let ratio = turned ? box.width / max(box.height, 1) : box.height / max(box.width, 1)
    return pdf.thumbnail(of: NSSize(width: 1400, height: 1400 * ratio), for: .mediaBox)
}
