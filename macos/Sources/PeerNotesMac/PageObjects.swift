import AppKit
import SwiftUI

/// Pictures, videos and web embeds placed freely on a page, as in Notability: in Type mode click one to select it,
/// drag it to move, drag the corner to resize, ⌫/⌘⌫/⌦ or its trash button to delete. In the drawing tools they sit
/// under the ink, so writing over them works.
struct PageObjects: View {
    @Binding var blocks: [Block]
    /// Page units across the page (the ink document's width).
    let pageWidth: Double
    let interactive: Bool
    @Binding var selected: UUID?

    var body: some View {
        GeometryReader { geometry in
            let scale = geometry.size.width / pageWidth
            ZStack(alignment: .topLeading) {
                if interactive, selected != nil {
                    // A click on the page outside the element lets it go.
                    Color.clear.contentShape(Rectangle()).onTapGesture { selected = nil }
                }
                ForEach($blocks) { $block in
                    if block.kind == .embed, block.placement != nil, block.deletedAt == nil {
                        FloatingEmbed(block: $block, scale: scale, pageWidth: pageWidth, interactive: interactive, selected: $selected)
                    }
                }
            }
        }
        .allowsHitTesting(interactive)
    }

    /// Older embeds (and ones an AI added) have no place yet: stacked down the left, after which they are free.
    static func place(_ blocks: inout [Block], pageWidth: Double) -> Bool {
        var changed = false
        var y = 60.0
        for index in blocks.indices where blocks[index].kind == .embed && blocks[index].placement == nil && blocks[index].deletedAt == nil {
            let text = blocks[index].text
            guard localMediaURL(text) != nil || embedTarget(text) != nil else { continue }
            blocks[index].placement = Placement(x: 48, y: y, width: min(600, pageWidth - 96))
            y += 460
            changed = true
        }
        return changed
    }

    /// Deletes the selected element; set while one is selected, for the delete keys.
    @MainActor static var deleteSelected: (() -> Void)?
}

private struct FloatingEmbed: View {
    @Binding var block: Block
    let scale: CGFloat
    let pageWidth: Double
    let interactive: Bool
    @Binding var selected: UUID?
    @State private var moving: CGSize = .zero
    @State private var resizing: CGFloat = 0
    @State private var picture: NSImage?

    private var placement: Placement { block.placement ?? Placement(x: 48, y: 60, width: 600) }
    private var media: URL? { localMediaURL(block.text) }
    private var target: (url: URL, video: Bool)? { media == nil ? embedTarget(block.text) : nil }
    private var isVideo: Bool { media.map { ["mp4", "webm"].contains($0.pathExtension.lowercased()) } ?? target?.video ?? false }
    private var isPicture: Bool { media.map { ["png", "jpg", "jpeg", "gif", "webp"].contains($0.pathExtension.lowercased()) } ?? false }

    /// Height over width: the picture's own, 16:9 for video, 4:3 for a web page.
    private var ratio: Double {
        if let picture, picture.size.width > 0 { return picture.size.height / picture.size.width }
        return isVideo ? 9.0 / 16.0 : 0.75
    }

    var body: some View {
        let isSelected = selected == block.id
        let width = min(max(placement.width * scale + resizing, 80), (pageWidth - placement.x) * scale)
        content
            .frame(width: width, height: width * ratio)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            // Video and web pages take clicks once selected (to play or scroll); until then a click selects.
            .allowsHitTesting(isSelected && !isPicture)
            .overlay {
                if interactive && !(isSelected && !isPicture) {
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture { select() }
                        .gesture(moveGesture)
                }
            }
            .overlay {
                if isSelected { RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 2.5).allowsHitTesting(false) }
            }
            .overlay(alignment: .bottomTrailing) {
                if isSelected {
                    Circle().fill(Color.accentColor).overlay(Circle().stroke(.white, lineWidth: 2))
                        .frame(width: 14, height: 14).offset(x: 7, y: 7)
                        .gesture(DragGesture(minimumDistance: 1)
                            .onChanged { resizing = $0.translation.width }
                            .onEnded { _ in
                                block.placement?.width = width / scale
                                block.placement?.height = width / scale * ratio
                                resizing = 0
                            })
                        .help("Drag to resize")
                }
            }
            .overlay(alignment: .topTrailing) {
                if isSelected { toolbar.offset(y: -34) }
            }
            .offset(x: placement.x * scale + moving.width, y: placement.y * scale + moving.height)
            .onAppear {
                if isPicture, let media { picture = NSImage(contentsOf: media) }
                if block.placement?.height == nil { block.placement?.height = placement.width * ratio }
            }
            .onDisappear { picture = nil; if isSelected { selected = nil } }
            .onChange(of: selected) { _, now in
                if now == block.id { PageObjects.deleteSelected = delete } else if PageObjects.deleteSelected != nil, now == nil { PageObjects.deleteSelected = nil }
            }
    }

    @ViewBuilder private var content: some View {
        if let media {
            if isPicture {
                if let picture { Image(nsImage: picture).resizable() } else { Color.black.opacity(0.04).overlay(ProgressView()) }
            } else {
                WebEmbed(url: media, video: isVideo)
            }
        } else if let target {
            if ["png", "jpg", "jpeg", "gif", "webp"].contains(target.url.pathExtension.lowercased()) {
                AsyncImage(url: target.url) { $0.resizable() } placeholder: { ProgressView() }
            } else {
                WebEmbed(url: target.url, video: target.video)
            }
        } else {
            Color.black.opacity(0.04)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 2) {
            if !isPicture {
                // Video and web pages take clicks while selected, so they move by this handle.
                Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                    .frame(width: 26, height: 24).contentShape(Rectangle())
                    .gesture(moveGesture).help("Drag to move")
            }
            if let url = media ?? target?.url {
                Button { NSWorkspace.shared.open(url) } label: { Image(systemName: "arrow.up.forward.square") }
                    .help(media != nil ? String(localized: "Open file") : String(localized: "Open"))
            }
            Button(role: .destructive, action: delete) { Image(systemName: "trash") }.help("Delete")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
    }

    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { moving = $0.translation; if selected != block.id { select() } }
            .onEnded { value in
                let width = placement.width
                block.placement?.x = min(max(placement.x + value.translation.width / scale, 0), max(0, pageWidth - width))
                block.placement?.y = max(placement.y + value.translation.height / scale, 0)
                moving = .zero
            }
    }

    private func select() {
        selected = block.id
        PageObjects.deleteSelected = delete
    }

    private func delete() {
        // Kept, hidden, so replays before now still show it (as deleted text blocks are).
        block.deletedAt = timelineClock()
        selected = nil
        PageObjects.deleteSelected = nil
    }
}
