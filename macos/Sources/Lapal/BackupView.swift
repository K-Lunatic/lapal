import AppKit
import SwiftUI

/// Backups: set up (with the recovery key the student must keep), back up now or daily, and restore.
struct BackupView: View {
    @EnvironmentObject private var recording: RecordingController
    @ObservedObject private var manager = BackupManager.shared
    @State private var newKey: String?
    @State private var keySaved = false
    @State private var restoring: URL?
    @State private var showingKey = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Encrypted Backups", systemImage: "lock.icloud").font(.title2.weight(.bold))
            Text("Lapal encrypts your notes, files and recordings and saves them to a folder you own. Nobody, Lapal included, can open a backup without your recovery key.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let restored = UserDefaults.standard.string(forKey: "backupRestoredFrom") {
                Label("Restored. Your previous data is kept at \(restored).", systemImage: "checkmark.circle")
                    .font(.caption).foregroundStyle(.green).textSelection(.enabled)
            }
            if manager.hasKey { ready } else { setUp }
            if let problem = manager.problem { Text(problem).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            if let working = manager.working {
                HStack { ProgressView().controlSize(.small); Text(working).font(.caption) }
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { manager.refresh() }
        .sheet(item: Binding(get: { newKey.map(Shown.init) }, set: { if $0 == nil { newKey = nil } })) { shown in
            recoverySheet(shown.key, firstTime: !showingKey)
        }
        .sheet(item: $restoring) { file in RestoreSheet(file: file).environmentObject(recording) }
    }

    private struct Shown: Identifiable { let key: String; var id: String { key } }

    private var setUp: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Backups go to \(folderName). You get a recovery key: keep it somewhere safe, apart from this Mac.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Button("Set Up Encrypted Backups") { keySaved = false; showingKey = false; newKey = manager.setUp() }
                .buttonStyle(.borderedProminent)
        }
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(folderName, systemImage: manager.inICloud ? "icloud" : "folder").lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Change…") { chooseFolder() }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([manager.folder]) }
            }
            Toggle("Back up every day while Lapal is open", isOn: $manager.daily)
            HStack {
                Text(manager.lastBackup.map { String(localized: "Last backup: \($0.formatted(date: .abbreviated, time: .shortened))") }
                     ?? String(localized: "No backup yet")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Show Recovery Key…") { showingKey = true; keySaved = true; newKey = manager.recoveryKey() }
                Button("Back Up Now") { Task { await manager.backUp(recording: recording) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(manager.working != nil || recording.isRecording)
            }
            if recording.isRecording { Text("Back up after the recording ends.").font(.caption).foregroundStyle(.orange) }
            Divider()
            HStack {
                Text("Backups").font(.headline)
                Spacer()
                Button("Restore from File…") { chooseBackupFile() }.disabled(manager.working != nil)
            }
            if manager.backups.isEmpty {
                Text("No backups in this folder yet.").font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(manager.backups, id: \.self) { file in
                    HStack {
                        Image(systemName: "archivebox")
                        Text(file.deletingPathExtension().lastPathComponent)
                        Text(size(file)).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Restore…") { restoring = file }.disabled(manager.working != nil)
                    }
                }
            }
            Text("Keeps the newest \(BackupManager.keep). Without Lapal, macOS can open a backup: aea decrypt -i backup.aea -o backup.aar -key-value base64:<key after lapal->, then aa extract -i backup.aar.")
                .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func recoverySheet(_ key: String, firstTime: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Recovery Key", systemImage: "key.fill").font(.headline)
            Text("This key opens your backups on any Mac. If you lose it and this Mac, the backups cannot be opened by anyone.")
                .fixedSize(horizontal: false, vertical: true)
            Text(key).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(key, forType: .string) }
                Button("Save as File…") { save(key) }
            }
            if firstTime {
                Toggle("I saved the recovery key somewhere other than this Mac.", isOn: $keySaved)
            }
            HStack {
                Spacer()
                Button(firstTime ? "Continue" : "Done") {
                    newKey = nil
                    if firstTime { Task { await manager.backUp(recording: recording) } }
                }
                .buttonStyle(.borderedProminent).disabled(!keySaved)
            }
        }
        .padding(20).frame(width: 460)
        .interactiveDismissDisabled(firstTime && !keySaved)
    }

    private var folderName: String {
        manager.inICloud ? "iCloud Drive › " + manager.folder.lastPathComponent : manager.folder.path
    }

    private func size(_ file: URL) -> String {
        let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = manager.folder
        if panel.runModal() == .OK, let url = panel.url { manager.folder = url }
    }

    private func chooseBackupFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.init(filenameExtension: "aea") ?? .data]
        panel.directoryURL = manager.folder
        if panel.runModal() == .OK, let url = panel.url { restoring = url }
    }

    private func save(_ key: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Lapal Recovery Key.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = String(localized: "Lapal backup recovery key") + "\n\n" + key + "\n"
        try? Data(text.utf8).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

extension URL: @retroactive Identifiable { public var id: String { absoluteString } }

/// Restoring one backup: the recovery key (this Mac's when it has one), what happens, and a restart.
private struct RestoreSheet: View {
    let file: URL
    @EnvironmentObject private var recording: RecordingController
    @ObservedObject private var manager = BackupManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var key = BackupManager.shared.recoveryKey() ?? ""
    @State private var understood = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Restore \(file.deletingPathExtension().lastPathComponent)?", systemImage: "arrow.counterclockwise").font(.headline)
            Text("Lapal restarts and replaces your notes, files and recordings with the backup. Your current data is kept whole beside it, so nothing is lost.")
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Recovery key (lapal-…)", text: $key)
            if manager.recoveryKey() != nil, key == manager.recoveryKey() {
                Text("Using the recovery key saved on this Mac.").font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Replace my current notes with this backup.", isOn: $understood)
            if recording.isRecording { Text("Restore after the recording ends.").font(.caption).foregroundStyle(.orange) }
            if let problem = manager.problem { Text(problem).font(.caption).foregroundStyle(.red) }
            HStack {
                if let working = manager.working { ProgressView().controlSize(.small); Text(working).font(.caption) }
                Spacer()
                Button("Cancel") { dismiss() }.disabled(manager.working != nil)
                Button("Restore and Restart") { Task { await manager.restore(file, recoveryKey: key, recording: recording) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!understood || key.isEmpty || manager.working != nil || recording.isRecording)
            }
        }
        .padding(20).frame(width: 460)
        .interactiveDismissDisabled(manager.working != nil)
    }
}

struct BackupCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(after: .importExport) {
            Button("Backups…") { openWindow(id: "backup") }
        }
    }
}
