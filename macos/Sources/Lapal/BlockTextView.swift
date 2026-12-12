import AppKit
import SwiftUI

/// Where the cursor should go next: set once, applied once (a new `token` repeats a request for the same spot).
struct FocusRequest: Equatable {
    let id: UUID
    let offset: Int
    let token = UUID()
}

/// One block's text. AppKit's text view instead of a SwiftUI field because Return, Shift-Return and Backspace at
/// the start need to be told apart, and because input-method composition (ㅎ → 하 → 한) must reach `onEdit` step by step.
struct BlockTextView: NSViewRepresentable {
    let text: String
    let font: NSFont
    let struck: Bool
    let placeholder: String
    var focus: FocusRequest?
    /// Every change the person makes, composing included. Changes made by the editor itself don't come back here.
    let onEdit: (_ old: String, _ new: String) -> Void
    /// Return (without Shift) at this character offset.
    let onReturn: (Int) -> Void
    let onBackspaceAtStart: () -> Void
    /// Code blocks keep Return as a line break.
    var returnBreaksLine = false
    /// An arrow key pressed at the edge of the block, with the caret's column; returns false if nothing is there.
    var onArrow: (ArrowDirection, Int) -> Bool = { _, _ in false }
    /// Tab (false) or Shift-Tab (true); nil types a tab character.
    var onTab: ((Bool) -> Bool)?
    /// Notion-style key shortcuts (see `blockShortcut`); nil leaves keys to the text view.
    /// Gets the caret's character offset, so the editor can put it back after moving or restyling the block.
    var onShortcut: ((BlockShortcut, Int) -> Void)?
    var style = TextStyle()
    /// The cursor came into the block.
    var onFocusIn: (() -> Void)?
    /// Right-click › Turn into on a selection: the kind, and the selected characters' start and end.
    var onTurnInto: ((Block.Kind, Int, Int) -> Void)?

    func makeNSView(context: Context) -> NSTextView {
        let view = TextView()
        view.delegate = context.coordinator
        view.coordinator = context.coordinator
        view.isRichText = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.appearance = NSAppearance(named: .aqua) // the page is always white paper
        view.string = text
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.text = text
        if view.string != text, !view.hasMarkedText() {
            let selection = view.selectedRange()
            view.string = text
            view.setSelectedRange(NSRange(location: min(selection.location, (text as NSString).length), length: 0))
        }
        let color: NSColor = struck ? .secondaryLabelColor : style.nsColor ?? .labelColor
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = style.alignment
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
        if struck { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if style.underline == true { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if !view.hasMarkedText(), let storage = view.textStorage {
            storage.setAttributes(attributes, range: NSRange(location: 0, length: storage.length))
            // What a search is looking for in the note.
            if let query = context.environment.findQuery, !query.isEmpty {
                let string = storage.string as NSString
                var range = string.range(of: query, options: .caseInsensitive)
                while range.location != NSNotFound {
                    storage.addAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.45), range: range)
                    let next = range.location + range.length
                    range = string.range(of: query, options: .caseInsensitive, range: NSRange(location: next, length: string.length - next))
                }
            }
        }
        view.typingAttributes = attributes
        (view as? TextView)?.placeholder = text.isEmpty ? placeholder : nil
        if let focus, focus.token != context.coordinator.appliedFocus {
            context.coordinator.appliedFocus = focus.token
            // The view may have just been created and not be in a window yet.
            DispatchQueue.main.async {
                view.window?.makeFirstResponder(view)
                let string = view.string
                let index = string.index(string.startIndex, offsetBy: min(focus.offset, string.count))
                view.setSelectedRange(NSRange(location: index.utf16Offset(in: string), length: 0))
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 480
        guard let container = view.textContainer, let layout = view.layoutManager else { return nil }
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let lineHeight = layout.defaultLineHeight(for: font)
        return CGSize(width: width, height: max(ceil(layout.usedRect(for: container).height), ceil(lineHeight)))
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: BlockTextView
        var appliedFocus: UUID?
        /// The text as last reported, which can be ahead of `parent.text` until SwiftUI redraws.
        var text: String
        init(parent: BlockTextView) { self.parent = parent; text = parent.text }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            let old = text
            guard view.string != old else { return }
            text = view.string
            parent.onEdit(old, view.string)
            view.invalidateIntrinsicContentSize()
        }

        func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                // Shift-Return stays in the block as a line break.
                if parent.returnBreaksLine || NSApp.currentEvent?.modifierFlags.contains(.shift) == true { return false }
                parent.onReturn(characterOffset(view))
                return true
            case #selector(NSResponder.deleteBackward(_:)):
                guard view.selectedRange() == NSRange(location: 0, length: 0), !view.hasMarkedText() else { return false }
                parent.onBackspaceAtStart()
                return true
            case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
                let up = selector == #selector(NSResponder.moveUp(_:))
                guard view.selectedRange().length == 0, !view.hasMarkedText(), onEdgeLine(view, top: up) else { return false }
                return parent.onArrow(up ? .up : .down, column(view))
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
                return parent.onTab?(selector == #selector(NSResponder.insertBacktab(_:))) ?? false
            case #selector(NSResponder.moveLeft(_:)):
                guard view.selectedRange() == NSRange(location: 0, length: 0), !view.hasMarkedText() else { return false }
                return parent.onArrow(.left, 0)
            case #selector(NSResponder.moveRight(_:)):
                let end = NSRange(location: (view.string as NSString).length, length: 0)
                guard view.selectedRange() == end, !view.hasMarkedText() else { return false }
                return parent.onArrow(.right, 0)
            default:
                return false
            }
        }

        /// Whether the caret is on the first (or last) laid-out line, wrapped lines included.
        private func onEdgeLine(_ view: NSTextView, top: Bool) -> Bool {
            guard let layout = view.layoutManager, let container = view.textContainer, layout.numberOfGlyphs > 0 else { return true }
            let length = (view.string as NSString).length
            let location = view.selectedRange().location
            // After a trailing line break the caret sits on an empty line below the last glyph.
            if location == length, layout.extraLineFragmentTextContainer != nil { return !top }
            let glyph = layout.glyphIndexForCharacter(at: min(location, length - 1))
            let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let used = layout.usedRect(for: container)
            return top ? line.minY <= used.minY + 0.5 : line.maxY >= used.maxY - 0.5
        }

        /// Characters between the start of the caret's line and the caret.
        private func column(_ view: NSTextView) -> Int {
            let string = view.string
            let caret = String.Index(utf16Offset: min(view.selectedRange().location, (string as NSString).length), in: string)
            let lineStart = string[..<caret].lastIndex(of: "\n").map { string.index(after: $0) } ?? string.startIndex
            return string[lineStart..<caret].count
        }

        func characterOffset(_ view: NSTextView) -> Int {
            let string = view.string
            let location = min(view.selectedRange().location, (string as NSString).length)
            return string[..<String.Index(utf16Offset: location, in: string)].count
        }
    }

    /// Draws the grey hint in the empty block that has the cursor, as in Notion.
    final class TextView: NSTextView {
        var placeholder: String? { didSet { if placeholder != oldValue { needsDisplay = true } } }
        weak var coordinator: Coordinator?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let flags = event.modifierFlags
            guard window?.firstResponder === self, !hasMarkedText(), let handle = coordinator?.parent.onShortcut,
                  let shortcut = blockShortcut(keyCode: event.keyCode, command: flags.contains(.command),
                                               option: flags.contains(.option), shift: flags.contains(.shift))
            else { return super.performKeyEquivalent(with: event) }
            handle(shortcut, coordinator?.characterOffset(self) ?? 0)
            return true
        }

        override func becomeFirstResponder() -> Bool {
            needsDisplay = true
            coordinator?.parent.onFocusIn?()
            return super.becomeFirstResponder()
        }

        /// A selection can be turned into another kind of block from the right-click menu, its words kept.
        override func menu(for event: NSEvent) -> NSMenu? {
            let menu = super.menu(for: event) ?? NSMenu()
            let range = selectedRange()
            guard range.length > 0, !hasMarkedText(), coordinator?.parent.onTurnInto != nil else { return menu }
            let item = NSMenuItem(title: String(localized: "Turn Into"), action: nil, keyEquivalent: "")
            let kinds = NSMenu()
            for kind in Block.Kind.textKinds {
                let choice = NSMenuItem(title: kind.label, action: #selector(turnInto(_:)), keyEquivalent: "")
                choice.target = self
                choice.representedObject = kind.rawValue
                kinds.addItem(choice)
            }
            item.submenu = kinds
            menu.insertItem(item, at: 0)
            menu.insertItem(.separator(), at: 1)
            return menu
        }

        @objc private func turnInto(_ sender: NSMenuItem) {
            guard let raw = sender.representedObject as? String, let kind = Block.Kind(rawValue: raw) else { return }
            let range = selectedRange()
            let start = String(string.utf16.prefix(range.location))?.count ?? 0
            let end = String(string.utf16.prefix(range.location + range.length))?.count ?? start
            coordinator?.parent.onTurnInto?(kind, start, end)
        }
        override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }

        override func draw(_ rect: NSRect) {
            super.draw(rect)
            guard let placeholder, string.isEmpty, let font, window?.firstResponder === self else { return }
            (placeholder as NSString).draw(at: .zero, withAttributes: [.font: font, .foregroundColor: NSColor.tertiaryLabelColor])
        }
    }
}
