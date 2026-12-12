import AppKit
import AppleArchive
import CryptoKit
import Security
import SwiftUI
import System

/// Encrypted backups of everything Lapal keeps (notes, files, recordings, AI chats, calendar, repositories, exam
/// trash) into a folder the student owns, iCloud Drive by default: no server of ours. Each backup is one Apple
/// Encrypted Archive (AES with a random 256-bit key kept in this Mac's keychain); the student keeps the recovery key,
/// and macOS's own `aea` and `aa` tools can open a backup without Lapal. Device identity, trusted peers, caches and
/// earlier local backups stay out. A restore is staged beside the data and swapped in on the next launch.
@MainActor final class BackupManager: ObservableObject {
    static let shared = BackupManager()

    @Published var working: String?
    @Published var problem: String?
    @Published var backups: [URL] = []
    @Published var hasKey = BackupKey.load() != nil
    @Published var folder: URL {
        didSet { UserDefaults.standard.set(folder.path, forKey: "backupFolder"); refresh() }
    }
    @Published var daily: Bool { didSet { UserDefaults.standard.set(daily, forKey: "backupDaily") } }
    var lastBackup: Date? { UserDefaults.standard.object(forKey: "backupLastAt") as? Date }

    static let keep = 7
    nonisolated static var data: URL { URL(fileURLWithPath: lapalDirectory) }

    /// iCloud Drive's folder when iCloud Drive is on, otherwise Documents.
    static var defaultFolder: URL {
        let cloud = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        let base = FileManager.default.fileExists(atPath: cloud.path) ? cloud
            : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents")
        return base.appendingPathComponent("Lapal Backups", isDirectory: true)
    }
    var inICloud: Bool { folder.path.contains("/Library/Mobile Documents/") }

    init() {
        folder = UserDefaults.standard.string(forKey: "backupFolder").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.defaultFolder
        daily = UserDefaults.standard.bool(forKey: "backupDaily")
        refresh()
    }

    func refresh() {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        backups = items.filter { $0.pathExtension == "aea" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// Makes the key, once; returns the recovery key to show the student.
    func setUp() -> String? {
        if let key = BackupKey.load() { return BackupKey.recovery(key) }
        let key = SymmetricKey(size: .bits256)
        guard BackupKey.save(key) else { problem = String(localized: "The backup key could not be saved in the keychain."); return nil }
        hasKey = true
        return BackupKey.recovery(key)
    }

    func recoveryKey() -> String? { BackupKey.load().map(BackupKey.recovery) }

    // MARK: Backing up

    func backUp(recording: RecordingController) async {
        guard working == nil else { return }
        guard !recording.isRecording else { problem = String(localized: "Back up after the recording ends."); return }
        guard let key = BackupKey.load() else { problem = String(localized: "Set up encrypted backups first."); return }
        problem = nil
        working = String(localized: "Preparing the backup…")
        defer { working = nil }
        let folder = self.folder
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let name = "Lapal " + Self.stamp.string(from: Date()) + ".aea"
            working = String(localized: "Encrypting and saving the backup…")
            try await Task.detached { try Self.write(to: folder.appendingPathComponent(name), key: key) }.value
            UserDefaults.standard.set(Date(), forKey: "backupLastAt")
            prune()
            refresh()
        } catch {
            problem = String(localized: "Backup failed: \(error.localizedDescription)")
        }
    }

    /// Once a day while Lapal is open, when the student turned it on.
    func followDaily(recording: RecordingController) async {
        while !Task.isCancelled {
            if daily, hasKey, !recording.isRecording, (lastBackup.map { Date().timeIntervalSince($0) > 86_400 } ?? true) {
                await backUp(recording: recording)
            }
            try? await Task.sleep(for: .seconds(3600))
        }
    }

    private func prune() {
        for old in backups.dropFirst(Self.keep - 1) where old.lastPathComponent.hasPrefix("Lapal ") {
            try? FileManager.default.removeItem(at: old)
        }
    }

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        return formatter
    }()

    /// What a backup holds, relative to the data folder. The notes database is copied with SQLite's online backup.
    nonisolated static let included = ["notes/assets", "recordings", "agent-chats", "deleted-exams", "concepts", "inbox",
                                       "calendar.json", "repositories.json", "turtleneck-conversations.json"]

    nonisolated static func write(to destination: URL, key: SymmetricKey) throws {
        let data = Self.data
        let stage = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: data, create: true)
        defer { try? FileManager.default.removeItem(at: stage) }
        let snapshot = stage.appendingPathComponent("Lapal", isDirectory: true)
        try FileManager.default.createDirectory(at: snapshot.appendingPathComponent("notes"), withIntermediateDirectories: true)
        try sqliteBackup(from: data.appendingPathComponent("notes/notes.sqlite"), to: snapshot.appendingPathComponent("notes/notes.sqlite"))
        for item in included {
            let source = data.appendingPathComponent(item)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            // On APFS this is a clone: instant, no extra space.
            try FileManager.default.copyItem(at: source, to: snapshot.appendingPathComponent(item))
        }
        let partial = destination.appendingPathExtension("partial")
        try? FileManager.default.removeItem(at: partial)
        try encrypt(snapshot, to: partial, key: key)
        try FileManager.default.moveItem(at: partial, to: destination)
    }

    nonisolated static func sqliteBackup(from source: URL, to target: URL) throws {
        try run("/usr/bin/sqlite3", [source.path, ".backup '\(target.path.replacingOccurrences(of: "'", with: "''"))'"])
        guard try run("/usr/bin/sqlite3", [target.path, "pragma integrity_check"]) == "ok" else {
            throw backupError(String(localized: "The notes database copy did not pass its check."))
        }
    }

    nonisolated static func encrypt(_ folder: URL, to destination: URL, key: SymmetricKey) throws {
        let context = ArchiveEncryptionContext(profile: .hkdf_sha256_aesctr_hmac__symmetric__none, compressionAlgorithm: .lzfse)
        try context.setSymmetricKey(key)
        guard let file = ArchiveByteStream.fileStream(path: FilePath(destination.path), mode: .writeOnly, options: [.create, .truncate],
                                                      permissions: FilePermissions(rawValue: 0o600)) else { throw backupError("file") }
        defer { try? file.close() }
        guard let encryption = ArchiveByteStream.encryptionStream(writingTo: file, encryptionContext: context) else { throw backupError("encryption") }
        defer { try? encryption.close() }
        guard let encoder = ArchiveStream.encodeStream(writingTo: encryption) else { throw backupError("encoder") }
        defer { try? encoder.close() }
        try encoder.writeDirectoryContents(archiveFrom: FilePath(folder.path),
                                           keySet: ArchiveHeader.FieldKeySet("TYP,PAT,LNK,DEV,DAT,MOD,FLG,MTM,BTM,CTM")!)
    }

    nonisolated static func decrypt(_ archive: URL, to folder: URL, key: SymmetricKey) throws {
        guard let file = ArchiveByteStream.fileStream(path: FilePath(archive.path), mode: .readOnly, options: [],
                                                      permissions: FilePermissions(rawValue: 0o600)) else { throw backupError("file") }
        defer { try? file.close() }
        guard let context = ArchiveEncryptionContext(from: file) else {
            throw backupError(String(localized: "This file is not a Lapal backup."))
        }
        try context.setSymmetricKey(key)
        guard let decryption = ArchiveByteStream.decryptionStream(readingFrom: file, encryptionContext: context) else {
            throw backupError(String(localized: "The recovery key does not open this backup."))
        }
        defer { try? decryption.close() }
        guard let decoder = ArchiveStream.decodeStream(readingFrom: decryption),
              let extractor = ArchiveStream.extractStream(extractingTo: FilePath(folder.path), flags: [.ignoreOperationNotPermitted])
        else { throw backupError("decoder") }
        defer { try? extractor.close(); try? decoder.close() }
        _ = try ArchiveStream.process(readingFrom: decoder, writingTo: extractor)
    }

    // MARK: Restoring

    /// Opens the backup into a folder beside the data and checks it; the swap happens on the next launch (see
    /// `finishPendingRestore`), so nothing is replaced while notes are open.
    func restore(_ archive: URL, recoveryKey: String, recording: RecordingController) async {
        guard working == nil else { return }
        guard !recording.isRecording else { problem = String(localized: "Restore after the recording ends."); return }
        guard let key = BackupKey.parse(recoveryKey) else { problem = String(localized: "That is not a Lapal recovery key."); return }
        problem = nil
        working = String(localized: "Opening the backup…")
        let pending = Self.pending
        do {
            try await Task.detached {
                try? FileManager.default.removeItem(at: pending)
                let open = pending.deletingLastPathComponent().appendingPathComponent(".lapal-restore-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: open, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: open) }
                // The archive holds the data folder's contents at its top level.
                try Self.decrypt(archive, to: open, key: key)
                let database = open.appendingPathComponent("notes/notes.sqlite")
                guard FileManager.default.fileExists(atPath: database.path),
                      try Self.run("/usr/bin/sqlite3", [database.path, "pragma integrity_check"]) == "ok" else {
                    throw Self.backupError(String(localized: "The backup's notes database did not pass its check."))
                }
                try FileManager.default.moveItem(at: open, to: pending)
            }.value
            if BackupKey.load() == nil, BackupKey.save(key) { hasKey = true }
            working = String(localized: "Restarting…")
            relaunch()
        } catch {
            working = nil
            problem = String(localized: "Restore failed: \(error.localizedDescription)")
        }
    }

    nonisolated static var pending: URL {
        data.deletingLastPathComponent().appendingPathComponent(data.lastPathComponent + ".restore-pending", isDirectory: true)
    }

    /// At launch, before anything opens the notes: puts a staged restore in place. The data it replaces is kept whole
    /// beside it; this Mac's identity, trusted devices, caches and local backups move into the restored folder.
    nonisolated static func finishPendingRestore() {
        let files = FileManager.default
        guard files.fileExists(atPath: pending.path) else { return }
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate, .withTime])
        let previous = data.deletingLastPathComponent().appendingPathComponent(data.lastPathComponent + ".before-restore-\(stamp)")
        do {
            if files.fileExists(atPath: data.path) { try files.moveItem(at: data, to: previous) }
            try files.moveItem(at: pending, to: data)
            for item in ["identity.json", "peers", "backups", "turtleneck-cache"] {
                let old = previous.appendingPathComponent(item)
                if files.fileExists(atPath: old.path) { try? files.copyItem(at: old, to: data.appendingPathComponent(item)) }
            }
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: data.path)
            UserDefaults.standard.set(previous.path, forKey: "backupRestoredFrom")
        } catch {
            // Put things back as they were if the swap did not finish.
            if !files.fileExists(atPath: data.path), files.fileExists(atPath: previous.path) { try? files.moveItem(at: previous, to: data) }
            UserDefaults.standard.set(error.localizedDescription, forKey: "backupRestoreFailed")
        }
    }

    private func relaunch() {
        let app = Bundle.main.bundleURL.path
        let wait = Process()
        wait.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        wait.arguments = ["/bin/sh", "-c", "while kill -0 \"$0\" 2>/dev/null; do sleep 0.5; done; open \"$1\"",
                          "\(ProcessInfo.processInfo.processIdentifier)", app]
        wait.standardOutput = FileHandle.nullDevice
        wait.standardError = FileHandle.nullDevice
        try? wait.run()
        NSApp.terminate(nil)
    }

    // MARK: Helpers

    nonisolated static func backupError(_ text: String) -> NSError {
        NSError(domain: "Lapal", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }

    @discardableResult
    nonisolated static func run(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else { throw backupError(text.isEmpty ? tool : text) }
        return text
    }
}

/// The backup key in this Mac's keychain, and its recovery form `lapal-` + base64 (what `aea -key-value base64:` takes).
enum BackupKey {
    private static let service = "Lapal Backup Key"

    static func load() -> SymmetricKey? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data, data.count == 32 else { return nil }
        return SymmetricKey(data: data)
    }

    static func save(_ key: SymmetricKey) -> Bool {
        let data = key.withUnsafeBytes { Data($0) }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: "default", kSecValueData as String: data,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func recovery(_ key: SymmetricKey) -> String { "lapal-" + key.withUnsafeBytes { Data($0).base64EncodedString() } }

    static func parse(_ text: String) -> SymmetricKey? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = trimmed.hasPrefix("lapal-") ? String(trimmed.dropFirst(6)) : trimmed
        guard let data = Data(base64Encoded: body), data.count == 32 else { return nil }
        return SymmetricKey(data: data)
    }
}
