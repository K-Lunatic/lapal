import SwiftUI
import WebKit

/// What a text block or table cell showed at the replayed moment. A syllable being composed shows its current
/// stage, and a black line blinks under the character typed last: solid right after a keystroke, then like a caret.
struct ReplayText: View {
    let block: Block
    let font: NSFont
    var showsCursor = false
    var struck = false
    @EnvironmentObject private var recording: RecordingController

    var body: some View {
        let moment = recording.replayMoment ?? .distantPast
        let glyphs = replayText(block, at: moment)
        // A block made later is drawn faint as a whole by its row, so its text is drawn at full strength here.
        let upcomingColor = block.createdAt.map { $0 > moment } == true ? Color.black : Color.black.opacity(0.22)
        let typing = moment.timeIntervalSince1970 - glyphs.lastKeystroke < 0.6
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let lit = typing || Int(context.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
            let caret = showsCursor ? glyphs.cursor : nil
            (0...glyphs.pieces.count).reduce(Text("")) { text, index in
                let upcoming = glyphs.upcoming[index].map { Text($0).foregroundColor(upcomingColor) } ?? Text("")
                guard index < glyphs.pieces.count else { return text + upcoming }
                let piece = Text(glyphs.pieces[index])
                return text + upcoming + (index == caret ? piece.underline(color: lit ? .black : .clear) : piece)
            }
            .font(Font(font))
            .strikethrough(struck)
            .foregroundStyle(struck ? Color.secondary : .black)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A table. Tab / Shift-Tab move between cells and Return goes down a row, adding one past the end.
struct TableBlock: View {
    @Binding var block: Block
    let focus: FocusRequest?
    let onCellEdit: (Int, Int, String, String) -> Void
    let onCellMove: (Int, Int, TableMove) -> Void
    let onFocus: (UUID) -> Void
    @EnvironmentObject private var recording: RecordingController
    @State private var hovering = false

    var body: some View {
        let moment = recording.replaySession == nil ? nil : recording.replayMoment
        let layout = tableLayout(block.cells, at: moment)
        HStack(alignment: .top, spacing: 4) {
            VStack(alignment: .leading, spacing: 4) {
                Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                    ForEach(layout.rows, id: \.self) { r in
                        GridRow {
                            ForEach(layout.columns, id: \.self) { c in
                                let cell = block.cells[r].indices.contains(c) ? block.cells[r][c] : Block()
                                cellView(r, c, cell, editing: recording.replaySession == nil || focus?.id == cell.id)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .frame(minWidth: 90, maxWidth: .infinity, minHeight: 32, alignment: .topLeading)
                                    .background(r == layout.rows.first ? Color.black.opacity(0.035) : .clear)
                                    .overlay(Rectangle().stroke(Color.black.opacity(0.13), lineWidth: 0.5))
                                    .contextMenu {
                                        Button("Insert row below") { block.cells.insert(newTableRow(block), at: r + 1) }
                                        Button("Insert column right") { for i in block.cells.indices { block.cells[i].insert(Block(), at: c + 1) } }
                                        Divider()
                                        // Marked, not removed, so replays before now still show it.
                                        Button("Delete row", role: .destructive) { deleteCells { row, _ in row == r } }
                                            .disabled(tableLayout(block.cells, at: nil).rows.count < 2)
                                        Button("Delete column", role: .destructive) { deleteCells { _, column in column == c } }
                                            .disabled(tableLayout(block.cells, at: nil).columns.count < 2)
                                    }
                            }
                        }
                    }
                }
                addButton("Add row") { block.cells.append(newTableRow(block)) }
                    .frame(maxWidth: .infinity)
                    .opacity(hovering ? 1 : 0)
            }
            addButton("Add column") { for i in block.cells.indices { block.cells[i].append(Block()) } }
                .frame(maxHeight: .infinity)
                .opacity(hovering ? 1 : 0)
        }
        .onHover { hovering = $0 }
    }

    private func deleteCells(where matches: (Int, Int) -> Bool) {
        let now = timelineClock()
        for r in block.cells.indices {
            for c in block.cells[r].indices where matches(r, c) && block.cells[r][c].deletedAt == nil {
                block.cells[r][c].deletedAt = now
            }
        }
    }

    @ViewBuilder private func cellView(_ r: Int, _ c: Int, _ cell: Block, editing: Bool) -> some View {
        let font = r == tableLayout(block.cells, at: nil).rows.first ? NSFont.systemFont(ofSize: 14, weight: .semibold) : .systemFont(ofSize: 14)
        if editing {
            BlockTextView(text: recording.visibleText(cell), font: font, struck: false, placeholder: "",
                          focus: focus?.id == cell.id ? focus : nil,
                          onEdit: { onCellEdit(r, c, $0, $1) },
                          onReturn: { _ in onCellMove(r, c, .down) },
                          onBackspaceAtStart: {},
                          onTab: { backwards in onCellMove(r, c, backwards ? .previous : .next); return true })
        } else {
            ReplayText(block: cell, font: font)
                .contentShape(Rectangle())
                .onTapGesture { onFocus(cell.id) }
        }
    }

    private func addButton(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "plus").font(.caption).foregroundStyle(.secondary)
                .frame(minWidth: 18, minHeight: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }
}

/// A web page, video or image shown inside the note. The page loads only while the block is on screen.
struct EmbedBlock: View {
    @Binding var block: Block
    @EnvironmentObject private var recording: RecordingController
    @State private var editing = false
    @State private var draft = ""
    @State private var onScreen = false
    @State private var localPicture: NSImage?

    var body: some View {
        if let media = localMediaURL(block.text) {
            VStack(alignment: .leading, spacing: 6) {
                if ["png", "jpg", "jpeg"].contains(media.pathExtension.lowercased()) {
                    if let localPicture { Image(nsImage: localPicture).resizable().scaledToFit().frame(maxHeight: 560) }
                    else { ProgressView().frame(maxWidth: .infinity, minHeight: 120) }
                } else if onScreen {
                    WebEmbed(url: media, video: ["mp4", "webm"].contains(media.pathExtension.lowercased()))
                        .frame(maxWidth: .infinity)
                        .frame(height: ["mp4", "webm"].contains(media.pathExtension.lowercased()) ? 360 : 420)
                } else { Color.black.opacity(0.03).frame(height: 120) }
                HStack {
                    Label("Local media", systemImage: "photo.on.rectangle")
                    Spacer()
                    Link("Open file", destination: media)
                }.font(.caption).foregroundStyle(.secondary)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.black.opacity(0.1)))
            .onAppear { onScreen = true; if ["png", "jpg", "jpeg"].contains(media.pathExtension.lowercased()) { localPicture = NSImage(contentsOf: media) } }
            .onDisappear { onScreen = false; localPicture = nil }
        } else if let target = embedTarget(block.text), !editing {
            VStack(alignment: .leading, spacing: 4) {
                content(target)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.black.opacity(0.1)))
                HStack(spacing: 6) {
                    Image(systemName: "link")
                    Text(target.url.host ?? target.url.absoluteString).lineLimit(1)
                    Spacer()
                    Button("Change link") { draft = block.text; editing = true }.buttonStyle(.plain)
                    Link("Open", destination: target.url)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .onAppear { onScreen = true }
            .onDisappear { onScreen = false }
        } else {
            HStack {
                Image(systemName: "link").foregroundStyle(.secondary)
                TextField("Paste a link to embed: YouTube, maps, docs, any web page or image", text: $draft)
                    .textFieldStyle(.plain)
                    .onSubmit(commit)
                Button("Embed", action: commit).disabled(embedTarget(draft) == nil)
            }
            .padding(10)
            .background(Color.black.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            .onAppear { if draft.isEmpty { draft = block.text } }
        }
    }

    private func commit() {
        guard embedTarget(draft) != nil else { return }
        block.text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        editing = false
    }

    @ViewBuilder private func content(_ target: (url: URL, video: Bool)) -> some View {
        let image = ["png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tiff"].contains(target.url.pathExtension.lowercased())
        if image {
            AsyncImage(url: target.url) { phase in
                if let picture = phase.image { picture.resizable().scaledToFit() }
                else if phase.error != nil { Text("The image could not be loaded").foregroundStyle(.secondary).padding() }
                else { ProgressView().frame(maxWidth: .infinity, minHeight: 120) }
            }
            .frame(maxHeight: 560)
        } else if onScreen {
            WebEmbed(url: target.url, video: target.video)
                .frame(maxWidth: .infinity)
                .aspectRatio(target.video ? 16 / 9 : nil, contentMode: .fit)
                .frame(height: target.video ? nil : 440)
        } else {
            Color.black.opacity(0.03).frame(height: target.video ? 300 : 440)
        }
    }
}

struct WebEmbed: NSViewRepresentable {
    let url: URL
    let video: Bool

    func makeNSView(context: Context) -> WKWebView {
        let view = WKWebView()
        load(view, context: context)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        if context.coordinator.loaded != url { load(view, context: context) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var loaded: URL? }

    private func load(_ view: WKWebView, context: Context) {
        context.coordinator.loaded = url
        if url.isFileURL {
            view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
            return
        }
        if video {
            // Video players refuse to start without a page around them; the URL was built from a checked id.
            let html = """
            <html><body style="margin:0;background:#000"><iframe src="\(url.absoluteString)" style="border:0;width:100vw;height:100vh" \
            allow="autoplay; encrypted-media; picture-in-picture; fullscreen" allowfullscreen></iframe></body></html>
            """
            view.loadHTMLString(html, baseURL: URL(string: "https://localhost/"))
        } else {
            view.load(URLRequest(url: url))
        }
    }
}

extension RecordingController {
    /// Indices of the characters of `block` shown at the replayed moment, or nil when nothing is being replayed.
    /// Read from the player's clock so a character typed during replay counts as already there.
    func visibleCharacters(_ block: Block) -> [Int]? {
        guard replaySession != nil else { return nil }
        return replayVisible(block, at: timelineNow())
    }

    /// The text of `block` as far as it has been replayed: what an edit during replay works on.
    func visibleText(_ block: Block) -> String {
        guard let shown = visibleCharacters(block) else { return block.text }
        let characters = Array(block.text)
        return String(shown.map { characters[$0] })
    }
}
