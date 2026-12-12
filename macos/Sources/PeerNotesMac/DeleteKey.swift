import AppKit
import SwiftUI

/// ⌘⌫ or ⌦ deletes what is selected or under the pointer, Finder-style, but never while text is being edited: there
/// those keys keep their text meaning. Plain ⌫ comes too, marked `plain`, for things that are clearly selected.
/// `handle` gets the key window's first responder and returns true when it deleted something (the key is then used up).
struct DeleteKeyMonitor: NSViewRepresentable {
    let handle: (_ responder: NSResponder?, _ plain: Bool) -> Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view] event in
            // 51 is ⌫, 117 is ⌦ (forward delete).
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let plain = event.keyCode == 51 && modifiers.isEmpty
            guard let view, let window = view.window, event.window == window,
                  (event.keyCode == 51 && (modifiers == .command || plain)) || (event.keyCode == 117 && modifiers.isEmpty) else { return event }
            if let text = window.firstResponder as? NSTextView, text.isEditable { return event }
            return context.coordinator.handle(window.firstResponder, plain) ? nil : event
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) { context.coordinator.handle = handle }
    func makeCoordinator() -> Coordinator { Coordinator(handle: handle) }
    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }

    final class Coordinator {
        var handle: (NSResponder?, Bool) -> Bool
        var monitor: Any?
        init(handle: @escaping (NSResponder?, Bool) -> Bool) { self.handle = handle }
    }
}
