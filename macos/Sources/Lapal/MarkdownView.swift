import SwiftUI

/// AI replies as Markdown: headings, lists, quotes, tables and code blocks (kept exactly, monospaced, scrolling
/// sideways), with inline styles inside each. SwiftUI's own Markdown handles only the inline part, which ran code and
/// diagrams together.
struct MarkdownView: View {
    let text: String
    var scale: CGFloat = 1

    enum Block: Hashable {
        case heading(Int, String)
        case paragraph(String)
        case bullet(String, Int)
        case numbered(String, String, Int)
        case quote(String)
        case code(String, String)
        case table([[String]])
        case rule
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8 * scale) {
            ForEach(Array(Self.blocks(text).enumerated()), id: \.offset) { _, block in view(block) }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder private func view(_ block: Block) -> some View {
        switch block {
        case .heading(let level, let text):
            inline(text).font(.system(size: (level == 1 ? 20 : level == 2 ? 17 : 15) * scale, weight: .bold))
                .padding(.top, (level <= 2 ? 6 : 2) * scale)
        case .paragraph(let text):
            inline(text).font(.system(size: 13.5 * scale)).lineSpacing(3 * scale).fixedSize(horizontal: false, vertical: true)
        case .bullet(let text, let depth):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(depth == 0 ? "•" : "◦").foregroundStyle(.secondary)
                inline(text).fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 13.5 * scale)).padding(.leading, CGFloat(depth) * 16 * scale)
        case .numbered(let number, let text, let depth):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(number).monospacedDigit().foregroundStyle(.secondary)
                inline(text).fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 13.5 * scale)).padding(.leading, CGFloat(depth) * 16 * scale)
        case .quote(let text):
            inline(text).font(.system(size: 13.5 * scale)).foregroundStyle(.secondary)
                .padding(.leading, 10 * scale)
                .overlay(alignment: .leading) { Rectangle().fill(Color.brass.opacity(0.6)).frame(width: 2) }
        case .code(let language, let code):
            VStack(alignment: .leading, spacing: 4) {
                if !language.isEmpty { Text(language).font(.caption2.weight(.semibold)).foregroundStyle(.secondary) }
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(code).font(.system(size: 12.5 * scale, design: .monospaced)).fixedSize()
                }
            }
            .padding(10 * scale)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        case .table(let rows):
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .leading, horizontalSpacing: 14 * scale, verticalSpacing: 6 * scale) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                inline(cell).font(.system(size: 13 * scale, weight: index == 0 ? .semibold : .regular))
                            }
                        }
                        if index == 0 { Divider() }
                    }
                }
                .padding(10 * scale)
            }
            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
        case .rule:
            Divider().padding(.vertical, 4)
        }
    }

    private func inline(_ text: String) -> Text {
        Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text))
    }

    static func blocks(_ text: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var code: (language: String, lines: [String])?
        var table: [[String]] = []
        func flushParagraph() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] }
        }
        func flushTable() {
            if !table.isEmpty { blocks.append(.table(table)); table = [] }
        }
        for raw in text.components(separatedBy: "\n") {
            if var open = code {
                if raw.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    blocks.append(.code(open.language, open.lines.joined(separator: "\n")))
                    code = nil
                } else {
                    open.lines.append(raw)
                    code = open
                }
                continue
            }
            let line = raw.trimmingCharacters(in: .whitespaces)
            let depth = (raw.prefix { $0 == " " }.count) / 2
            if line.hasPrefix("```") {
                flushParagraph(); flushTable()
                code = (String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces), [])
            } else if line.hasPrefix("|") && line.hasSuffix("|") && line.count > 1 {
                flushParagraph()
                let cells = line.dropFirst().dropLast().components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                if !cells.allSatisfy({ $0.allSatisfy { "-: ".contains($0) } }) { table.append(cells) }
            } else {
                flushTable()
                if line.isEmpty {
                    flushParagraph()
                } else if let hashes = line.firstIndex(where: { $0 != "#" }), line.hasPrefix("#"), line[hashes] == " " {
                    flushParagraph()
                    blocks.append(.heading(line.distance(from: line.startIndex, to: hashes), String(line[hashes...]).trimmingCharacters(in: .whitespaces)))
                } else if line == "---" || line == "***" {
                    flushParagraph(); blocks.append(.rule)
                } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                    flushParagraph(); blocks.append(.bullet(String(line.dropFirst(2)), depth))
                } else if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), !line[..<dot].isEmpty,
                          line[line.index(after: dot)...].hasPrefix(" ") {
                    flushParagraph()
                    blocks.append(.numbered(String(line[...dot]), String(line[line.index(after: dot)...]).trimmingCharacters(in: .whitespaces), depth))
                } else if line.hasPrefix(">") {
                    flushParagraph(); blocks.append(.quote(String(line.dropFirst()).trimmingCharacters(in: .whitespaces)))
                } else {
                    paragraph.append(raw)
                }
            }
        }
        if let open = code { blocks.append(.code(open.language, open.lines.joined(separator: "\n"))) }
        flushParagraph(); flushTable()
        return blocks
    }
}

/// A reply opened in its own window, larger, to read an explanation properly.
struct ReaderPage: Codable, Hashable {
    let title: String
    let text: String
}

struct ReaderWindow: View {
    let page: ReaderPage
    @State private var scale: CGFloat = 1.15

    var body: some View {
        ScrollView {
            MarkdownView(text: page.text, scale: scale)
                .padding(.horizontal, 36).padding(.vertical, 28)
                .frame(maxWidth: 820, alignment: .leading)
                .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .navigationTitle(page.title)
        .toolbar {
            ToolbarItemGroup {
                Button { scale = max(0.9, scale - 0.1) } label: { Image(systemName: "textformat.size.smaller") }.help("Smaller text")
                Button { scale = min(1.8, scale + 0.1) } label: { Image(systemName: "textformat.size.larger") }.help("Larger text")
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(page.text, forType: .string)
                } label: { Image(systemName: "doc.on.doc") }.help("Copy as Markdown")
            }
        }
        .frame(minWidth: 520, minHeight: 420)
    }
}
