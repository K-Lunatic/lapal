import Foundation

// The move from Peer Notes: folders get their new names and the old names link to them; settings come across once.
let root = URL(fileURLWithPath: CommandLine.arguments[1])
let files = FileManager.default
let old = root.appendingPathComponent("PeerNotes"), new = root.appendingPathComponent("Lapal")
try files.createDirectory(at: old.appendingPathComponent("notes"), withIntermediateDirectories: true)
try Data("db".utf8).write(to: old.appendingPathComponent("notes/notes.sqlite"))
try files.createDirectory(at: root.appendingPathComponent("Peer Notes Agents/accounts"), withIntermediateDirectories: true)
LegacyMigration.moveFolders(in: root)
let moved = try String(contentsOf: new.appendingPathComponent("notes/notes.sqlite"), encoding: .utf8)
precondition(moved == "db")
let link = try files.destinationOfSymbolicLink(atPath: old.path)
precondition(link == new.path, "the old data path links to the new one")
let viaOld = try String(contentsOf: old.appendingPathComponent("notes/notes.sqlite"), encoding: .utf8)
precondition(viaOld == "db", "old paths still work")
precondition(files.fileExists(atPath: root.appendingPathComponent("Lapal Agents/accounts").path))
LegacyMigration.moveFolders(in: root)  // a second launch changes nothing
let again = try files.destinationOfSymbolicLink(atPath: old.path)
precondition(again == new.path)

let suite = "lapal.migration.check.\(UUID().uuidString)", oldSuite = suite + ".old"
let defaults = UserDefaults(suiteName: suite)!
UserDefaults(suiteName: oldSuite)!.setPersistentDomain(["lectureKeep": "audio", "tlsApproval.\(old.path).course-1": ["prof", "ok"], "kept": 1], forName: oldSuite)
defaults.set(2, forKey: "kept")
LegacyMigration.copySettings(from: oldSuite, into: defaults, oldData: old.path, newData: new.path)
precondition(defaults.string(forKey: "lectureKeep") == "audio")
precondition(defaults.stringArray(forKey: "tlsApproval.\(new.path).course-1") == ["prof", "ok"], "keys naming the data folder follow it")
precondition(defaults.integer(forKey: "kept") == 2, "the new app's own settings win")
defaults.removePersistentDomain(forName: suite)
UserDefaults(suiteName: oldSuite)!.removePersistentDomain(forName: oldSuite)
print("migration checks passed")
