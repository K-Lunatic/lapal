import AppKit
import Foundation

/// The moment edits are stamped with: now, or the replayed moment while a recording is open for replay, so what is
/// added during replay shows up at that point of the recording (set by `RecordingController`).
nonisolated(unsafe) var timelineClock: () -> Date = { Date() }

/// A Notion-style block. Stored as one row of the core's `blocks` table: `kind` is the row kind and the rest is
/// the row content as JSON (older plain-text rows still load, see `Block.decode`).
struct Block: Identifiable, Equatable {
    enum Kind: String, CaseIterable {
        case paragraph, heading1, heading2, heading3, bullet, numbered, todo, quote, code, page, embed, divider, table

        /// Kinds a text block can be turned into.
        static let textKinds: [Kind] = [.paragraph, .heading1, .heading2, .heading3, .bullet, .numbered, .todo, .quote, .code]
        /// What the / menu offers; `pdf` is handled by the editor because it adds pages, not a block.
        static let commands: [String] = textKinds.map(\.rawValue) + ["table", "divider", "page", "pdf", "embed"]
        /// Kinds whose next line continues the list when Return is pressed.
        static let listKinds: [Kind] = [.bullet, .numbered, .todo]

        var label: String {
            switch self {
            case .paragraph: String(localized: "Text")
            case .heading1: String(localized: "Heading 1")
            case .heading2: String(localized: "Heading 2")
            case .heading3: String(localized: "Heading 3")
            case .bullet: String(localized: "Bulleted list")
            case .numbered: String(localized: "Numbered list")
            case .todo: String(localized: "To-do")
            case .quote: String(localized: "Quote")
            case .code: String(localized: "Code")
            case .divider: String(localized: "Divider")
            case .page: String(localized: "Page")
            case .embed: String(localized: "Embed")
            case .table: String(localized: "Table")
            }
        }
    }

    var id = UUID()
    /// Row id in the core; nil until the block is first saved.
    var rowID: Int64?
    var kind = Kind.paragraph
    var text = ""
    var checked = false
    /// `page`: the nested note it opens.
    var pageID: Int64?
    /// When each character was finished, as clock time (seconds since 1970). Clock time rather than seconds into one
    /// recording, so a block typed across several recordings replays right in each of them.
    var charTimes: [Double] = []
    /// When each character first appeared, possibly unfinished (ㅎ before 한); replay builds it up in between.
    var charStarts: [Double] = []
    /// First time the block got text; places blocks typed outside a recording on the replay timeline.
    var writtenAt: Date?
    /// `table`: rows of cells, each cell timed like a text block. The first row is the header.
    var cells: [[Block]] = []
    /// When the block appeared, took its current kind, and was checked, so replay shows a bullet, checkbox, code
    /// box or divider only from then on. Nil for blocks saved before these were kept (always shown).
    var createdAt: Date? = timelineClock()
    var kindAt: Date?
    var checkedAt: Date?
    /// What the block was before `kindAt`, and the markdown or / command typed to change it (`## `, `/todo`, `---`)
    /// with its clock times, so replay shows it typed and then turning into the new kind.
    var previousKind: Kind?
    var typedPrefix = ""
    var prefixTimes: [Double] = []
    /// Characters deleted from the text, kept so replay shows them typed and then deleted.
    var ghosts: [Ghost] = []
    /// When the block was deleted. Deleted blocks stay (hidden while editing) so replay shows them until then.
    var deletedAt: Date?
    /// The block's look, picked in the format bar (font, size, bold…); applies to the whole block.
    var style = TextStyle()
    /// Where a picture, video or web embed sits on its page, free of the text flow; nil keeps it in the flow.
    var placement: Placement?

    private struct Stored: Codable {
        var text: String
        var checked: Bool?
        var pageID: Int64?
        var session: UUID?
        var charTimes: [Double]?
        var charStarts: [Double]?
        var writtenAt: Date?
        var cells: [[Stored]]?
        var createdAt: Date?
        var kindAt: Date?
        var checkedAt: Date?
        var previousKind: String?
        var typedPrefix: String?
        var prefixTimes: [Double]?
        var timeBase: Double?
        var ghosts: [Ghost]?
        var deletedAt: Date?
        var style: TextStyle?
        var placement: Placement?

        init(_ block: Block) {
            text = block.text
            checked = block.kind == .todo ? block.checked : nil
            pageID = block.pageID
            writtenAt = block.writtenAt
            cells = block.cells.isEmpty ? nil : block.cells.map { $0.map(Stored.init) }
            createdAt = block.createdAt
            kindAt = block.kindAt
            checkedAt = block.checked ? block.checkedAt : nil
            previousKind = block.previousKind?.rawValue
            typedPrefix = block.typedPrefix.isEmpty ? nil : block.typedPrefix
            // Times are stored as hundredths of a second after the earliest one, which keeps rows small.
            let base = (block.charTimes + block.charStarts + block.prefixTimes + block.ghosts.map(\.start)).min()
            let shift = { (time: Double) in ((time - base!) * 100).rounded() / 100 }
            let relative = { (times: [Double]) in times.isEmpty ? nil : times.map(shift) }
            timeBase = base
            charTimes = relative(block.charTimes)
            charStarts = block.charStarts == block.charTimes ? nil : relative(block.charStarts)
            prefixTimes = relative(block.prefixTimes)
            ghosts = block.ghosts.isEmpty ? nil : block.ghosts.map { ghost in
                var stored = ghost
                (stored.start, stored.finish, stored.gone) = (shift(ghost.start), shift(ghost.finish), shift(ghost.gone))
                return stored
            }
            deletedAt = block.deletedAt
            style = block.style == TextStyle() ? nil : block.style
            placement = block.placement
            session = nil
        }

        /// `sessionStart` finds when a recording began, to move times saved as seconds into one recording onto the clock.
        func block(rowID: Int64?, kind: Kind, sessionStart: (UUID) -> Date?) -> Block {
            var times = charTimes ?? [], starts = charStarts ?? times, prefix = prefixTimes ?? [], erased = ghosts ?? []
            if let timeBase {
                (times, starts, prefix) = (times.map { $0 + timeBase }, starts.map { $0 + timeBase }, prefix.map { $0 + timeBase })
                for index in erased.indices {
                    erased[index].start += timeBase; erased[index].finish += timeBase; erased[index].gone += timeBase
                }
            } else if let session, let begin = sessionStart(session)?.timeIntervalSince1970 {
                // Older rows: seconds into `session`; 1e9 marked characters typed after it, at an unknown time.
                let later = Date().timeIntervalSince1970
                let clock = { (times: [Double]) in times.map { $0 >= 1e9 ? later : begin + $0 } }
                (times, starts, prefix) = (clock(times), clock(starts), clock(prefix))
            } else if session != nil {
                (times, starts, prefix) = ([], [], [])
            }
            // Blocks saved before these moments were kept: the block appears with its first keystroke and is checked
            // right after its last one. A guess, but better than being there from the start of every replay.
            let clock = { (seconds: Double?) in seconds.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil } }
            let appeared = createdAt ?? clock((starts + times).min())
            let ticked = checkedAt ?? (checked == true ? clock(times.max()) : nil)
            return Block(rowID: rowID, kind: kind, text: text, checked: checked ?? false, pageID: pageID,
                         charTimes: times, charStarts: starts.count == times.count ? starts : times, writtenAt: writtenAt,
                         cells: cells?.map { $0.map { $0.block(rowID: nil, kind: .paragraph, sessionStart: sessionStart) } } ?? [],
                         createdAt: appeared, kindAt: kindAt, checkedAt: ticked,
                         previousKind: previousKind.flatMap(Kind.init(rawValue:)), typedPrefix: typedPrefix ?? "", prefixTimes: prefix,
                         ghosts: erased, deletedAt: deletedAt, style: style ?? TextStyle(), placement: placement)
        }
    }

    func encoded() -> String {
        String(decoding: (try? JSONEncoder().encode(Stored(self))) ?? Data(), as: UTF8.self)
    }

    /// Reads a stored row. Rows written before blocks had JSON bodies are plain text.
    static func decode(rowID: Int64, kind: String, content: Data, sessionStart: (UUID) -> Date? = { _ in nil }) -> Block {
        let kind = Kind(rawValue: kind) ?? .paragraph
        if let stored = try? JSONDecoder().decode(Stored.self, from: content) {
            return stored.block(rowID: rowID, kind: kind, sessionStart: sessionStart)
        }
        return Block(rowID: rowID, kind: kind, text: String(decoding: content, as: UTF8.self), createdAt: nil)
    }

    /// Changes the kind, moving the first `prefix` characters (the markdown or / command that asked for it) out of
    /// the text and keeping them for replay.
    mutating func convert(to newKind: Kind, consuming prefix: Int) {
        let cut = min(prefix, text.count)
        let timed = charTimes.count == text.count
        typedPrefix = String(text.prefix(cut))
        prefixTimes = timed ? Array(charTimes.prefix(cut)) : []
        text.removeFirst(cut)
        if timed { charTimes.removeFirst(cut) }
        if charStarts.count >= cut { charStarts.removeFirst(cut) }
        // Deleted characters inside the consumed shortcut go with it.
        ghosts = ghosts.filter { $0.at >= cut }.map { var ghost = $0; ghost.at -= cut; return ghost }
        previousKind = kind
        kind = newKind
        kindAt = timelineClock()
    }

    /// The block as it stood at `moment` during replay (nil: as it is now): its earlier kind with the shortcut
    /// still typed out before it changed, and unchecked before it was checked.
    func shown(at moment: Date?) -> Block {
        guard let moment else { return self }
        var block = self
        if let kindAt, kindAt > moment {
            block.kind = previousKind ?? .paragraph
            if !typedPrefix.isEmpty, prefixTimes.count == typedPrefix.count, charTimes.count == text.count {
                block.text = typedPrefix + text
                block.charStarts = prefixTimes + (charStarts.count == text.count ? charStarts : charTimes)
                block.charTimes = prefixTimes + charTimes
                block.ghosts = ghosts.map { var ghost = $0; ghost.at += typedPrefix.count; return ghost }
            }
        }
        if let checkedAt, checkedAt > moment { block.checked = false }
        return block
    }
}

/// A deleted character: what it was, when it was started, finished and deleted (clock seconds), and where it sat
/// (before the character now at `at`; ghosts at the same spot are kept in their order).
struct Ghost: Codable, Equatable {
    var character: String
    var start: Double
    var finish: Double
    var gone: Double
    var at: Int

    private enum CodingKeys: String, CodingKey { case character = "c", start = "s", finish = "f", gone = "g", at = "a" }
}

/// Records an edit typed by the person (`block.text` becomes `new`): one start and finish time per character (see `updateCharTimes`), and the
/// characters it deleted as ghosts. A character replaced at the same spot (composing ㅎ → 하) is not a deletion.
func recordEdit(_ block: inout Block, old: String, new: String, now: Double, unknown: Double = 0) {
    let before = Array(old), after = Array(new)
    let aligned = block.charTimes.count == before.count
    let times = aligned ? block.charTimes : Array(repeating: unknown, count: before.count)
    let starts = block.charStarts.count == before.count ? block.charStarts : times
    var prefix = 0
    while prefix < before.count, prefix < after.count, before[prefix] == after[prefix] { prefix += 1 }
    var suffix = 0
    while suffix < before.count - prefix, suffix < after.count - prefix,
          before[before.count - 1 - suffix] == after[after.count - 1 - suffix] { suffix += 1 }
    let end = before.count - suffix
    let inserted = after.count - prefix - suffix
    let replaced = min(end - prefix, inserted)
    // Ghosts in or at the edited stretch, and the newly deleted characters, in text order, all before `prefix`.
    var moved: [Ghost] = []
    var kept = block.ghosts.filter { $0.at < prefix }
    let later = block.ghosts.filter { $0.at > end }.map { var ghost = $0; ghost.at += inserted - (end - prefix); return ghost }
    for position in prefix...end {
        moved += block.ghosts.filter { $0.at == position }
        if position < end, position - prefix >= replaced {
            moved.append(Ghost(character: String(before[position]), start: starts[position], finish: times[position], gone: now, at: prefix))
        }
    }
    kept += moved.map { var ghost = $0; ghost.at = prefix; return ghost } + later
    block.ghosts = kept
    block.text = new
    (block.charTimes, block.charStarts) = updateCharTimes(old: old, new: new, times: block.charTimes, starts: block.charStarts,
                                                          now: now, unknown: unknown)
}

/// Every character a block has had, in text order, with when it showed: live characters (no `gone`) and ghosts.
/// Nil when the text has no times.
func replaySequence(_ block: Block) -> [(character: Character, start: Double, finish: Double, gone: Double?)]? {
    guard block.charTimes.count == block.text.count else { return nil }
    let starts = block.charStarts.count == block.text.count ? block.charStarts : block.charTimes
    let characters = Array(block.text)
    var sequence: [(character: Character, start: Double, finish: Double, gone: Double?)] = []
    var ghosts = block.ghosts[...]
    for index in 0...characters.count {
        while let ghost = ghosts.first, ghost.at <= index {
            sequence.append((Character(ghost.character), ghost.start, ghost.finish, ghost.gone))
            ghosts = ghosts.dropFirst()
        }
        if index < characters.count { sequence.append((characters[index], starts[index], block.charTimes[index], nil)) }
    }
    return sequence
}

/// Range selection follows the visible order, with Command toggling individual links.
struct NoteLinkSelection {
    private(set) var ids: Set<UUID> = []
    private var anchor: UUID?

    mutating func click(_ id: UUID, in order: [UUID], modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.shift), let anchor,
           let start = order.firstIndex(of: anchor), let end = order.firstIndex(of: id) {
            let range = order[min(start, end)...max(start, end)]
            ids = modifiers.contains(.command) ? ids.union(range) : Set(range)
        } else {
            if modifiers.contains(.command) {
                ids.formSymmetricDifference([id])
            } else {
                ids = [id]
            }
            anchor = id
        }
    }
}

/// Move the selected blocks as a group, keeping their relative order and their persistent row IDs.
func moveBlocks(_ ids: Set<UUID>, before next: UUID?, in blocks: inout [Block]) -> Bool {
    guard !ids.isEmpty, next.map({ !ids.contains($0) }) ?? true else { return false }
    let moving = blocks.filter { ids.contains($0.id) }
    var remaining = blocks.filter { !ids.contains($0.id) }
    let destination = next.flatMap { id in remaining.firstIndex { $0.id == id } } ?? remaining.endIndex
    remaining.insert(contentsOf: moving, at: destination)
    guard remaining != blocks else { return false }
    blocks = remaining
    return true
}

/// Shift each run of selected blocks by one visible slot without reordering the selection itself.
func stepBlocks(_ ids: Set<UUID>, visible: Set<UUID>, down: Bool, in blocks: inout [Block]) {
    let slots = blocks.indices.filter { visible.contains(blocks[$0].id) }
    let pairs = zip(slots, slots.dropFirst())
    let orderedPairs = down ? Array(pairs.reversed()) : Array(pairs)
    for (above, below) in orderedPairs {
        let (source, target) = down ? (above, below) : (below, above)
        if ids.contains(blocks[source].id), !ids.contains(blocks[target].id) {
            blocks.swapAt(source, target)
        }
    }
}

/// The nearest block before `index` that has not been deleted.
func liveIndex(before index: Int, in blocks: [Block]) -> Int? {
    blocks[..<index].lastIndex { $0.deletedAt == nil }
}

/// A new table: a header row and one empty row, or the given rows of text padded to the same width.
func makeTable(_ rows: [[String]] = [["", "", ""], ["", "", ""]]) -> [[Block]] {
    let width = rows.map(\.count).max() ?? 0
    return rows.map { row in (0..<width).map { Block(text: $0 < row.count ? row[$0] : "") } }
}

/// Rows of a markdown table typed or pasted into one block (`| a | b |`, separator lines skipped), or nil.
func markdownTable(_ text: String) -> [[String]]? {
    let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    guard !lines.isEmpty, lines.allSatisfy({ $0.count >= 2 && $0.hasPrefix("|") && $0.hasSuffix("|") }) else { return nil }
    let rows = lines.map { line in line.dropFirst().dropLast().split(separator: "|", omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: .whitespaces) } }
        .filter { row in !row.allSatisfy { cell in !cell.isEmpty && cell.allSatisfy { ":- ".contains($0) } } }
    guard rows.contains(where: { $0.count >= 2 }) else { return nil }
    return rows.count == 1 ? rows + [Array(repeating: "", count: rows[0].count)] : rows
}

enum TableMove { case next, previous, down }

extension Block {
    /// Whether the block (or table cell) is there at `moment` of a replay, or now when nil: made by then and not yet
    /// deleted.
    func present(at moment: Date?) -> Bool {
        if let deletedAt, moment.map({ deletedAt <= $0 }) ?? true { return false }
        if let moment, let createdAt, createdAt > moment { return false }
        return true
    }
}

/// The rows and columns of a table that are there at `moment` (now when nil). Deleting a row or column marks its
/// cells deleted, so replays before then still show it.
func tableLayout(_ cells: [[Block]], at moment: Date?) -> (rows: [Int], columns: [Int]) {
    let width = cells.map(\.count).max() ?? 0
    let rows = cells.indices.filter { r in cells[r].contains { $0.present(at: moment) } }
    let columns = (0..<width).filter { c in cells.contains { $0.indices.contains(c) && $0[c].present(at: moment) } }
    return (rows, columns)
}

/// An empty row for `table`; cells in deleted columns are born deleted so the column stays gone.
func newTableRow(_ table: Block) -> [Block] {
    let columns = Set(tableLayout(table.cells, at: nil).columns)
    let gone = timelineClock()
    return (0..<(table.cells.first?.count ?? 1)).map { columns.contains($0) || table.cells.isEmpty ? Block() : Block(deletedAt: gone) }
}

/// Tab, Shift-Tab and Return in a table cell: the cell to go to, adding a row past the last one. Deleted rows and
/// columns are skipped.
func tableStep(_ table: inout Block, row: Int, column: Int, _ move: TableMove) -> UUID? {
    let (rows, columns) = tableLayout(table.cells, at: nil)
    guard var r = rows.firstIndex(of: row), var c = columns.firstIndex(of: column) else { return nil }
    switch move {
    case .next: (r, c) = c + 1 < columns.count ? (r, c + 1) : (r + 1, 0)
    case .previous: (r, c) = c > 0 ? (r, c - 1) : (r - 1, columns.count - 1)
    case .down: r += 1
    }
    guard r >= 0 else { return nil }
    if r == rows.count {
        table.cells.append(newTableRow(table))
        return table.cells[table.cells.count - 1][columns[c]].id
    }
    return table.cells[rows[r]][columns[c]].id
}

/// Markdown typed at the start of a paragraph, as in Notion.
private let shortcuts: [(String, Block.Kind)] = [
    ("# ", .heading1), ("## ", .heading2), ("### ", .heading3), ("- ", .bullet), ("* ", .bullet), ("+ ", .bullet),
    ("[] ", .todo), ("[ ] ", .todo), ("[x] ", .todo), ("> ", .quote), ("\" ", .quote), ("```", .code),
]

/// Length of the markdown prefix at the start of `text` and the kind it makes (`1. ` and `1) ` for any number).
func markdownPrefix(_ text: String) -> (length: Int, kind: Block.Kind)? {
    if let (prefix, kind) = shortcuts.first(where: { text.hasPrefix($0.0) }) { return (prefix.count, kind) }
    let digits = text.prefix { $0.isASCII && $0.isNumber }
    let rest = text.dropFirst(digits.count)
    if !digits.isEmpty, rest.hasPrefix(". ") || rest.hasPrefix(") ") { return (digits.count + 2, .numbered) }
    return nil
}

/// Commands matching a `/query` typed in a paragraph, or nil when the block is not a slash command.
func slashMatches(_ text: String) -> [String]? {
    guard text.hasPrefix("/") else { return nil }
    let query = text.dropFirst().split(separator: "\n", omittingEmptySubsequences: false).first
        .map { $0.lowercased().trimmingCharacters(in: .whitespaces) } ?? ""
    return Block.Kind.commands.filter { command in
        query.isEmpty || command.hasPrefix(query) || (Block.Kind(rawValue: command)?.label.lowercased().contains(query) ?? false)
    }
}

/// Applies markdown shortcuts typed at the start of a paragraph. `---` makes a divider and returns the new empty
/// block under it, where the cursor goes.
func applyEdit(to blocks: inout [Block], at index: Int) -> UUID? {
    var block = blocks[index]
    guard block.kind == .paragraph else { return nil }
    if block.text == "---" || block.text == "***" {
        return insertDivider(&blocks, at: index)
    }
    guard let (length, kind) = markdownPrefix(block.text) else { return nil }
    if kind == .todo, block.text.hasPrefix("[x] ") { block.checked = true; block.checkedAt = timelineClock() }
    block.convert(to: kind, consuming: length)
    blocks[index] = block
    return nil
}

/// Turns the block into a divider and adds an empty block after it; returns that block's id.
func insertDivider(_ blocks: inout [Block], at index: Int) -> UUID {
    blocks[index].convert(to: .divider, consuming: blocks[index].text.count)
    let next = Block()
    blocks.insert(next, at: index + 1)
    return next.id
}

enum ArrowDirection { case up, down, left, right }

/// Where an arrow key leaving block `index` lands: the nearest text block that way, keeping the column for ↑/↓
/// (↑ lands on its last line, ↓ on its first). Nil at the top or bottom of the page.
func arrowTarget(_ blocks: [Block], from index: Int, _ direction: ArrowDirection, column: Int) -> (UUID, Int)? {
    let step = direction == .up || direction == .left ? -1 : 1
    var target = index + step
    while blocks.indices.contains(target),
          !Block.Kind.textKinds.contains(blocks[target].kind) || blocks[target].deletedAt != nil { target += step }
    guard blocks.indices.contains(target) else { return nil }
    let text = blocks[target].text
    switch direction {
    case .left: return (blocks[target].id, text.count)
    case .right: return (blocks[target].id, 0)
    case .up:
        let lastLine = text.lastIndex(of: "\n").map { text.distance(from: text.startIndex, to: $0) + 1 } ?? 0
        return (blocks[target].id, min(lastLine + column, text.count))
    case .down:
        let firstLine = text.firstIndex(of: "\n").map { text.distance(from: text.startIndex, to: $0) } ?? text.count
        return (blocks[target].id, min(column, firstLine))
    }
}

/// Return at character `offset`: the text after the cursor moves to a new block below, as in Notion.
/// Returns the new block's id, or nil when Return only turned an empty list item back into text.
func splitBlock(_ blocks: inout [Block], at index: Int, offset: Int) -> UUID? {
    var block = blocks[index]
    if block.text.isEmpty, block.kind != .paragraph {
        block.convert(to: .paragraph, consuming: 0)
        blocks[index] = block
        return nil
    }
    let characters = Array(block.text)
    let cut = min(max(offset, 0), characters.count)
    // For replay the text after the cursor leaves this block now (kept here as deleted characters, so earlier
    // moments still show it on this line) and arrives in the new block now.
    let now = timelineClock().timeIntervalSince1970
    let times = block.charTimes.count == characters.count ? block.charTimes
        : Array(repeating: block.writtenAt?.timeIntervalSince1970 ?? 0, count: characters.count)
    let starts = block.charStarts.count == characters.count ? block.charStarts : times
    var next = Block(kind: Block.Kind.listKinds.contains(block.kind) ? block.kind : .paragraph,
                     text: String(characters[cut...]),
                     charTimes: times[cut...].map { max($0, now) },
                     charStarts: starts[cut...].map { max($0, now) },
                     writtenAt: cut < characters.count ? block.writtenAt : nil)
    next.style = block.style
    (block.charTimes, block.charStarts) = (times, starts)
    recordEdit(&block, old: block.text, new: String(characters[..<cut]), now: now)
    blocks[index] = block
    blocks.insert(next, at: index + 1)
    return next.id
}

/// Characters `start..<end` of block `index` become their own block of `kind`, keeping the words, as when a dragged
/// selection is turned into code or a heading. The text before and after stays as it was. Returns the new block's id.
func turnIntoBlock(_ blocks: inout [Block], at index: Int, from start: Int, to end: Int, kind: Block.Kind) -> UUID {
    let original = blocks[index].kind
    let count = blocks[index].text.count
    let (start, end) = (min(max(start, 0), count), min(max(end, 0), count))
    if end < count, let tail = splitBlock(&blocks, at: index, offset: end),
       let at = blocks.firstIndex(where: { $0.id == tail }) { blocks[at].kind = original }
    var target = index
    if start > 0, let middle = splitBlock(&blocks, at: index, offset: start),
       let at = blocks.firstIndex(where: { $0.id == middle }) { target = at }
    if blocks[target].kind != kind { blocks[target].convert(to: kind, consuming: 0) }
    return blocks[target].id
}

/// How a text block looks beyond its kind. Nil fields keep the kind's own look.
/// A floating element's frame on its page, in page units (the page is `InkDocument.width` units wide).
struct Placement: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    /// Last known height, so the page can grow to hold the element before its content loads.
    var height: Double?
}

struct TextStyle: Codable, Equatable {
    var font: String?
    var size: Double?
    var bold: Bool?
    var italic: Bool?
    var underline: Bool?
    var color: String?
    /// "left", "center" or "right".
    var align: String?

    /// `base` (the kind's font) in this style's family, size and weight.
    func font(from base: NSFont) -> NSFont {
        let manager = NSFontManager.shared
        var font = base
        if let family = self.font { font = manager.convert(font, toFamily: family) }
        if let size { font = manager.convert(font, toSize: size) }
        if bold == true { font = manager.convert(font, toHaveTrait: .boldFontMask) }
        if italic == true { font = manager.convert(font, toHaveTrait: .italicFontMask) }
        return font
    }

    var nsColor: NSColor? { color.flatMap(rgb).map { NSColor(red: $0.red, green: $0.green, blue: $0.blue, alpha: 1) } }

    var alignment: NSTextAlignment {
        switch align { case "center": .center; case "right": .right; default: .natural }
    }
}

/// The block being typed in, so the format bar can show and change its style.
@MainActor final class TextFormatTarget: ObservableObject {
    static let shared = TextFormatTarget()
    @Published private(set) var style: TextStyle?
    private var apply: ((TextStyle) -> Void)?

    func attach(_ style: TextStyle, apply: @escaping (TextStyle) -> Void) {
        self.style = style
        self.apply = apply
    }

    func change(_ edit: (inout TextStyle) -> Void) {
        guard var style, let apply else { return }
        edit(&style)
        self.style = style
        apply(style)
    }
}

/// Backspace at the start of a block: a list item becomes text first; text joins the block above.
/// Returns where the cursor goes (block id and character offset), or nil when nothing moved.
func mergeBackward(_ blocks: inout [Block], at index: Int) -> (UUID, Int)? {
    if blocks[index].kind != .paragraph, Block.Kind.textKinds.contains(blocks[index].kind) {
        blocks[index].convert(to: .paragraph, consuming: 0)
        return (blocks[index].id, 0)
    }
    // Deleted blocks in between are skipped. A divider above goes away first, as if it were one character.
    guard let above = liveIndex(before: index, in: blocks) else { return nil }
    if blocks[above].kind == .divider {
        blocks[above].deletedAt = timelineClock()
        return (blocks[index].id, 0)
    }
    guard Block.Kind.textKinds.contains(blocks[above].kind) else { return nil }
    var previous = blocks[above]
    let current = blocks[index]
    let offset = previous.text.count
    // Text without times counts as written when its block was.
    let times = { (block: Block) in
        block.charTimes.count == block.text.count ? block.charTimes
            : Array(repeating: block.writtenAt?.timeIntervalSince1970 ?? 0, count: block.text.count)
    }
    let starts = { (block: Block) in block.charStarts.count == block.text.count ? block.charStarts : times(block) }
    // For replay the lower block stays, deleted now, so earlier moments show it as its own line; its text arrives
    // on the upper line now.
    let now = timelineClock().timeIntervalSince1970
    if !current.text.isEmpty {
        (previous.charTimes, previous.charStarts) = (times(previous) + times(current).map { max($0, now) },
                                                     starts(previous) + starts(current).map { max($0, now) })
    }
    previous.text += current.text
    if previous.writtenAt == nil { previous.writtenAt = current.writtenAt }
    blocks[above] = previous
    blocks[index].deletedAt = Date(timeIntervalSince1970: now)
    return (previous.id, offset)
}

/// Keeps one finish time and one start time per character across an edit. Unchanged characters keep theirs; new
/// ones finish `now`; ones that had no time count as there since `unknown`. A character replacing one at the same spot (an input method composing ㅎ → 하 → 한, or 한 → 하나)
/// keeps the start of the one it replaced, so replay can show it being composed.
func updateCharTimes(old: String, new: String, times: [Double], starts: [Double], now: Double,
                     unknown: Double = 0) -> (times: [Double], starts: [Double]) {
    let before = Array(old), after = Array(new)
    let known = times.count == before.count ? times : Array(repeating: unknown, count: before.count)
    let knownStarts = starts.count == before.count ? starts : known
    var prefix = 0
    while prefix < before.count, prefix < after.count, before[prefix] == after[prefix] { prefix += 1 }
    var suffix = 0
    while suffix < before.count - prefix, suffix < after.count - prefix,
          before[before.count - 1 - suffix] == after[after.count - 1 - suffix] { suffix += 1 }
    let removed = before.count - prefix - suffix
    let inserted = after.count - prefix - suffix
    let newStarts = (0..<inserted).map { $0 < removed ? min(knownStarts[prefix + $0], now) : now }
    return (Array(known[..<prefix]) + Array(repeating: now, count: inserted) + Array(known[(before.count - suffix)...]),
            Array(knownStarts[..<prefix]) + newStarts + Array(knownStarts[(before.count - suffix)...]))
}

/// The stages a Hangul syllable is typed through: 한 → ["ㅎ", "하", "한"]. Other characters are one stage.
func compositionStages(_ character: Character) -> [String] {
    guard character.unicodeScalars.count == 1, let value = character.unicodeScalars.first?.value,
          (0xAC00...0xD7A3).contains(value) else { return [String(character)] }
    let initials = Array("ㄱㄲㄴㄷㄸㄹㅁㅂㅃㅅㅆㅇㅈㅉㅊㅋㅌㅍㅎ")
    let index = Int(value - 0xAC00)
    let initial = index / 588, vowel = index % 588 / 28, final = index % 28
    let open = Character(UnicodeScalar(UInt32(0xAC00 + initial * 588 + vowel * 28))!)
    return [String(initials[initial]), String(open)] + (final == 0 ? [] : [String(character)])
}

struct ReplayGlyphs: Equatable {
    /// What to draw, one entry per visible character (a partly composed syllable shows its current stage).
    var pieces: [String]
    /// Index into `pieces` of the character typed last; the cursor line goes under it.
    var cursor: Int?
    /// Clock time of the newest keystroke shown; the cursor stays solid right after it.
    var lastKeystroke: Double
    /// Characters still to be typed that stay in the text, drawn faintly where they will appear: the text to put
    /// before `pieces[index]` (or after the last piece, at `pieces.count`).
    var upcoming: [Int: String] = [:]

    var text: String { pieces.joined() }
}

/// What a block showed at `moment` of a replay: characters started by then, a syllable mid-composition at its stage.
func replayText(_ block: Block, at moment: Date) -> ReplayGlyphs {
    let seconds = moment.timeIntervalSince1970
    if let sequence = replaySequence(block) {
        var glyphs = ReplayGlyphs(pieces: [], cursor: nil, lastKeystroke: -.infinity)
        for (character, start, finish, gone) in sequence {
            if start > seconds {
                // Not typed yet: previewed if it stays, not if it will be deleted again.
                if gone == nil { glyphs.upcoming[glyphs.pieces.count, default: ""].append(character) }
                continue
            }
            if let gone, gone <= seconds {
                // Deleted by now: the caret sits where it was deleted, under the character before it.
                if gone >= glyphs.lastKeystroke { glyphs.lastKeystroke = gone; glyphs.cursor = glyphs.pieces.isEmpty ? nil : glyphs.pieces.count - 1 }
                continue
            }
            let piece: String
            let stages = compositionStages(character)
            if seconds >= finish || finish <= start || stages.count == 1 {
                piece = String(character)
            } else {
                let step = Int((seconds - start) / (finish - start) * Double(stages.count - 1))
                piece = stages[min(step, stages.count - 2)]
            }
            let keystroke = min(seconds, finish)
            if keystroke >= glyphs.lastKeystroke { glyphs.lastKeystroke = keystroke; glyphs.cursor = glyphs.pieces.count }
            glyphs.pieces.append(piece)
        }
        return glyphs
    }
    if let writtenAt = block.writtenAt, writtenAt > moment {
        return ReplayGlyphs(pieces: [], cursor: nil, lastKeystroke: -.infinity, upcoming: block.text.isEmpty ? [:] : [0: block.text])
    }
    return ReplayGlyphs(pieces: [block.text], cursor: nil, lastKeystroke: -.infinity)
}

/// What an embed block loads: video sites become their player page, a bare domain gets https. Nil if not a web link.
func embedTarget(_ text: String) -> (url: URL, video: Bool)? {
    var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if !raw.contains("://"), raw.contains("."), !raw.contains(" ") { raw = "https://" + raw }
    guard let url = URL(string: raw), url.scheme == "https" || url.scheme == "http", let host = url.host?.lowercased() else { return nil }
    let safe = { (id: String) in !id.isEmpty && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") } }
    let path = url.pathComponents.filter { $0 != "/" }
    var video: String?
    if host.hasSuffix("youtube.com") {
        if path.first == "watch" { video = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "v" }?.value }
        else if ["shorts", "embed", "live"].contains(path.first ?? ""), path.count > 1 { video = path[1] }
        if let id = video, safe(id) { return (URL(string: "https://www.youtube.com/embed/\(id)")!, true) }
    } else if host == "youtu.be", let id = path.first, safe(id) {
        return (URL(string: "https://www.youtube.com/embed/\(id)")!, true)
    } else if host.hasSuffix("vimeo.com"), let id = path.last, id.allSatisfy(\.isNumber), !id.isEmpty {
        return (URL(string: "https://player.vimeo.com/video/\(id)")!, true)
    }
    return (url, false)
}

/// Only content-addressed names created by the core may become local media URLs.
func localMediaURL(_ text: String) -> URL? {
    guard text.hasPrefix("asset:media-") else { return nil }
    let name = String(text.dropFirst("asset:".count))
    let parts = name.split(separator: ".")
    guard parts.count == 2, parts[0].hasPrefix("media-"), parts[0].count == 70,
          parts[0].dropFirst(6).allSatisfy({ $0.isHexDigit }),
          ["png", "jpg", "jpeg", "gif", "webp", "mp4", "webm"].contains(String(parts[1])) else { return nil }
    return URL(fileURLWithPath: peerNotesDirectory).appendingPathComponent("notes/assets", isDirectory: true).appendingPathComponent(name)
}

/// Indices of the characters a block shows at `moment` of a replay: those started by then; text without times
/// shows whole from when it was written.
func replayVisible(_ block: Block, at moment: Date) -> [Int] {
    if block.charTimes.count == block.text.count {
        let starts = block.charStarts.count == block.text.count ? block.charStarts : block.charTimes
        return starts.indices.filter { starts[$0] <= moment.timeIntervalSince1970 }
    }
    if let writtenAt = block.writtenAt, writtenAt > moment { return [] }
    return Array(0..<block.text.count)
}

/// Characters in the order replay reveals them. The first n of these are what showed when n were visible.
func replayOrder(_ block: Block) -> [Int] {
    let count = block.text.count
    guard block.charTimes.count == count else { return Array(0..<count) }
    let starts = block.charStarts.count == count ? block.charStarts : block.charTimes
    return (0..<count).sorted { (starts[$0], $0) < (starts[$1], $1) }
}

/// Where a cursor at `offset` in the visible characters sits in the whole text: right after the visible character
/// before it, so characters typed later in the recording stay after what is typed now.
func visibleToFull(_ offset: Int, shown: [Int]) -> Int {
    offset > 0 && !shown.isEmpty ? shown[min(offset, shown.count) - 1] + 1 : 0
}

/// Applies an edit of the visible characters (`old` → `new`, `shown` their indices in `full`) to the whole text,
/// leaving characters not yet replayed where they are.
func spliceVisibleEdit(full: String, shown: [Int], old: String, new: String) -> String {
    let characters = Array(full), before = Array(old), after = Array(new)
    var prefix = 0
    while prefix < before.count, prefix < after.count, before[prefix] == after[prefix] { prefix += 1 }
    var suffix = 0
    while suffix < before.count - prefix, suffix < after.count - prefix,
          before[before.count - 1 - suffix] == after[after.count - 1 - suffix] { suffix += 1 }
    let removed = Set(shown[prefix..<(before.count - suffix)])
    let insertAt = visibleToFull(prefix, shown: shown)
    var result: [Character] = []
    for index in 0...characters.count {
        if index == insertAt { result += after[prefix..<(after.count - suffix)] }
        if index < characters.count, !removed.contains(index) { result.append(characters[index]) }
    }
    return String(result)
}

/// Notion-style keys inside a block.
enum BlockShortcut: Equatable { case kind(Block.Kind), toggleCheck, duplicate, moveUp, moveDown }

/// The block shortcut for a key press (`keyCode` as macOS reports it, so it works with any keyboard layout or
/// input method): ⌘⌥0 text, ⌘⌥1–3 headings, ⌘⌥4 to-do, ⌘⌥5 bullet, ⌘⌥6 numbered, ⌘⌥7 quote, ⌘⌥8 code,
/// ⌘↩ check, ⌘D duplicate, ⌘⇧↑/↓ move.
func blockShortcut(keyCode: UInt16, command: Bool, option: Bool, shift: Bool) -> BlockShortcut? {
    guard command else { return nil }
    if option, !shift {
        let kinds: [UInt16: Block.Kind] = [29: .paragraph, 18: .heading1, 19: .heading2, 20: .heading3, 21: .todo,
                                          23: .bullet, 22: .numbered, 26: .quote, 28: .code]
        return kinds[keyCode].map(BlockShortcut.kind)
    }
    switch (keyCode, option, shift) {
    case (36, false, false): return .toggleCheck
    case (2, false, false): return .duplicate
    case (126, false, true): return .moveUp
    case (125, false, true): return .moveDown
    default: return nil
    }
}

/// A copy of `block` placed after it. Its characters keep the times they were typed (so "play from here" finds the
/// original typing); the copy itself appears, and counts as checked, from now.
func duplicate(_ block: Block) -> Block {
    let now = timelineClock()
    return Block(kind: block.kind, text: block.text, checked: block.checked, pageID: block.pageID,
                 charTimes: block.charTimes, charStarts: block.charStarts, writtenAt: block.writtenAt,
                 cells: block.cells.map { $0.filter { $0.deletedAt == nil }.map { duplicate($0) } }.filter { !$0.isEmpty },
                 createdAt: now, checkedAt: block.checked ? now : nil)
}

/// Permanently drops what was deleted (blocks, characters, table rows and columns), for "Clean up deleted items".
/// Replays no longer show those deletions afterwards. Returns the blocks and how many blocks and characters went.
func purgeDeleted(_ blocks: [Block]) -> (blocks: [Block], removedBlocks: Int, characters: Int) {
    var characters = 0
    func clean(_ block: Block) -> Block {
        var block = block
        characters += block.ghosts.count
        block.ghosts = []
        if !block.cells.isEmpty {
            let (rows, columns) = tableLayout(block.cells, at: nil)
            block.cells = rows.map { r in columns.filter { block.cells[r].indices.contains($0) }.map { clean(block.cells[r][$0]) } }
        }
        return block
    }
    let kept = blocks.filter { $0.deletedAt == nil }.map(clean)
    return (kept, blocks.count - kept.count, characters)
}
