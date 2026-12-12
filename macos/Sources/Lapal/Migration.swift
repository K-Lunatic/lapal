import Foundation

/// Brings over what the app kept before it was Lapal (bundle id `com.peernotes.mac`, folders `PeerNotes` and
/// `Peer Notes Agents`): the folders move to their new names and the old names become links to them, so MCP servers
/// registered with the old paths and agent accounts saved with them keep working; the settings come across once, with
/// keys that named the old data folder pointing at the new one. Runs at launch, before anything opens the notes.
enum LegacyMigration {
    static let oldBundle = "com.peernotes.mac"
    static let doneKey = "migratedFromPeerNotes"

    static func run() {
        guard ProcessInfo.processInfo.environment["LAPAL_DATA_DIR"] == nil else { return }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        moveFolders(in: support)
        copySettings(from: oldBundle, into: .standard,
                     oldData: support.appendingPathComponent("PeerNotes").path, newData: support.appendingPathComponent("Lapal").path)
    }

    static func moveFolders(in support: URL) {
        move(support.appendingPathComponent("PeerNotes"), to: support.appendingPathComponent("Lapal"))
        move(support.appendingPathComponent("Peer Notes Agents"), to: support.appendingPathComponent("Lapal Agents"))
    }

    /// Only a real folder under the old name, and only when nothing has the new name yet.
    static func move(_ old: URL, to new: URL) {
        let files = FileManager.default
        guard (try? files.attributesOfItem(atPath: old.path)[.type] as? FileAttributeType) == .typeDirectory,
              (try? files.attributesOfItem(atPath: new.path)) == nil else { return }
        do {
            try files.moveItem(at: old, to: new)
            try files.createSymbolicLink(atPath: old.path, withDestinationPath: new.path)
        } catch {
            NSLog("Lapal could not move \(old.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// Once: every old setting the new app does not have yet.
    static func copySettings(from oldDomain: String, into defaults: UserDefaults, oldData: String, newData: String) {
        guard !defaults.bool(forKey: doneKey) else { return }
        defer { defaults.set(true, forKey: doneKey) }
        guard let old = defaults.persistentDomain(forName: oldDomain) else { return }
        for (key, value) in old {
            let renamed = key.replacingOccurrences(of: oldData, with: newData)
            if defaults.object(forKey: renamed) == nil { defaults.set(value, forKey: renamed) }
        }
    }
}
