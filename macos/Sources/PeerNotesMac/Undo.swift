import AppKit

/// ⌘Z / ⇧⌘Z for changes that are not typing (typing has the text view's own undo): each change registers how to
/// reverse it, and reversing registers how to redo it. The work may be async (a core call); the registration itself
/// is made at once, inside the undo, so the undo manager files it as the redo.
@MainActor final class Undo {
    private static let target = Undo()

    static func record(_ name: String, in manager: UndoManager? = nil,
                       undo: @escaping @MainActor () async -> Void, redo: @escaping @MainActor () async -> Void) {
        guard let manager = manager ?? NSApp.keyWindow?.undoManager ?? NSApp.mainWindow?.undoManager else { return }
        manager.registerUndo(withTarget: target) { _ in
            MainActor.assumeIsolated {
                record(name, in: manager, undo: redo, redo: undo)
                Task { @MainActor in await undo() }
            }
        }
        manager.setActionName(name)
    }
}
