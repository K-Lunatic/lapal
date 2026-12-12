import CryptoKit
import Foundation

// A made-up data folder: back it up, refuse a wrong key, open it, stage it as a restore and swap it in at "launch".
let root = URL(fileURLWithPath: CommandLine.arguments[1])
let data = root.appendingPathComponent("Lapal")
let files = FileManager.default
try files.createDirectory(at: data.appendingPathComponent("notes/assets"), withIntermediateDirectories: true)
try files.createDirectory(at: data.appendingPathComponent("recordings/session"), withIntermediateDirectories: true)
try BackupManager.run("/usr/bin/sqlite3", [data.appendingPathComponent("notes/notes.sqlite").path,
                                           "create table notes(id integer primary key, title text); insert into notes(title) values ('stack'), ('queue');"])
try Data("picture".utf8).write(to: data.appendingPathComponent("notes/assets/a.png"))
try Data(repeating: 7, count: 300_000).write(to: data.appendingPathComponent("recordings/session/segment-0000.m4a"))
try Data("{}".utf8).write(to: data.appendingPathComponent("calendar.json"))
try Data("device secret".utf8).write(to: data.appendingPathComponent("identity.json"))
try Data("log".utf8).write(to: data.appendingPathComponent("notes/mcp-edits.jsonl"))

let key = SymmetricKey(size: .bits256)
let archive = root.appendingPathComponent("Lapal check.aea")
try BackupManager.write(to: archive, key: key)
precondition(files.fileExists(atPath: archive.path) && !files.fileExists(atPath: archive.path + ".partial"))

var refused = false
do { try BackupManager.decrypt(archive, to: root.appendingPathComponent("wrong"), key: SymmetricKey(size: .bits256)) } catch { refused = true }
precondition(refused, "a wrong key must not open a backup")

let open = root.appendingPathComponent("open")
try files.createDirectory(at: open, withIntermediateDirectories: true)
try BackupManager.decrypt(archive, to: open, key: key)
precondition(files.fileExists(atPath: open.appendingPathComponent("notes/notes.sqlite").path))
precondition(!files.fileExists(atPath: open.appendingPathComponent("identity.json").path), "device identity stays out of backups")
precondition(!files.fileExists(atPath: open.appendingPathComponent("notes/mcp-edits.jsonl").path))
let segment = try Data(contentsOf: open.appendingPathComponent("recordings/session/segment-0000.m4a"))
precondition(segment.count == 300_000)

// Change the live data, then restore the backup over it.
try BackupManager.run("/usr/bin/sqlite3", [data.appendingPathComponent("notes/notes.sqlite").path, "delete from notes;"])
try files.moveItem(at: open, to: BackupManager.pending)
BackupManager.finishPendingRestore()
let count = try BackupManager.run("/usr/bin/sqlite3", [data.appendingPathComponent("notes/notes.sqlite").path, "select count(*) from notes"])
precondition(count == "2", "the backup's notes come back")
let identity = try String(contentsOf: data.appendingPathComponent("identity.json"), encoding: .utf8)
precondition(identity == "device secret", "this Mac keeps its identity")
let siblings = try files.contentsOfDirectory(atPath: root.path)
precondition(siblings.contains { $0.hasPrefix("Lapal.before-restore-") }, "the replaced data is kept")
precondition(BackupKey.parse(BackupKey.recovery(key)) == key && BackupKey.parse("lapal-short") == nil)
print("backup checks passed")
