import Foundation
import Network
import SwiftUI

// Lapal is a thin client of Turtleneck's mesh (Turtleneck docs/PEER_MESH_RFC.md):
// the turtleneck-mesh daemon owns keys, pairing, policy and transport; Lapal shows
// its state and talks to it over its private local socket.

struct MeshScope: Decodable, Equatable {
    let repos: [String]
    let notes: [String]
    let kinds: [String]
}

struct MeshPeer: Decodable, Identifiable, Equatable {
    let peerId: String
    let alias: String
    let state: String
    let mode: String
    let lastHandshake: Int64?
    let queued: Int
    let receivedToday: Int64
    let dailyBytes: Int64
    let resumeAt: Int64?
    let sas: String
    let scope: MeshScope
    var id: String { peerId }
}

private struct MeshStatus: Decodable {
    let pausedAll: Bool
    let peers: [MeshPeer]
    let peerId: String?
}

/// Lapal's repository name inside mesh scopes; notes are `<issuer peer id>:<note id>`.
let meshRepository = "lapal"

func meshURL() -> URL? {
    if let path = ProcessInfo.processInfo.environment["TURTLENECK_MESH_BIN"], FileManager.default.isExecutableFile(atPath: path) {
        return URL(fileURLWithPath: path)
    }
    if let bundled = Bundle.main.resourceURL?.appendingPathComponent("turtleneck-mesh"),
       FileManager.default.isExecutableFile(atPath: bundled.path) {
        return bundled
    }
    return nil
}

/// Turtleneck's mesh folder, the same default the daemon uses.
var meshDirectory: URL {
    if let dir = ProcessInfo.processInfo.environment["TURTLENECK_MESH_DIR"], !dir.isEmpty { return URL(fileURLWithPath: dir) }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".university-agent/mesh")
}

/// Runs one mesh CLI command off the main thread and returns its JSON reply.
private func mesh(_ arguments: [String]) async throws -> [String: Any] {
    guard let url = meshURL() else { throw coreError(String(localized: "Mesh isn't installed.")) }
    let data = try await Task.detached(priority: .userInitiated) {
        let process = Process()
        process.executableURL = url
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return data
    }.value
    guard let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw coreError(String(localized: "Mesh gave an unreadable reply."))
    }
    if reply["ok"] as? Bool == false { throw coreError(reply["error"] as? String ?? "Mesh failed") }
    return reply
}

/// This Mac's LAN address, put in invites so the other device can reach the daemon.
func lanIPv4() -> String? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return nil }
    defer { freeifaddrs(list) }
    for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let entry = pointer.pointee
        let flags = Int32(entry.ifa_flags)
        guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
              flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
              String(cString: entry.ifa_name).hasPrefix("en") else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }
    return nil
}

@MainActor final class MeshService: ObservableObject {
    static let shared = MeshService()
    static let port = Int(ProcessInfo.processInfo.environment["LAPAL_MESH_PORT"] ?? "") ?? 47801
    /// How far into the daemon's mailbox this Mac has applied. Tied to the device id: setting sharing
    /// up again makes a new id and a new mailbox, so an old position must not skip its first events.
    private var cursorKey: String { "meshMailboxCursor:" + (peerId ?? "") }

    @Published private(set) var installed = meshURL() != nil
    @Published private(set) var peerId: String?
    @Published private(set) var pausedAll = false
    @Published private(set) var peers: [MeshPeer] = []
    /// Connected to the running daemon.
    @Published private(set) var running = false
    @Published private(set) var received = 0
    @Published var message: String?

    private var daemon: Process?
    private var connection: NWConnection?
    private var buffer = Data()
    private var wantsLink = false
    /// Received events waiting to be written into notes, in mailbox order.
    private var inbox: [(index: Int, event: [String: Any])] = []
    /// Applying and diffing share one state file, so they take turns.
    private var pumping = false
    private var sharingTimer: Timer?

    private init() {
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MeshService.shared.daemon?.terminate() }
        }
    }

    /// At launch: only devices that already set up mesh start the daemon.
    func startIfReady() {
        guard installed else { return }
        Task {
            await refresh()
            if peerId != nil { link() }
        }
    }

    func refresh() async {
        do {
            let reply = try await mesh(["status"])
            let data = try JSONSerialization.data(withJSONObject: reply)
            apply(try JSONDecoder().decode(MeshStatus.self, from: data))
        } catch {
            message = error.localizedDescription
        }
    }

    private func apply(_ status: MeshStatus) {
        if let id = status.peerId { peerId = id }
        pausedAll = status.pausedAll
        peers = status.peers
    }

    func setUp(alias: String) async {
        await run(["identity", "--alias", alias])
        link()
    }

    /// An invite for one note. The other device pastes it, then sends back a reply.
    func invite(note: Int64) async -> String? {
        guard let peerId, await confirmOwner(String(localized: "invite a device to a note")) else { return nil }
        let scope = #"{"repos":["\#(meshRepository)"],"notes":["\#(peerId):\#(note)"],"kinds":["note.patch","chat.message"]}"#
        var arguments = ["pair-offer", scope]
        if let ip = lanIPv4() { arguments += ["--addr", "\(ip):\(Self.port)"] }
        return await run(arguments)?["offer"] as? String
    }

    /// Paste handling: an invite gives a reply to send back; a reply registers a device awaiting approval.
    func use(_ token: String) async -> (reply: String?, code: String)? {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.hasPrefix("tnmesh-offer1.") {
            guard await confirmOwner(String(localized: "join a shared note")) else { return nil }
            var arguments = ["pair-accept", token]
            if let ip = lanIPv4() { arguments += ["--addr", "\(ip):\(Self.port)"] }
            guard let reply = await run(arguments) else { return nil }
            link()
            return (reply["accept"] as? String, reply["sas"] as? String ?? "")
        }
        if token.hasPrefix("tnmesh-accept1.") {
            guard let reply = await run(["pair-complete", token]) else { return nil }
            return (nil, reply["sas"] as? String ?? "")
        }
        message = String(localized: "That isn't a Lapal invite or reply.")
        return nil
    }

    func approve(_ peer: MeshPeer) async {
        guard await confirmOwner(String(localized: "let a device reach this Mac")) else { return }
        await run(["peer-approve", peer.peerId])
    }
    func pause(_ peer: MeshPeer) async { await run(["peer-pause", peer.peerId]) }
    func resume(_ peer: MeshPeer) async {
        guard await confirmOwner(String(localized: "let a device reach this Mac")) else { return }
        await run(["peer-resume", peer.peerId])
    }
    func revoke(_ peer: MeshPeer) async { await run(["peer-revoke", peer.peerId]) }

    func setPausedAll(_ paused: Bool) async {
        if running {
            send(["op": "pause-all", "paused": paused])
        } else {
            await run([paused ? "pause-all" : "resume-all"])
        }
    }

    @discardableResult
    private func run(_ arguments: [String]) async -> [String: Any]? {
        message = nil
        do {
            let reply = try await mesh(arguments)
            await refresh()
            return reply
        } catch {
            message = error.localizedDescription
            return nil
        }
    }

    /// After this Mac's key was removed from Keychain: stop the daemon and return to setup.
    func forgetDevice() {
        wantsLink = false
        connection?.cancel()
        connection = nil
        daemon?.terminate()
        daemon = nil
        running = false
        peerId = nil
        peers = []
        try? FileManager.default.removeItem(at: meshDirectory.appendingPathComponent("identity.json"))
    }

    // MARK: daemon link

    /// Connect to the daemon, starting it if none is running.
    func link() {
        guard installed, peerId != nil, connection == nil else { return }
        wantsLink = true
        connect(attempt: 0)
    }

    private func connect(attempt: Int) {
        let socket = meshDirectory.appendingPathComponent("mesh.sock").path
        guard FileManager.default.fileExists(atPath: socket) else {
            return daemon == nil ? spawnThenConnect() : retry(after: attempt)
        }
        let connection = NWConnection(to: .unix(path: socket), using: .tcp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in self?.changed(state, attempt: attempt) }
        }
        connection.start(queue: .main)
    }

    private func retry(after attempt: Int) {
        guard wantsLink, attempt < 8 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.connect(attempt: attempt + 1) }
    }

    private func spawnThenConnect() {
        guard let url = meshURL() else { return }
        let process = Process()
        process.executableURL = url
        process.arguments = ["serve", "--listen", "0.0.0.0:\(Self.port)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            message = error.localizedDescription
            return
        }
        daemon = process
        retry(after: 0)
    }

    private func changed(_ state: NWConnection.State, attempt: Int) {
        switch state {
        case .ready:
            let token = (try? String(contentsOf: meshDirectory.appendingPathComponent("app-token"), encoding: .utf8)) ?? ""
            send(["op": "hello", "token": token, "since": UserDefaults.standard.integer(forKey: cursorKey)])
            receive()
        case .failed, .waiting:
            connection?.cancel()
            connection = nil
            running = false
            // A socket left by a daemon that quit: start our own, then retry a few times.
            daemon == nil ? spawnThenConnect() : retry(after: attempt)
        case .cancelled:
            running = false
        default:
            break
        }
    }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self else { return }
                if let data { self.consume(data) }
                if complete || error != nil {
                    self.connection?.cancel()
                    self.connection = nil
                    self.running = false
                    if self.wantsLink {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.link() }
                    }
                } else {
                    self.receive()
                }
            }
        }
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            handle(object, raw: Data(line))
        }
    }

    private func handle(_ object: [String: Any], raw: Data) {
        switch object["op"] as? String {
        case "ready":
            running = true
            send(["op": "status"])
            if sharingTimer == nil {
                sharingTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
                    MainActor.assumeIsolated { MeshService.shared.pump() }
                }
            }
        case "status":
            if let status = try? JSONDecoder().decode(MeshStatus.self, from: raw) { apply(status) }
        case "deliver":
            if let index = object["index"] as? Int, let event = object["event"] as? [String: Any] {
                inbox.append((index, event))
                pump()
            }
        case "peer-rejected":
            let detail = object["detail"] as? [String: Any]
            message = String(localized: "A device refused an update: \(detail?["reason"] as? String ?? "")")
        case "rejected", "error":
            message = object["reason"] as? String
        case "resync":
            connection?.cancel()
        default:
            break
        }
    }

    // MARK: note sharing

    /// Writes received events into notes, then sends this Mac's edits to shared notes. One pass at a time.
    func pump() {
        guard !pumping else { return }
        pumping = true
        Task {
            while !inbox.isEmpty {
                let item = inbox.removeFirst()
                await applyDelivered(item.index, item.event)
            }
            await sendLocalEdits()
            pumping = false
        }
    }

    private func applyDelivered(_ index: Int, _ event: [String: Any]) async {
        let envelope = event["envelope"] as? [String: Any]
        if envelope?["kind"] as? String == "note.patch", let me = peerId,
           let note = (envelope?["scope"] as? [String: Any])?["note"] as? String,
           let payload = envelope?["payload"],
           let data = try? JSONSerialization.data(withJSONObject: payload) {
            do {
                let reply = try await core(["mesh-apply", me, note], stdin: String(decoding: data, as: UTF8.self))
                received += 1
                if let result = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any],
                   let conflicts = result["conflicts"] as? Int, conflicts > 0 {
                    message = String(localized: "\(conflicts) blocks were changed on both devices; both versions are kept.")
                }
            } catch {
                message = error.localizedDescription
            }
        }
        // Past this event either way: a bad event must not block every later one.
        let defaults = UserDefaults.standard
        defaults.set(max(defaults.integer(forKey: cursorKey), index + 1), forKey: cursorKey)
    }

    /// shortcut: a diff counts as sent once the daemon queues it; if the peer later refuses it (quota),
    /// that change waits for the next edit of the same page.
    private func sendLocalEdits() async {
        guard running, !pausedAll, let me = peerId else { return }
        let notes = Set(peers.filter { $0.state == "approved" }.flatMap(\.scope.notes))
        for note in notes.sorted() {
            // Not yet received from its owner: nothing to diff.
            guard let reply = try? await core(["mesh-diff", me, note]),
                  let result = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any] else { continue }
            for payload in result["payloads"] as? [[String: Any]] ?? [] {
                send(["op": "publish", "kind": "note.patch", "scope": ["repo": meshRepository, "note": note], "payload": payload])
            }
            if let skipped = result["skipped"] as? [String], !skipped.isEmpty {
                message = String(localized: "Some pages are too large to share yet.")
            }
        }
    }

    private func send(_ object: [String: Any]) {
        guard let connection, var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(UInt8(ascii: "\n"))
        connection.send(content: data, completion: .contentProcessed { _ in })
    }
}

// MARK: Settings

struct MeshSettingsView: View {
    @ObservedObject private var mesh = MeshService.shared
    @State private var alias = Host.current().localizedName ?? ""
    @State private var notes: [NoteSummary] = []
    @State private var note: Int64?
    @State private var invite: String?
    @State private var pasted = ""
    @State private var reply: String?
    @State private var code: String?
    @State private var revoking: MeshPeer?

    var body: some View {
        Form {
            if !mesh.installed {
                Text("Mesh isn't installed in this copy of Lapal.").foregroundStyle(.secondary)
            } else if mesh.peerId == nil {
                Section {
                    TextField("Name for this Mac", text: $alias)
                    Button("Set up sharing on this Mac") { Task { await mesh.setUp(alias: alias) } }
                } footer: {
                    Text("Creates this Mac's key in Keychain. Nothing is shared until you invite a device to a note.")
                }
            } else {
                thisMac
                share
                join
                devices
            }
            if let message = mesh.message {
                Text(message).foregroundStyle(.red).font(.caption).textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
        .task {
            await mesh.refresh()
            mesh.link()
            notes = (try? JSONDecoder().decode([NoteSummary].self, from: Data(await core(["note-list"]).utf8)))?
                .filter { $0.deleted_at == nil } ?? []
        }
        .confirmationDialog("Remove this device?", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }), presenting: revoking) { peer in
            Button("Remove", role: .destructive) { Task { await mesh.revoke(peer) } }
        } message: { _ in
            Text("It is disconnected now and can only come back with a new invite.")
        }
    }

    private var thisMac: some View {
        Section("This Mac") {
            LabeledContent("Device ID") { Text(mesh.peerId ?? "").font(.caption.monospaced()).textSelection(.enabled) }
            LabeledContent("Sharing service") { Text(mesh.running ? "Running" : "Not running") }
            Toggle("Pause all sharing", isOn: Binding(get: { mesh.pausedAll }, set: { value in Task { await mesh.setPausedAll(value) } }))
        }
    }

    private var share: some View {
        Section {
            Picker("Note", selection: $note) {
                Text("Choose a note").tag(Int64?.none)
                ForEach(notes) { Text($0.title).tag(Optional($0.id)) }
            }
            Button("Create invite") { Task { if let note { invite = await mesh.invite(note: note) } } }.disabled(note == nil)
            if let invite { tokenRow(invite) }
        } header: {
            Text("Share a note")
        } footer: {
            Text("Send the invite to the other device. It works once and expires in 10 minutes.")
        }
    }

    private var join: some View {
        Section {
            TextField("Paste an invite or a reply", text: $pasted)
            Button("Use") {
                Task {
                    if let result = await mesh.use(pasted) {
                        reply = result.reply
                        code = result.code
                        pasted = ""
                    }
                }
            }.disabled(pasted.isEmpty)
            if let reply {
                Text("Send this reply back to the device that invited you:").font(.caption)
                tokenRow(reply)
            }
            if let code {
                LabeledContent("Check code") { Text(code).font(.title3.monospacedDigit()) }
                Text("Both devices must show this same code before the inviter approves.").font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Join with an invite")
        }
    }

    private var devices: some View {
        Section("Devices") {
            if mesh.peers.isEmpty { Text("No devices yet.").foregroundStyle(.secondary) }
            ForEach(mesh.peers) { peer in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(peer.alias.isEmpty ? String(peer.peerId.prefix(8)) : peer.alias)
                        Spacer()
                        Text(LocalizedStringKey(modeLabel(peer.mode))).font(.caption).foregroundStyle(modeColor(peer.mode))
                    }
                    if let last = peer.lastHandshake {
                        Text("Connected \(Date(timeIntervalSince1970: Double(last) / 1000), style: .relative) ago").font(.caption).foregroundStyle(.secondary)
                    }
                    if peer.state == "pending" {
                        Text("Check code \(peer.sas): approve only if the other device shows the same code.").font(.caption)
                    }
                    if peer.queued > 0 { Text("\(peer.queued) updates waiting").font(.caption).foregroundStyle(.secondary) }
                    HStack {
                        if peer.state == "pending" { Button("Approve") { Task { await mesh.approve(peer) } } }
                        if peer.state == "approved" { Button("Pause") { Task { await mesh.pause(peer) } } }
                        if peer.state == "paused" { Button("Resume") { Task { await mesh.resume(peer) } } }
                        if peer.state != "revoked" { Button("Remove…", role: .destructive) { revoking = peer } }
                    }.controlSize(.small)
                }
            }
        }
    }

    private func tokenRow(_ token: String) -> some View {
        HStack {
            Text(token).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(token, forType: .string)
            }
        }
    }

    private func modeLabel(_ mode: String) -> String {
        switch mode {
        case "direct": "Connected"
        case "queued": "Waiting to send"
        case "pending": "Awaiting approval"
        case "paused": "Paused"
        case "paused_quota": "Paused: daily limit"
        case "revoked": "Removed"
        default: "Offline"
        }
    }

    private func modeColor(_ mode: String) -> Color {
        switch mode {
        case "direct": .green
        case "revoked", "paused_quota": .red
        case "queued", "pending", "paused": .orange
        default: .secondary
        }
    }
}
