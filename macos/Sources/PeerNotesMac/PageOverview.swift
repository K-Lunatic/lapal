import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// All pages of a note as thumbnails, as in Notability and GoodNotes. Click a page to go to it; ⌘- or ⇧-click to
/// select several; hover for rotate and delete; drag to reorder; Delete removes the selection, with Undo.
/// Thumbnails are drawn by the PDF export, so they show the page as it is: background, handwriting and text.
struct PageOverview: View {
    let noteID: Int64
    let pages: [PageInfo]
    let open: (Int64) -> Void
    @EnvironmentObject private var library: NoteLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var thumbnails: [Int64: NSImage] = [:]
    @State private var selected: Set<Int64> = []
    @State private var anchor: Int64?
    @State private var hovered: Int64?
    @State private var target: Int64?
    /// Pages just deleted here, for Undo.
    @State private var deleted: [Int64] = []
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Pages").font(.title2.bold())
                Text("\(pages.count)").foregroundStyle(.secondary)
                if thumbnails.isEmpty && !pages.isEmpty { ProgressView().controlSize(.small) }
                Spacer()
                Button(selected.count == pages.count && !pages.isEmpty ? "Select None" : "Select All") {
                    selected = selected.count == pages.count ? [] : Set(pages.map(\.id))
                }
                .disabled(pages.isEmpty)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding()
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 18)], spacing: 20) {
                    ForEach(pages) { page in cell(page) }
                    addTile
                }
                .padding()
            }
            .contentShape(Rectangle())
            .onTapGesture { selected = [] }
            bottomBar
        }
        .frame(minWidth: 640, idealWidth: 860, minHeight: 480, idealHeight: 680)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onDeleteCommand { delete(selected) }
        .onKeyPress(.delete) { delete(selected); return .handled }
        .task(id: pages) { await render() }
        .onChange(of: pages.map(\.id)) { selected.formIntersection(pages.map(\.id)) }
    }

    private func cell(_ page: PageInfo) -> some View {
        let number = (pages.firstIndex(of: page) ?? 0) + 1
        let isSelected = selected.contains(page.id)
        return VStack(spacing: 6) {
            Group {
                if let image = thumbnails[page.id] {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    Rectangle().fill(.background).aspectRatio(0.77, contentMode: .fit)
                }
            }
            .background(.background)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
            .overlay {
                if isSelected || target == page.id {
                    RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor, lineWidth: 3)
                }
            }
            .overlay(alignment: .topTrailing) {
                if hovered == page.id && selected.count <= 1 {
                    HStack(spacing: 4) {
                        if rotatable(page) {
                            iconButton("Rotate", "rotate.right") { Task { await library.rotatePage(page, of: noteID) } }
                        }
                        iconButton("Delete page", "trash") { delete([page.id]) }
                    }
                    .padding(6)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if isSelected {
                    Image(systemName: "checkmark.circle.fill").font(.title2)
                        .foregroundStyle(.white, Color.accentColor).padding(6)
                }
            }
            Text("\(number)").font(.caption).foregroundStyle(isSelected ? Color.accentColor : .secondary)
        }
        .frame(maxHeight: 240, alignment: .top)
        .contentShape(Rectangle())
        .onHover { hovered = $0 ? page.id : (hovered == page.id ? nil : hovered) }
        .gesture(TapGesture(count: 2).onEnded { dismiss(); open(page.id) })
        .simultaneousGesture(TapGesture().onEnded { click(page) })
        .help("Click to select, double-click to open page \(number)")
        .draggable(String(page.id)) { Text("\(number)").padding(8).background(.regularMaterial) }
        .dropDestination(for: String.self) { items, _ in
            guard let id = items.first.flatMap(Int64.init), let moving = pages.first(where: { $0.id == id }), moving != page else { return false }
            Task { await library.movePage(moving, from: noteID, to: noteID, at: page.position) }
            return true
        } isTargeted: { target = $0 ? page.id : (target == page.id ? nil : target) }
        .contextMenu {
            let group = isSelected ? selected : [page.id]
            Button("Go to page") { dismiss(); open(page.id) }
            if group.count == 1, rotatable(page) {
                Button("Rotate") { Task { await library.rotatePage(page, of: noteID) } }
            }
            Divider()
            Button(group.count > 1 ? "Delete \(group.count) pages" : "Delete page", role: .destructive) { delete(group) }
        }
    }

    private var addTile: some View {
        Button { Task { await library.addBlankPage(to: noteID) } } label: {
            VStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 4).strokeBorder(.tertiary, style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .aspectRatio(0.77, contentMode: .fit)
                    .overlay { Image(systemName: "plus").font(.title).foregroundStyle(.secondary) }
                Text("Add page").font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxHeight: 240, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var bottomBar: some View {
        if !deleted.isEmpty {
            HStack {
                Text(deleted.count > 1 ? "Deleted \(deleted.count) pages." : "Deleted the page.")
                Spacer()
                Button("Undo") { undo() }.keyboardShortcut("z", modifiers: .command)
            }
            .padding(10).background(.bar)
        } else if !selected.isEmpty {
            HStack {
                Text(selected.count > 1 ? "\(selected.count) pages selected" : "1 page selected")
                Spacer()
                if selected.count == 1, let id = selected.first {
                    Button("Go to page") { dismiss(); open(id) }
                }
                Button(selected.count > 1 ? "Delete \(selected.count) pages" : "Delete page", systemImage: "trash", role: .destructive) { delete(selected) }
            }
            .padding(10).background(.bar)
        }
    }

    private func iconButton(_ label: LocalizedStringKey, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.callout.bold()).frame(width: 26, height: 26)
                .background(.regularMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .help(label)
    }

    /// Plain click selects one page; ⌘-click adds or removes; ⇧-click selects a range.
    private func click(_ page: PageInfo) {
        deleted = []
        let flags = NSEvent.modifierFlags
        if flags.contains(.shift), let anchor, let from = pages.firstIndex(where: { $0.id == anchor }), let to = pages.firstIndex(of: page) {
            selected.formUnion(pages[min(from, to)...max(from, to)].map(\.id))
        } else if flags.contains(.command) {
            if selected.remove(page.id) == nil { selected.insert(page.id) }
            anchor = page.id
        } else {
            selected = [page.id]
            anchor = page.id
        }
    }

    private func delete(_ ids: Set<Int64>) {
        let order = pages.map(\.id).filter(ids.contains)
        guard !order.isEmpty else { return }
        selected.subtract(order)
        deleted = order
        Task { for id in order { await library.deletePage(id, of: noteID, undoable: false) } }
    }

    private func undo() {
        let restoring = deleted
        deleted = []
        Task { for id in restoring { await library.restorePage(id, of: noteID) } }
    }

    private func rotatable(_ page: PageInfo) -> Bool {
        ["application/pdf", "image/png", "image/jpeg"].contains(page.mime_type ?? "")
    }

    private func render() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("peer-notes-overview-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        // shortcut: draws every page again each time the page list changes; cache per page if big notes feel slow.
        await library.exportNotePDF(noteID, to: url, quietly: true)
        guard let document = PDFDocument(url: url), document.pageCount == pages.count else { return }
        var drawn: [Int64: NSImage] = [:]
        for (index, page) in pages.enumerated() {
            guard let pdf = document.page(at: index) else { continue }
            let box = pdf.bounds(for: .mediaBox).size
            drawn[page.id] = pdf.thumbnail(of: NSSize(width: 360, height: 360 * box.height / max(box.width, 1)), for: .mediaBox)
        }
        thumbnails = drawn
    }
}
