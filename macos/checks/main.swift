// Self-check for block editing and replay timing (no XCTest with Command Line Tools). Run: macos/checks/run.sh
import Foundation

// Blocks.swift finds media under the data folder; the checks never touch real files.
let peerNotesDirectory = NSTemporaryDirectory()

var blocks = [Block(text: "## Title")]
_ = applyEdit(to: &blocks, at: 0)
precondition(blocks[0].kind == .heading2 && blocks[0].text == "Title")
// Markdown shortcuts.
for (typed, kind, rest) in [("### a", Block.Kind.heading3, "a"), ("12. a", .numbered, "a"), ("1) a", .numbered, "a"),
                            ("[ ] a", .todo, "a"), ("```", .code, ""), ("> a", .quote, "a"), ("+ a", .bullet, "a"), ("1.5", .paragraph, "1.5")] {
    var one = [Block(text: typed)]
    _ = applyEdit(to: &one, at: 0)
    precondition(one[0].kind == kind && one[0].text == rest, typed)
}
var done = [Block(text: "[x] a")]
_ = applyEdit(to: &done, at: 0)
precondition(done[0].checked)
// --- makes a divider with a new block under it; Backspace there removes the divider.
blocks = [Block(text: "---")]
let afterDivider = applyEdit(to: &blocks, at: 0)
precondition(blocks.map(\.kind) == [.divider, .paragraph] && afterDivider == blocks[1].id)
precondition(mergeBackward(&blocks, at: 1)?.0 == afterDivider && blocks.count == 2 && blocks[0].deletedAt != nil)
// Arrows skip non-text blocks and keep the column on ↑/↓.
blocks = [Block(text: "ab\ncdef"), Block(kind: .divider), Block(text: "xy\nz")]
precondition(arrowTarget(blocks, from: 2, .up, column: 3)! == (blocks[0].id, 6))
precondition(arrowTarget(blocks, from: 0, .down, column: 5)! == (blocks[2].id, 2))
precondition(arrowTarget(blocks, from: 2, .left, column: 0)! == (blocks[0].id, 7))
precondition(arrowTarget(blocks, from: 0, .right, column: 0)! == (blocks[2].id, 0))
precondition(arrowTarget(blocks, from: 0, .up, column: 0) == nil)

// Return splits at the cursor; lists continue. For replay the moved text stays on the first line until the split
// (as deleted characters there) and shows on the new line from then.
timelineClock = { Date(timeIntervalSince1970: 10) }
blocks = [Block(kind: .bullet, text: "abcd", charTimes: [1, 2, 3, 4])]
let next = splitBlock(&blocks, at: 0, offset: 2)
precondition(blocks.map(\.text) == ["ab", "cd"] && blocks.map(\.kind) == [.bullet, .bullet])
precondition(blocks.map(\.charTimes) == [[1, 2], [10, 10]] && next == blocks[1].id)
precondition(replayText(blocks[0], at: Date(timeIntervalSince1970: 5)).text == "abcd" && replayText(blocks[0], at: Date(timeIntervalSince1970: 10)).text == "ab")
// Before typing, the replay previews what stays ("ab"), not what moves to the next line ("cd").
let preview = replayText(blocks[0], at: Date(timeIntervalSince1970: 0.5))
precondition(preview.pieces.isEmpty && preview.upcoming == [0: "ab"], "\(preview)")
precondition(replayText(blocks[0], at: Date(timeIntervalSince1970: 1.5)).upcoming == [1: "b"])
// Return on an empty list item leaves the list.
blocks = [Block(kind: .todo)]
precondition(splitBlock(&blocks, at: 0, offset: 0) == nil && blocks.count == 1 && blocks[0].kind == .paragraph)
// Backspace at the start joins the block above and puts the cursor at the seam.
// For replay the lower line stays as its own block until the join, and its text reaches the upper line then.
blocks = [Block(text: "ab", charTimes: [1, 2]), Block(text: "cd", charTimes: [3, 4])]
let merged = mergeBackward(&blocks, at: 1)
precondition(blocks[0].text == "abcd" && blocks[0].charTimes == [1, 2, 10, 10] && merged?.1 == 2)
precondition(blocks.count == 2 && blocks[1].text == "cd" && blocks[1].deletedAt == Date(timeIntervalSince1970: 10))
precondition(replayText(blocks[0], at: Date(timeIntervalSince1970: 5)).text == "ab")
timelineClock = { Date() }
blocks = [Block(text: "a"), Block(kind: .quote, text: "q")]
_ = mergeBackward(&blocks, at: 1)
precondition(blocks.count == 2 && blocks[1].kind == .paragraph)

precondition(slashMatches("hello") == nil)
precondition(slashMatches("/")?.count == Block.Kind.commands.count)
precondition(slashMatches("/pd")?.first == "pdf")

// Character times survive typing, deletion and insertion in the middle.
precondition(updateCharTimes(old: "ab", new: "abc", times: [1, 2], starts: [1, 2], now: 9).times == [1, 2, 9])
precondition(updateCharTimes(old: "abc", new: "ac", times: [1, 2, 3], starts: [1, 2, 3], now: 9).times == [1, 3])
precondition(updateCharTimes(old: "ac", new: "abc", times: [1, 3], starts: [1, 3], now: 9).times == [1, 9, 3])
// Composing 한: ㅎ at 1, 하 at 2, 한 at 3 keeps the start of the first stroke; 한 + ㅏ → 하나 keeps it too.
var t = updateCharTimes(old: "", new: "ㅎ", times: [], starts: [], now: 1)
t = updateCharTimes(old: "ㅎ", new: "하", times: t.times, starts: t.starts, now: 2)
t = updateCharTimes(old: "하", new: "한", times: t.times, starts: t.starts, now: 3)
precondition(t.times == [3] && t.starts == [1])
t = updateCharTimes(old: "한", new: "하나", times: t.times, starts: t.starts, now: 4)
precondition(t.times == [4, 4] && t.starts == [1, 4])

precondition(compositionStages("한") == ["ㅎ", "하", "한"])
precondition(compositionStages("하") == ["ㅎ", "하"])
precondition(compositionStages("a") == ["a"])

// Replay builds the syllable up between its start and finish; the cursor sits under the newest character.
// Times are clock seconds; `at(x)` is the moment x seconds after 1970.
let at = { (seconds: Double) in Date(timeIntervalSince1970: seconds) }
let session = UUID()
let start = Date(timeIntervalSince1970: 1000)
let korean = Block(text: "가한", charTimes: [1, 7], charStarts: [1, 4])
precondition(replayText(korean, at: at(4.5)).pieces == ["가", "ㅎ"])
precondition(replayText(korean, at: at(6)).pieces == ["가", "하"])
precondition(replayText(korean, at: at(4.5)).upcoming.isEmpty && replayText(korean, at: at(0.5)).upcoming == [0: "가한"])
precondition(replayText(Block(text: "old"), at: at(0)).upcoming.isEmpty, "untimed text shows as it is")
let finished = replayText(korean, at: at(8))
precondition(finished.pieces == ["가", "한"] && finished.cursor == 1 && finished.lastKeystroke == 7)
let typed = Block(text: "abc", charTimes: [1, 5, 3])
let replay = replayText(typed, at: at(3))
precondition(replay.text == "ac" && replay.cursor == 1)
let english = Block(text: "a", charTimes: [3], charStarts: [1])
precondition(replayText(english, at: at(2)).text == "a")
let later = Block(text: "later", writtenAt: start.addingTimeInterval(10))
precondition(replayText(later, at: start.addingTimeInterval(3)).text.isEmpty)
// One block typed across two recordings: each replay shows its own typing, the other's text by when it was typed.
let twoRecordings = Block(text: "ab", charTimes: [1005, 2005])
precondition(replayText(twoRecordings, at: at(1006)).text == "a" && replayText(twoRecordings, at: at(2006)).text == "ab")
// Joining blocks keeps both sets of times; text without times counts as written with its block.
timelineClock = { at(40) }
blocks = [Block(text: "a", charTimes: [1005]), Block(text: "b", writtenAt: at(50))]
_ = mergeBackward(&blocks, at: 1)
precondition(blocks[0].charTimes == [1005, 50])
timelineClock = { Date() }
// Rows saved as seconds into a recording move onto the clock; times stored compactly come back.
let legacy = Data(#"{"text":"ab","session":"\#(session.uuidString)","charTimes":[1,1000000000]}"#.utf8)
let migrated = Block.decode(rowID: 9, kind: "paragraph", content: legacy) { $0 == session ? start : nil }
precondition(migrated.charTimes[0] == 1001 && migrated.charTimes[1] > 1_700_000_000)
let precise = Block(text: "xy", charTimes: [1_764_800_000.123, 1_764_800_001.5], charStarts: [1_764_799_999.9, 1_764_800_001.5])
let reloaded = Block.decode(rowID: 10, kind: "paragraph", content: Data(precise.encoded().utf8))
precondition(zip(reloaded.charTimes, precise.charTimes).allSatisfy { abs($0 - $1) < 0.006 } && abs(reloaded.charStarts[0] - 1_764_799_999.9) < 0.006)

// Strokes grow point by point by clock time; strokes from after the moment are hidden; erased ones go when erased.
let line = [InkPoint(x: 0, y: 0), InkPoint(x: 1, y: 1), InkPoint(x: 2, y: 2)]
let stroke = InkStroke(points: line, width: 2, color: "#000", pointTimes: [1001, 1002, 1003], erasedAt: at(2005))
precondition(replayPoints(stroke, at: at(1002)).count == 2)
precondition(replayPoints(stroke, at: at(2004)).count == 3 && replayPoints(stroke, at: at(2005)).isEmpty)
let future = InkStroke(points: [InkPoint(x: 0, y: 0)], width: 2, color: "#000", createdAt: start.addingTimeInterval(60))
precondition(replayPoints(future, at: start.addingTimeInterval(2)).isEmpty)
// Strokes saved as seconds into a recording move onto the clock; stored times come back to the hundredth.
let old = InkDocument(width: 100, height: 100, strokes: [InkStroke(points: line, width: 2, color: "#000", pointTimes: [1, 2, 3], session: session)])
let clocked = old.movedOntoClock { $0 == session ? start : nil }
precondition(clocked.strokes[0].pointTimes == [1001, 1002, 1003] && clocked.strokes[0].session == nil && clocked.strokes[0].createdAt == start)
precondition(old.movedOntoClock { _ in nil }.strokes[0].pointTimes.isEmpty)
let precisely = InkStroke(points: line, width: 2, color: "#000", pointTimes: [1_764_800_000.123, 1_764_800_000.5, 1_764_800_001])
let back = try! JSONDecoder().decode(InkStroke.self, from: JSONEncoder().encode(precisely))
precondition(zip(back.pointTimes, precisely.pointTimes).allSatisfy { abs($0 - $1) < 0.006 })

// Rows saved before blocks had JSON bodies still load as text.
precondition(Block.decode(rowID: 1, kind: "embed", content: Data("https://x.y".utf8)).text == "https://x.y")
let roundTrip = Block.decode(rowID: 2, kind: "todo", content: Data(Block(kind: .todo, text: "t", checked: true, charTimes: [3], charStarts: [2]).encoded().utf8))
precondition(roundTrip.checked && roundTrip.text == "t" && roundTrip.charStarts == [2] && roundTrip.charTimes == [3])

// Replay shows the shortcut typed, then the new kind from when it changed.
let typedAt = Date(timeIntervalSince1970: 2000)
timelineClock = { typedAt }
var heading = [Block(text: "## Hi", charTimes: [1, 2, 3, 4, 5])]
_ = applyEdit(to: &heading, at: 0)
precondition(heading[0].typedPrefix == "## " && heading[0].prefixTimes == [1, 2, 3] && heading[0].charTimes == [4, 5])
let before = heading[0].shown(at: typedAt.addingTimeInterval(-1))
precondition(before.kind == .paragraph && before.text == "## Hi" && before.charTimes == [1, 2, 3, 4, 5])
precondition(replayText(before, at: at(2.5)).text == "##")
precondition(heading[0].shown(at: typedAt).kind == .heading2 && heading[0].shown(at: typedAt).text == "Hi")
var todo = Block(kind: .todo, text: "t", checked: true, checkedAt: typedAt)
precondition(!todo.shown(at: typedAt.addingTimeInterval(-1)).checked && todo.shown(at: typedAt).checked)
todo.convert(to: .quote, consuming: 0)
precondition(todo.shown(at: typedAt.addingTimeInterval(-1)).kind == .todo)
timelineClock = { Date() }

// Tables: markdown rows, Tab past the end adds a row, cells survive storage.
precondition(markdownTable("| a | b |") == [["a", "b"], ["", ""]])
precondition(markdownTable("| a | b |\n|---|:-:|\n| 1 | 2 |") == [["a", "b"], ["1", "2"]])
precondition(markdownTable("not | a table") == nil && markdownTable("|x|") == nil)
var table = Block(kind: .table, cells: makeTable([["a", "b"]]))
precondition(tableStep(&table, row: 0, column: 0, .next) == table.cells[0][1].id)
let added = tableStep(&table, row: 0, column: 1, .next)
precondition(table.cells.count == 2 && added == table.cells[1][0].id)
precondition(tableStep(&table, row: 0, column: 0, .previous) == nil)
let stored = Block.decode(rowID: 3, kind: "table", content: Data(table.encoded().utf8))
precondition(stored.cells.map { $0.map(\.text) } == [["a", "b"], ["", ""]])

// Embeds: video pages become players, bare domains get https.
precondition(embedTarget("https://www.youtube.com/watch?v=abc_12-X&t=3")! == (URL(string: "https://www.youtube.com/embed/abc_12-X")!, true))
precondition(embedTarget("youtu.be/xyz")?.url.absoluteString == "https://www.youtube.com/embed/xyz")
precondition(embedTarget("https://vimeo.com/12345")?.url.absoluteString == "https://player.vimeo.com/video/12345")
precondition(embedTarget("figma.com/file/1")! == (URL(string: "https://figma.com/file/1")!, false))
precondition(embedTarget("not a link") == nil && embedTarget("javascript:alert(1)") == nil)

// Editing during replay touches only what has been replayed; later text stays put.
let partly = Block(text: "abXYcd", charTimes: [1, 2, 9, 9, 3, 4])
precondition(replayVisible(partly, at: at(5)) == [0, 1, 4, 5])
precondition(replayOrder(partly).prefix(4).sorted() == [0, 1, 4, 5])
precondition(spliceVisibleEdit(full: "abXYcd", shown: [0, 1, 4, 5], old: "abcd", new: "ab!cd") == "ab!XYcd")
precondition(spliceVisibleEdit(full: "abXYcd", shown: [0, 1, 4, 5], old: "abcd", new: "acd") == "aXYcd")
precondition(spliceVisibleEdit(full: "abXYcd", shown: [0, 1, 4, 5], old: "abcd", new: "abcd?") == "abXYcd?")
precondition(spliceVisibleEdit(full: "XY", shown: [], old: "", new: "q") == "qXY")
precondition(visibleToFull(2, shown: [0, 1, 4, 5]) == 2 && visibleToFull(4, shown: [0, 1, 4, 5]) == 6)

// Blocks saved without these moments appear with their first keystroke and are checked after their last.
let oldTodo = Block.decode(rowID: 11, kind: "todo", content: Data(#"{"text":"ab","checked":true,"timeBase":500,"charTimes":[1,3]}"#.utf8))
precondition(oldTodo.createdAt == at(501) && oldTodo.checkedAt == at(503))
precondition(Block.decode(rowID: 12, kind: "paragraph", content: Data(#"{"text":""}"#.utf8)).createdAt == nil)

// Deleted characters stay as ghosts: replay shows them typed, then gone; composing is not deleting.
var edited = Block()
recordEdit(&edited, old: "", new: "abc", now: 10)
recordEdit(&edited, old: "abc", new: "ac", now: 20)
precondition(edited.ghosts == [Ghost(character: "b", start: 10, finish: 10, gone: 20, at: 1)])
precondition(replayText(edited, at: at(15)).text == "abc" && replayText(edited, at: at(25)).text == "ac")
let deletion = replayText(edited, at: at(21))
precondition(deletion.cursor == 0 && deletion.lastKeystroke == 20)
recordEdit(&edited, old: "ac", new: "a", now: 30)
precondition(edited.ghosts.map(\.character) == ["b", "c"] && edited.ghosts.allSatisfy { $0.at == 1 })
precondition(replayText(edited, at: at(25)).text == "ac")
recordEdit(&edited, old: "a", new: "Xa", now: 40)
precondition(edited.ghosts.allSatisfy { $0.at == 2 })
var composing = Block()
recordEdit(&composing, old: "", new: "ㅎ", now: 1)
recordEdit(&composing, old: "ㅎ", new: "하", now: 2)
precondition(composing.ghosts.isEmpty)
// Ghosts follow their text through Return and Backspace-joins, and survive storage.
timelineClock = { at(9) }
var lines = [Block(text: "ab", charTimes: [1, 2], ghosts: [Ghost(character: "x", start: 1, finish: 1, gone: 3, at: 2)])]
_ = splitBlock(&lines, at: 0, offset: 1)
precondition(lines[0].text == "a" && lines[0].ghosts.map(\.character) == ["b", "x"] && lines[0].ghosts.allSatisfy { $0.at == 1 })
precondition(replayText(lines[0], at: at(2)).text == "abx" && replayText(lines[0], at: at(5)).text == "ab")
let ghostly = Block.decode(rowID: 13, kind: "paragraph", content: Data(lines[0].encoded().utf8))
precondition(ghostly.ghosts.last.map { $0.character == "x" && abs($0.gone - 3) < 0.006 && $0.at == 1 } == true)
timelineClock = { Date() }
// Deleted blocks are skipped by arrows and Backspace-joins; a divider is deleted, not removed.
var page = [Block(text: "a"), Block(text: "gone", deletedAt: at(5)), Block(text: "b")]
precondition(arrowTarget(page, from: 2, .up, column: 0)!.0 == page[0].id)
_ = mergeBackward(&page, at: 2)
precondition(page.count == 3 && page[0].text == "ab" && page[1].deletedAt != nil && page[2].deletedAt != nil)
page = [Block(kind: .divider), Block(text: "x")]
_ = mergeBackward(&page, at: 1)
precondition(page.count == 2 && page[0].deletedAt != nil)

// Deleted table rows and columns stay for replay; Tab skips them; new rows keep deleted columns gone.
timelineClock = { at(0) }
var grid = Block(kind: .table, cells: makeTable([["a", "b", "c"], ["d", "e", "f"], ["g", "h", "i"]]))
timelineClock = { Date() }
for r in grid.cells.indices { grid.cells[r][1].deletedAt = at(100) }
for c in grid.cells[1].indices where grid.cells[1][c].deletedAt == nil { grid.cells[1][c].deletedAt = at(200) }
precondition(tableLayout(grid.cells, at: nil) == ([0, 2], [0, 2]))
precondition(tableLayout(grid.cells, at: at(150)) == ([0, 1, 2], [0, 2]))
precondition(tableLayout(grid.cells, at: at(50)) == ([0, 1, 2], [0, 1, 2]))
precondition(tableStep(&grid, row: 0, column: 0, .next) == grid.cells[0][2].id)
precondition(tableStep(&grid, row: 0, column: 2, .next) == grid.cells[2][0].id)
precondition(tableStep(&grid, row: 0, column: 0, .down) == grid.cells[2][0].id)
let appended = tableStep(&grid, row: 2, column: 2, .next)
precondition(grid.cells.count == 4 && appended == grid.cells[3][0].id && grid.cells[3][1].deletedAt != nil && grid.cells[3][2].deletedAt == nil)

// Block shortcuts by key code, any layout: ⌘⌥1 heading, ⌘↩ check, ⌘D duplicate, ⌘⇧↑ move; plain keys pass.
precondition(blockShortcut(keyCode: 18, command: true, option: true, shift: false) == .kind(.heading1))
precondition(blockShortcut(keyCode: 28, command: true, option: true, shift: false) == .kind(.code))
precondition(blockShortcut(keyCode: 36, command: true, option: false, shift: false) == .toggleCheck)
precondition(blockShortcut(keyCode: 2, command: true, option: false, shift: false) == .duplicate)
precondition(blockShortcut(keyCode: 126, command: true, option: false, shift: true) == .moveUp)
precondition(blockShortcut(keyCode: 18, command: false, option: true, shift: false) == nil)
precondition(blockShortcut(keyCode: 126, command: true, option: false, shift: false) == nil)
let original = Block(kind: .todo, text: "hi", checked: true, charTimes: [1, 2], ghosts: [Ghost(character: "x", start: 1, finish: 1, gone: 2, at: 0)])
let copy = duplicate(original)
precondition(copy.id != original.id && copy.kind == .todo && copy.text == "hi" && copy.checked && copy.ghosts.isEmpty)
precondition(copy.charTimes == [1, 2] && copy.createdAt! > at(2))

// Cleaning up drops deleted blocks, deleted characters, deleted table rows/columns and erased strokes for good.
var cluttered = [Block(text: "a", ghosts: [Ghost(character: "x", start: 1, finish: 1, gone: 2, at: 1)]), Block(text: "gone", deletedAt: at(3)), grid]
let cleaned = purgeDeleted(cluttered)
precondition(cleaned.blocks.count == 2 && cleaned.removedBlocks == 1 && cleaned.characters == 1 && cleaned.blocks[0].ghosts.isEmpty)
precondition(cleaned.blocks[1].cells.count == 3 && cleaned.blocks[1].cells.allSatisfy { $0.count == 2 && $0.allSatisfy { $0.deletedAt == nil } })
cluttered = []
var inked = InkDocument(width: 10, height: 10, strokes: [InkStroke(points: line, width: 1, color: "#000"), InkStroke(points: line, width: 1, color: "#000", erasedAt: at(1))])
precondition(inked.purgeErased() == 1 && inked.strokes.count == 1)

// Strokes keep their pen type and colour.
precondition(rgb("#FF8000").map { $0.red == 1 && abs($0.green - 128.0 / 255) < 1e-9 && $0.blue == 0 } == true && rgb("red") == nil)
let marker = InkStroke(points: line, width: 16, color: "#FFE14D", style: "highlighter")
let markerBack = try! JSONDecoder().decode(InkStroke.self, from: JSONEncoder().encode(marker))
precondition(markerBack.style == "highlighter" && markerBack.color == "#FFE14D")

// Notability stroke paths: the move point and each curve's end point, negative and exponent numbers included.
let traced = svgPathPoints("M 214.8,371.972 C 1,2 3,4 5,6 C 7,8 9,10 -1.5e1,12")
precondition(traced == [InkPoint(x: 214.8, y: 371.972), InkPoint(x: 5, y: 6), InkPoint(x: -15, y: 12)], "\(traced)")
precondition(svgPathPoints("M1-2L3,4") == [InkPoint(x: 1, y: -2), InkPoint(x: 3, y: 4)])
precondition(svgPathPoints("").isEmpty)

// Range and partial selection follow the visible links, while block moves preserve their order and row IDs.
let linkA = Block(rowID: 91, kind: .page, pageID: 11)
let middleText = Block(rowID: 92, text: "Between the links")
let linkB = Block(rowID: 93, kind: .page, pageID: 12)
let linkC = Block(rowID: 94, kind: .page, pageID: 13)
let links = [linkA.id, linkB.id, linkC.id]
var linkSelection = NoteLinkSelection()
linkSelection.click(linkA.id, in: links, modifiers: [])
linkSelection.click(linkC.id, in: links, modifiers: .shift)
precondition(linkSelection.ids == Set(links))
linkSelection.click(linkB.id, in: links, modifiers: .command)
precondition(linkSelection.ids == [linkA.id, linkC.id])
var rearranged = [linkA, middleText, linkB, linkC]
precondition(moveBlocks(linkSelection.ids, before: linkB.id, in: &rearranged))
precondition(rearranged == [middleText, linkA, linkC, linkB])
precondition(!moveBlocks(linkSelection.ids, before: linkC.id, in: &rearranged))

let allVisible = Set(rearranged.map(\.id))
stepBlocks(linkSelection.ids, visible: allVisible, down: true, in: &rearranged)
precondition(rearranged == [middleText, linkB, linkA, linkC])
stepBlocks(linkSelection.ids, visible: allVisible, down: false, in: &rearranged)
precondition(rearranged == [middleText, linkA, linkC, linkB])

print("block and replay checks passed")
