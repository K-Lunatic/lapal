import AppKit
import SwiftUI

/// Moving around the app from the menu bar and the Go menu: they ask the open window (RootView) to show a place or
/// act on the open note, since only it knows the library.
extension Notification.Name {
    static let lapalGo = Notification.Name("LapalGo")
}

enum Go {
    /// `calendar`, `tls`, `devices`, `record` (start or stop recording on the open note), `newNote`.
    static func to(_ place: String) {
        NSApp.activate()
        if !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) {
            // No window open: the app's main window comes back first (the request waits for it).
            NSApp.sendAction(Selector(("newWindowForTab:")), to: nil, from: nil)
        }
        NotificationCenter.default.post(name: .lapalGo, object: place)
    }
}

struct GoCommands: Commands {
    var body: some Commands {
        CommandMenu("Go") {
            Button("Calendar") { Go.to("calendar") }.keyboardShortcut("1", modifiers: [.command, .option])
            Button("TLS") { Go.to("tls") }.keyboardShortcut("2", modifiers: [.command, .option])
            Button("Recordings & Devices") { Go.to("devices") }.keyboardShortcut("3", modifiers: [.command, .option])
            Divider()
            Button("New Browser Tab") { BrowserHub.shared.open("", asTab: true) }
            Button("Start or Stop Recording") { Go.to("record") }.keyboardShortcut("r", modifiers: [.command, .shift])
            Divider()
            Button("Today's Report") { Task { await DailyReport.sendIfDue(force: true) } }
        }
    }
}

/// The menu bar extra: today at a glance and the things worth doing without finding the window first.
struct MenuBarPanel: View {
    @EnvironmentObject private var recording: RecordingController
    @State private var report: DailyReport.Report?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Lapal").font(.headline)
                Spacer()
                Text(Date.now.formatted(.dateTime.month().day().weekday())).font(.caption).foregroundStyle(.secondary)
            }
            today
            Divider()
            VStack(alignment: .leading, spacing: 2) {
                row(recording.isRecording ? "Stop Recording" : "Record on the Open Note",
                    recording.isRecording ? "stop.circle.fill" : "record.circle", tint: recording.isRecording ? .red : .primary) { Go.to("record") }
                row("New Note", "square.and.pencil") { Go.to("newNote") }
                row("New Browser Tab", "safari") { BrowserHub.shared.open("", asTab: true) }
                row("Calendar", "calendar") { Go.to("calendar") }
                row("TLS", "building.columns") { Go.to("tls") }
            }
            Divider()
            HStack {
                Button("Open Lapal") { NSApp.activate(); NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil) }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.link).font(.caption)
        }
        .padding(14)
        .frame(width: 300)
        .task { report = try? JSONDecoder().decode(DailyReport.Report.self, from: Data(await core(["daily-report"]).utf8)) }
    }

    @ViewBuilder private var today: some View {
        if let report {
            if report.items.isEmpty {
                Label("Nothing urgent today.", systemImage: "checkmark.circle").font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(report.items.prefix(5).enumerated()), id: \.offset) { _, item in
                        HStack(alignment: .top, spacing: 6) {
                            Circle().fill(item.kind == "overdue" ? Color.red : item.kind == "today" ? .orange : .ink.opacity(0.5))
                                .frame(width: 6, height: 6).padding(.top, 6)
                            Text(DailyReport.line(item)).font(.callout).lineLimit(2)
                        }
                    }
                    if report.items.count > 5 {
                        Text("and \(report.items.count - 5) more").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func row(_ title: LocalizedStringKey, _ icon: String, tint: Color = .primary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).foregroundStyle(tint).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 4)
    }
}

/// The menu bar icon: the lapels of the app icon as a template image, so it follows light and dark menu bars.
enum MenuBarIcon {
    static let image: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 16), flipped: false) { rect in
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 2, y: 15)); path.line(to: NSPoint(x: 9, y: 2)); path.line(to: NSPoint(x: 16, y: 15))
            path.move(to: NSPoint(x: 5.5, y: 15)); path.line(to: NSPoint(x: 9, y: 8)); path.line(to: NSPoint(x: 12.5, y: 15))
            path.lineWidth = 1.6
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            NSColor.black.setStroke()
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }()
}
