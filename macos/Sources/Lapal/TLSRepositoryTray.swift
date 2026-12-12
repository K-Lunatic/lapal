import SwiftUI

struct TLSRepositoryTray: View {
    let courseID: String
    let add: (TLSItem) -> Void
    @ObservedObject private var store = TLSStore.shared
    @ObservedObject private var importer = TLSImporter.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false

    var body: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Label("Course materials", systemImage: "tray")
                        .font(.callout.weight(.semibold))
                    if let working = importer.working {
                        ProgressView().controlSize(.small)
                        Text(working).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: expanded ? "chevron.down" : "chevron.up")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .frame(height: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))

            if expanded {
                materials
                    .transition(.offset(y: 12).combined(with: .opacity))
            }
            if let problem = importer.problem {
                Text(problem).font(.caption).foregroundStyle(.red)
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 8)
            }
        }
        .frame(maxWidth: 760)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(.primary.opacity(0.10))
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .task(id: expanded) {
            if expanded { await store.load() }
        }
    }

    @ViewBuilder private var materials: some View {
        let items = store.items(in: courseID)
        if !items.isEmpty {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(items, id: \.reference) { item in
                        if let unavailable = item.unavailable {
                            TLSAccess(item: item, receive: { add(.file($0)) }) { card(item) }
                                .buttonStyle(.plain).disabled(importer.working != nil)
                                .help(unavailable).accessibilityHint(unavailable)
                        } else {
                            Button { add(item) } label: { card(item) }
                                .buttonStyle(.plain)
                                .draggable(item.reference)
                                .disabled(importer.working != nil)
                                .accessibilityHint("Create a note from this material")
                                .help("Drag onto a note link to append, or onto the page to create a note.")
                        }
                    }
                }
                .padding(.horizontal, 12)
            }
            .scrollIndicators(.never, axes: .horizontal)
            .frame(height: 66)
            .padding(.bottom, 7)
        } else if let problem = store.problem {
            HStack {
                Text(problem).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                Button("Retry") { Task { await store.load(again: true) } }
            }
            .font(.caption)
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        } else if store.feed != nil {
            Text("No materials for this course").font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
        } else {
            ProgressView("Loading TLS…").controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
        }
    }

    private func card(_ item: TLSItem) -> some View {
        let (category, icon, tint): (LocalizedStringKey, String, Color) = switch item {
        case .notice: ("Notice", "megaphone", .orange)
        case .file(let file) where file.status == "APPROVED_COPY": ("Restricted · approved copy", "lock.open", .orange)
        case .file(let file) where file.status == "PROHIBITED": ("Download not allowed", "lock.fill", .red)
        case .file(let file): (LocalizedStringKey(file.extension.uppercased()), "doc", .blue)
        case .lecture: ("Lecture", "play.rectangle", .purple)
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Label(category, systemImage: icon).font(.caption2.weight(.semibold)).foregroundStyle(tint)
                Spacer(minLength: 0)
                if case .file(let file) = item {
                    Image(systemName: file.isLocal ? "internaldrive.fill" : "icloud.and.arrow.down")
                        .font(.caption2).foregroundStyle(file.isLocal ? .green : .secondary)
                        .help(file.isLocal ? String(localized: "On this Mac") : String(localized: "Only on TLS · downloads"))
                }
            }
            Text(item.title).font(.caption.weight(.medium)).lineLimit(2)
                .frame(maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(width: 148, height: 58, alignment: .topLeading)
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(RoundedRectangle(cornerRadius: 10))
    }
}
