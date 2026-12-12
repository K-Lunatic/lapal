import AppKit
import CryptoKit
import SwiftUI

/// Updates this copy: a development copy rebuilds from the source folder it was built from; an installed copy downloads
/// the release its update feed names and accepts it only when it is signed with the release key built into it. Then
/// the notes database is backed up and a small script waits for the app to quit, swaps the bundle (keeping the old one
/// with the backup, asking for an administrator password when the installed app belongs to the system), checks the
/// signature and opens the new one.
@MainActor final class AppUpdater: ObservableObject {
    static let shared = AppUpdater()

    let source = Bundle.main.object(forInfoDictionaryKey: "LapalSource") as? String
    let built = Bundle.main.object(forInfoDictionaryKey: "LapalRevision") as? String
    let builtAt = Bundle.main.object(forInfoDictionaryKey: "LapalBuiltAt") as? String

    /// An installed copy's update feed and the public key its downloads must be signed with (package.sh sets both).
    let feed = (Bundle.main.object(forInfoDictionaryKey: "LapalUpdateFeed") as? String).flatMap(URL.init(string:))
    let key = Bundle.main.object(forInfoDictionaryKey: "LapalUpdateKey") as? String
    let currentBuild = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""

    struct Release: Decodable {
        let version: String
        let build: Int
        let url: URL
        let size: Int
        let sha256: String
        let signature: String
        let notes: String?
    }
    @Published var release: Release?

    /// Supporter builds: new features about eight weeks before the public release, from the private repository a
    /// GitHub Sponsors tier opens. The public feed only says one exists and where (signed with the release key); the
    /// download itself needs the supporter's GitHub login, so it opens in the browser.
    let earlyFeed = (Bundle.main.object(forInfoDictionaryKey: "LapalEarlyFeed") as? String).flatMap(URL.init(string:))
    let channel = Bundle.main.object(forInfoDictionaryKey: "LapalChannel") as? String
    static let sponsorPage = URL(string: "https://github.com/sponsors/K-Lunatic")!
    struct EarlyBuild: Decodable {
        let version: String
        let build: Int
        let page: URL
        let notes: String?
        let signature: String
    }
    @Published var early: EarlyBuild?
    @Published var showSupporterBuilds: Bool {
        didSet {
            UserDefaults.standard.set(showSupporterBuilds, forKey: "showSupporterBuilds")
            if !showSupporterBuilds { early = nil }
        }
    }
    var earlyAvailable: Bool { (early?.build ?? 0) > currentBuild }

    init() {
        showSupporterBuilds = UserDefaults.standard.object(forKey: "showSupporterBuilds") as? Bool
            ?? (Bundle.main.object(forInfoDictionaryKey: "LapalChannel") as? String == "early")
    }

    @Published var checked: String?
    @Published var commits: [String] = []
    @Published var uncommitted = false
    @Published var working: String?
    @Published var problem: String?

    var updateAvailable: Bool {
        if source != nil { return checked != nil && checked != built }
        return (release?.build ?? 0) > currentBuild
    }
    var canUpdate: Bool { source != nil || (feed != nil && key != nil) }

    func check() async {
        guard working == nil else { return }
        guard let source else { return await checkFeed() }
        problem = nil
        working = String(localized: "Checking the source folder…")
        defer { working = nil }
        do {
            let now = try await shell("macos/revision.sh", in: source)
            checked = now
            uncommitted = !(try await shell("git status --porcelain", in: source)).isEmpty
            if let from = built?.split(separator: " ").first, let to = now.split(separator: " ").first, from != to {
                commits = try await shell("git log --oneline -n 20 \(from)..\(to)", in: source)
                    .split(separator: "\n").map(String.init)
            } else {
                commits = []
            }
        } catch {
            problem = error.localizedDescription
        }
    }

    private func checkFeed() async {
        guard let feed, feed.scheme == "https" else { return }
        problem = nil
        working = String(localized: "Checking for updates…")
        defer { working = nil }
        do {
            var request = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            request.setValue("Lapal/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw updateError(String(localized: "The update server did not answer.")) }
            release = try JSONDecoder().decode(Release.self, from: data)
            checked = release.map { "\($0.build)" }
        } catch {
            problem = error.localizedDescription
        }
        await checkEarly()
    }

    /// The Supporter feed, when the student asked to see Supporter builds. A feed that is not signed with the release
    /// key, or whose page is not on GitHub, is ignored.
    func checkEarly() async {
        guard showSupporterBuilds, let earlyFeed, earlyFeed.scheme == "https", let key, let keyData = Data(base64Encoded: key),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else { return }
        do {
            let request = URLRequest(url: earlyFeed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return }
            let found = try JSONDecoder().decode(EarlyBuild.self, from: data)
            let message = Data("lapal-early\n\(found.version)\n\(found.build)\n\(found.page.absoluteString)".utf8)
            guard found.page.scheme == "https", found.page.host == "github.com", let signature = Data(base64Encoded: found.signature),
                  publicKey.isValidSignature(signature, for: message) else { return }
            early = found
        } catch {
            // No Supporter build yet (the feed is missing) is not a problem worth showing.
        }
    }

    /// Once after launch: an installed copy looks for a newer release and opens the update window once per release.
    func offerAtLaunch(open: () -> Void) async {
        guard source == nil, feed != nil else { return }
        await checkFeed()
        let build = updateAvailable ? release?.build : earlyAvailable ? early?.build : nil
        guard let build, UserDefaults.standard.integer(forKey: "updateOffered") != build else { return }
        UserDefaults.standard.set(build, forKey: "updateOffered")
        open()
    }

    private func updateError(_ text: String) -> NSError {
        NSError(domain: "Lapal", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }

    /// The release's .dmg, checked for size, digest and the release key's signature, its app copied out to `fresh`.
    private func download(_ release: Release, to fresh: URL, in stage: URL) async throws {
        guard release.url.scheme == "https", let key, let keyData = Data(base64Encoded: key),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let signature = Data(base64Encoded: release.signature) else {
            throw updateError(String(localized: "This update cannot be verified, so it was not installed."))
        }
        working = String(localized: "Downloading Lapal \(release.version)…")
        let (file, response) = try await URLSession.shared.download(from: release.url)
        defer { try? FileManager.default.removeItem(at: file) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw updateError(String(localized: "The update server did not answer.")) }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let digest = Data(SHA256.hash(data: data))
        guard data.count == release.size, digest.map({ String(format: "%02x", $0) }).joined() == release.sha256.lowercased(),
              publicKey.isValidSignature(signature, for: digest) else {
            throw updateError(String(localized: "The download did not match its signature, so it was not installed."))
        }
        working = String(localized: "Preparing the new version…")
        let image = stage.appendingPathComponent("update.dmg")
        try data.write(to: image)
        let mount = stage.appendingPathComponent("mount")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try await Task.detached {
            try self.run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path, image.path])
            defer { _ = try? self.run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }
            try self.run("/usr/bin/ditto", [mount.appendingPathComponent("Lapal.app").path, fresh.path])
            try self.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", fresh.path])
        }.value
        let info = Bundle(url: fresh)
        guard info?.bundleIdentifier == Bundle.main.bundleIdentifier,
              Int(info?.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") == release.build else {
            throw updateError(String(localized: "The download is not the expected Lapal, so it was not installed."))
        }
    }

    func update(recording: RecordingController) async {
        guard working == nil, canUpdate else { return }
        guard !recording.isRecording else {
            problem = String(localized: "Stop the recording before updating.")
            return
        }
        problem = nil
        let app = Bundle.main.bundleURL
        let stage = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-update-\(UUID().uuidString)")
        let fresh = stage.appendingPathComponent("Lapal.app")
        do {
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
            if let source {
                working = String(localized: "Building the new version (a few minutes)…")
                _ = try await shell("macos/build-app.sh --output \(quote(fresh.path))", in: source)
            } else if let release, updateAvailable {
                try await download(release, to: fresh, in: stage)
            } else {
                throw updateError(String(localized: "There is no newer version to install."))
            }
            working = String(localized: "Backing up your notes…")
            let backup = try backUpNotes()
            working = String(localized: "Restarting…")
            let script = stage.appendingPathComponent("swap.sh")
            try Self.swapScript.write(to: script, atomically: true, encoding: .utf8)
            let swap = Process()
            swap.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
            swap.arguments = ["/bin/sh", script.path, "\(ProcessInfo.processInfo.processIdentifier)", fresh.path, app.path, backup.path]
            swap.standardOutput = FileHandle.nullDevice
            swap.standardError = FileHandle.nullDevice
            try swap.run()
            NSApp.terminate(nil)
            // Still here: something kept the app open; the script keeps waiting for it to quit.
            working = nil
            problem = String(localized: "Quit Lapal to finish the update; it reopens by itself.")
        } catch {
            working = nil
            try? FileManager.default.removeItem(at: stage)
            problem = error.localizedDescription
        }
    }

    /// A checked copy of the notes database, private to the user, next to the earlier deploy backups.
    private func backUpNotes() throws -> URL {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate, .withTime])
        let folder = URL(fileURLWithPath: lapalDirectory).appendingPathComponent("backups/pre-update-\(stamp)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let source = URL(fileURLWithPath: lapalDirectory).appendingPathComponent("notes/notes.sqlite")
        guard FileManager.default.fileExists(atPath: source.path) else { return folder }
        let copy = folder.appendingPathComponent("notes.sqlite")
        try run("/usr/bin/sqlite3", [source.path, ".backup '\(copy.path.replacingOccurrences(of: "'", with: "''"))'"])
        guard try run("/usr/bin/sqlite3", [copy.path, "pragma integrity_check"]) == "ok" else {
            throw NSError(domain: "Lapal", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "The notes backup did not pass its check, so nothing was changed.")])
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
        return folder
    }

    /// pid, new app, installed app, backup folder. The old app is kept in the backup folder; a copy that fails its
    /// signature check is rolled back.
    /// The new app takes the new bundle's name (an installed Twill.app becomes Lapal.app); the old one is kept.
    private static let swapScript = """
    #!/bin/sh
    pid="$1"; new="$2"; app="$3"; keep="$4"
    dest="$(dirname "$app")/$(basename "$new")"
    while kill -0 "$pid" 2>/dev/null; do sleep 0.5; done
    swap='mv "$2" "$3/previous.app" || exit 1
    if [ "$4" != "$2" ] && [ -e "$4" ]; then mv "$4" "$3/replaced.app" || { mv "$3/previous.app" "$2"; exit 1; }; fi
    if ditto "$1" "$4" && codesign --verify --deep --strict "$4"; then exit 0; fi
    rm -rf "$4"; mv "$3/previous.app" "$2"; exit 1'
    if [ -w "$(dirname "$app")" ] && [ -O "$app" ]; then
        sh -c "$swap" swap "$new" "$app" "$keep" "$dest"
    else
        # An app installed by the .pkg belongs to the system: macOS asks for an administrator password. Cancelling
        # leaves the old app in place.
        /usr/bin/osascript - "$swap" "$new" "$app" "$keep" "$dest" <<'OSA'
    on run argv
        do shell script "/bin/sh -c " & quoted form of item 1 of argv & " swap " & quoted form of item 2 of argv & " " & quoted form of item 3 of argv & " " & quoted form of item 4 of argv & " " & quoted form of item 5 of argv with administrator privileges
    end run
    OSA
    fi
    rm -rf "$(dirname "$new")"
    if [ -d "$dest" ]; then open "$dest"; else open "$app"; fi
    """

    /// A shell command in the source folder, with the developer tools on PATH (an app does not get the login PATH).
    private func shell(_ command: String, in folder: String) async throws -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.cargo/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"].joined(separator: ":")
        return try await Task.detached {
            try self.run("/bin/sh", ["-c", "cd \(self.quote(folder)) && \(command)"], environment: ["PATH": path, "HOME": home])
        }.value
    }

    @discardableResult
    nonisolated private func run(_ tool: String, _ arguments: [String], environment: [String: String]? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            let tail = text.split(separator: "\n").suffix(4).joined(separator: "\n")
            throw NSError(domain: "Lapal", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: tail])
        }
        return text
    }

    nonisolated private func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

struct UpdateView: View {
    @EnvironmentObject private var recording: RecordingController
    @ObservedObject private var updater = AppUpdater.shared

    /// Supporter builds: shown to those who turn them on; downloading needs the supporter's GitHub access.
    @ViewBuilder private var supporter: some View {
        Divider()
        Toggle(isOn: $updater.showSupporterBuilds) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Show Supporter builds")
                Text("Supporters get new features about eight weeks before everyone else. Builds come from the Supporter repository on GitHub, which a sponsorship opens.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: updater.showSupporterBuilds) { _, on in if on { Task { await updater.checkEarly() } } }
        if updater.showSupporterBuilds {
            if let early = updater.early, updater.earlyAvailable {
                Label("Supporter build \(early.build) is ready.", systemImage: "sparkles").font(.headline)
                if let notes = early.notes { Text(notes).font(.callout).fixedSize(horizontal: false, vertical: true) }
                HStack {
                    Button("Open Download Page") { NSWorkspace.shared.open(early.page) }
                    Text("Sign in to GitHub with the account that sponsors Lapal.").font(.caption).foregroundStyle(.secondary)
                }
            } else if updater.early != nil {
                Label("You have the newest Supporter build.", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            }
        }
        Button("Become a Supporter…") { NSWorkspace.shared.open(AppUpdater.sponsorPage) }
            .buttonStyle(.link)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Lapal Updates", systemImage: "arrow.down.app").font(.title2.weight(.bold))
            if !updater.canUpdate {
                Text("This copy has no update source. To update it, install the newer package.")
                    .foregroundStyle(.secondary)
            } else {
                if let built = updater.built {
                    Text(String(localized: "This version: \(String(built.prefix(7)))") + (updater.builtAt.map { " · \($0)" } ?? ""))
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                } else {
                    Text(String(localized: "This version: \(updater.currentVersion) (\(updater.currentBuild))")
                         + (updater.channel == "early" ? " · " + String(localized: "Supporter build") : ""))
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                if updater.checked != nil {
                    if updater.updateAvailable {
                        if let release = updater.release {
                            Text("Lapal \(release.version) (\(release.build)) is available.").font(.headline)
                            if let notes = release.notes { Text(notes).font(.callout).fixedSize(horizontal: false, vertical: true) }
                        } else {
                            Text("A newer version is in the source folder.").font(.headline)
                            ForEach(updater.commits, id: \.self) { Text($0).font(.caption.monospaced()).lineLimit(1) }
                            if updater.uncommitted { Text("Includes changes not committed yet.").font(.caption).foregroundStyle(.orange) }
                        }
                        Text("Updating backs up your notes, quits Lapal, replaces it and opens it again. The previous version is kept with the backup.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else {
                        Label("Lapal is up to date.", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                }
                if recording.isRecording { Text("Stop the recording before updating.").foregroundStyle(.orange) }
                if updater.source == nil, updater.earlyFeed != nil { supporter }
            }
            if let problem = updater.problem { Text(problem).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if let working = updater.working { ProgressView().controlSize(.small); Text(working).font(.caption) }
                Spacer()
                if updater.canUpdate {
                    Button("Check Again") { Task { await updater.check() } }.disabled(updater.working != nil)
                    Button("Update and Restart") { Task { await updater.update(recording: recording) } }
                        .buttonStyle(.borderedProminent)
                        .disabled(!updater.updateAvailable || updater.working != nil || recording.isRecording)
                }
            }
        }
        .padding(20)
        .frame(width: 460)
        .task { await updater.check() }
    }
}

struct UpdateCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { openWindow(id: "update") }
        }
    }
}
