import AppKit
import SwiftUI

/// AI agents the user already pays for (Claude, Codex, Gemini), run on this Mac over the Agent Client Protocol (ACP),
/// the way Orca and Zed run them. Each session gets the Lapal MCP server, so the agent can read and edit notes.
struct AgentKind: Identifiable, Hashable {
    let id: String
    let name: String
    /// npm package that provides the ACP command, installed into `agentsDirectory` when missing.
    let package: String
    let command: String
    let arguments: [String]
    /// Signs in in Terminal, with the agent's own command.
    let login: [String]
    /// Points the agent at one account's own folder, as Orca does, so several accounts stay signed in side by side.
    let homeVariable: String?
}

let agentKinds = [
    AgentKind(id: "claude", name: "Claude", package: "@agentclientprotocol/claude-agent-acp", command: "claude-agent-acp", arguments: [], login: ["claude", "auth", "login"], homeVariable: "CLAUDE_CONFIG_DIR"),
    AgentKind(id: "codex", name: "Codex", package: "@agentclientprotocol/codex-acp", command: "codex-acp", arguments: [], login: ["codex", "login"], homeVariable: "CODEX_HOME"),
    AgentKind(id: "gemini", name: "Gemini", package: "@google/gemini-cli", command: "gemini", arguments: ["--acp"], login: ["gemini"], homeVariable: nil),
]

/// Downloaded agent programs: kept apart from notes so backups stay small.
let agentsDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Lapal Agents", isDirectory: true)

/// Where command-line tools live. Apps do not get the shell's PATH.
/// shortcut: misses Node installed through nvm/fnm; add their folders if someone uses them.
private let toolDirectories: [String] = {
    let home = NSHomeDirectory()
    return [agentsDirectory.appendingPathComponent("node_modules/.bin").path,
            "/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin", home + "/.volta/bin", home + "/.bun/bin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
}()

func toolPath(_ name: String) -> String? {
    toolDirectories.map { $0 + "/" + name }.first { FileManager.default.isExecutableFile(atPath: $0) }
}

var toolEnvironment: [String: String] {
    var environment = ProcessInfo.processInfo.environment
    environment["PATH"] = toolDirectories.joined(separator: ":")
    return environment
}

struct AgentError: LocalizedError {
    let code: Int
    let message: String
    var errorDescription: String? { message }
    /// ACP's "authentication required".
    var needsLogin: Bool { code == -32000 }
}

/// JSON from JSONSerialization, carried across `await` on the main actor.
struct JSONObject: @unchecked Sendable {
    let value: [String: Any]
}

/// One agent process, spoken to in newline-delimited JSON-RPC over its stdin and stdout.
@MainActor final class AgentConnection {
    private let process = Process()
    private let input = Pipe()
    private var buffer = Data()
    private var errors = Data()
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<JSONObject, Error>] = [:]
    /// Agent-to-app notifications and requests: method, params, and the request id to answer (nil for notifications).
    var received: (String, [String: Any], Any?) -> Void = { _, _, _ in }
    var ended: () -> Void = {}

    init(_ kind: AgentKind, environment: [String: String] = toolEnvironment) throws {
        guard let command = toolPath(kind.command) else { throw AgentError(code: 0, message: "\(kind.name) is not installed.") }
        try FileManager.default.createDirectory(at: agentWorkspace, withIntermediateDirectories: true)
        process.executableURL = URL(fileURLWithPath: command)
        process.arguments = kind.arguments
        process.currentDirectoryURL = agentWorkspace
        process.environment = environment
        process.standardInput = input
        let output = Pipe(), errorOutput = Pipe()
        process.standardOutput = output
        process.standardError = errorOutput
        // The main queue keeps messages in order; a Task per chunk would not.
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.read(data) } }
        }
        errorOutput.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.errors = (self?.errors ?? Data()).suffix(4000) + data } }
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.finish() } }
        }
        try process.run()
    }

    func request(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        nextID += 1
        let id = nextID
        try write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        return try await withCheckedThrowingContinuation { pending[id] = $0 }.value
    }

    func notify(_ method: String, _ params: [String: Any]) {
        try? write(["jsonrpc": "2.0", "method": method, "params": params])
    }

    func respond(_ id: Any, result: [String: Any]? = nil, error: AgentError? = nil) {
        var message: [String: Any] = ["jsonrpc": "2.0", "id": id]
        if let error { message["error"] = ["code": error.code, "message": error.message] } else { message["result"] = result ?? [:] }
        try? write(message)
    }

    func close() {
        if process.isRunning { process.terminate() }
    }

    private func write(_ message: [String: Any]) throws {
        guard process.isRunning else { throw AgentError(code: 0, message: "The agent stopped.") }
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: message) + Data("\n".utf8))
    }

    private func read(_ data: Data) {
        buffer.append(data)
        while let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let line = buffer[buffer.startIndex..<end]
            buffer.removeSubrange(buffer.startIndex...end)
            guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            if let method = message["method"] as? String {
                received(method, message["params"] as? [String: Any] ?? [:], message["id"])
            } else if let id = message["id"] as? Int, let waiting = pending.removeValue(forKey: id) {
                if let error = message["error"] as? [String: Any] {
                    waiting.resume(throwing: AgentError(code: error["code"] as? Int ?? 0, message: error["message"] as? String ?? "Agent error"))
                } else {
                    waiting.resume(returning: JSONObject(value: message["result"] as? [String: Any] ?? [:]))
                }
            }
        }
    }

    private func finish() {
        let detail = String(decoding: errors, as: UTF8.self).split(separator: "\n").suffix(3).joined(separator: "\n")
        for waiting in pending.values {
            waiting.resume(throwing: AgentError(code: 0, message: detail.isEmpty ? "The agent stopped." : detail))
        }
        pending = [:]
        ended()
    }

    /// The handshake every use starts with.
    func initialize() async throws -> [String: Any] {
        try await request("initialize", ["protocolVersion": 1, "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false]])
    }
}

/// Where agents run: their scratch folder, apart from the notes (they edit notes through MCP).
let agentWorkspace = agentsDirectory.appendingPathComponent("workspace", isDirectory: true)

struct ChatItem: Identifiable {
    /// `hook`: handled by Lapal before any AI saw it (see core/src/guard.rs); `status` names the action.
    enum Role { case user, agent, tool, note, hook }
    let id = UUID()
    let role: Role
    var text: String
    var status = ""
    var toolID = ""
    /// Which AI wrote an agent reply, so one chat can hold several AIs' turns.
    var agent = ""
}

/// A setting the agent offers through ACP's `configOptions`: model, effort (`thought_level`) and fast mode (`speed`).
/// The agent names its own choices, so new models show up without an app update.
struct AgentOption: Identifiable {
    struct Choice: Hashable { let value: String; let name: String; let detail: String }
    let id: String
    let name: String
    let category: String
    var current: String
    let choices: [Choice]

    /// The categories shown in the chat. The agent's permission mode stays as it is: Lapal asks per tool.
    static let shown = ["model", "thought_level", "speed"]

    init?(_ json: [String: Any]) {
        guard let id = json["id"] as? String, let category = json["category"] as? String, AgentOption.shown.contains(category),
              json["type"] as? String == "select" else { return nil }
        self.id = id
        self.category = category
        name = json["name"] as? String ?? id
        current = json["currentValue"] as? String ?? ""
        choices = (json["options"] as? [[String: Any]] ?? []).compactMap {
            guard let value = $0["value"] as? String else { return nil }
            return Choice(value: value, name: $0["name"] as? String ?? value, detail: $0["description"] as? String ?? "")
        }
    }

    var currentName: String { choices.first { $0.value == current }?.name ?? current }
}

struct PermissionAsk {
    let requestID: Any
    let title: String
    /// (optionId, name, kind)
    let options: [(String, String, String)]
}

struct UsageLimit {
    let name: String
    /// Fraction used, 0–1.
    let used: Double
    let resets: Date?
}

/// A note's conversation with one agent. Its id is kept, so reopening the note picks the conversation up again.
@MainActor final class ChatSession: ObservableObject {
    enum State: Equatable { case idle, starting, ready, needsLogin, failed(String) }
    let kind: AgentKind
    let noteID: Int64
    @Published private(set) var items: [ChatItem] = []
    @Published private(set) var state = State.idle
    @Published private(set) var busy = false
    @Published private(set) var permission: PermissionAsk?
    /// How full the conversation is: tokens used of the model's context window.
    @Published private(set) var context: (used: Int, size: Int)?
    @Published private(set) var options: [AgentOption] = []
    /// What starting is doing now, shown while it takes.
    @Published private(set) var startStep = ""
    private var connection: AgentConnection?
    private var sessionID = ""
    private var activePrompt: UUID?

    init(kind: AgentKind, noteID: Int64) {
        self.kind = kind
        self.noteID = noteID
    }

    /// The saved conversation: one per note, agent and account (a conversation lives in its account's folder).
    private var savedKey: String { "\(noteID)/\(kind.id)/\(AgentHub.shared.activeAccount(kind))" }

    func start() async {
        guard state != .starting else { return }
        connection?.close()
        state = .starting
        do {
            let hub = AgentHub.shared
            startStep = String(localized: "Starting \(kind.name)…")
            let connection = try AgentConnection(kind, environment: hub.environment(kind, account: hub.activeAccount(kind)))
            self.connection = connection
            connection.received = { [weak self] method, params, id in self?.received(method, params, id) }
            connection.ended = { [weak self, weak connection] in
                guard let self, self.connection === connection else { return }
                self.busy = false
                if self.state == .ready || self.state == .starting { self.state = .failed(String(localized: "The agent stopped.")) }
            }
            let started = try await connection.initialize()
            // Not "lapal": that name is taken by the server users register in their own Codex/Claude settings, and
            // Codex then skips this one (its startup fails) and uses theirs, which may point at other data.
            let servers: [[String: Any]] = [["name": agentServerName, "command": try coreURL().path, "args": [lapalDirectory, "mcp"], "env": [[String: String]]()]]
            let canLoad = (started["agentCapabilities"] as? [String: Any])?["loadSession"] as? Bool == true
            if canLoad, let saved = hub.savedChat(savedKey) {
                // The agent replays the conversation as updates, which rebuild the messages.
                items = []
                startStep = String(localized: "Loading the earlier conversation…")
                do {
                    let loaded = try await connection.request("session/load", ["sessionId": saved, "cwd": agentWorkspace.path, "mcpServers": servers])
                    // Its own replayed history is part of what was carried over; show the whole chat instead.
                    if let carried { items = carried }
                    sessionID = saved
                    takeOptions(loaded["configOptions"])
                    state = .ready
                    await applySavedChoices()
                    return
                } catch let error as AgentError where error.needsLogin {
                    throw error
                } catch {
                    items = []
                }
            }
            startStep = String(localized: "Opening a new conversation…")
            let session = try await connection.request("session/new", ["cwd": agentWorkspace.path, "mcpServers": servers])
            sessionID = session["sessionId"] as? String ?? ""
            hub.saveChat(savedKey, sessionID)
            takeOptions(session["configOptions"])
            state = .ready
            await applySavedChoices()
        } catch let error as AgentError where error.needsLogin {
            connection?.close()
            state = .needsLogin
        } catch {
            connection?.close()
            state = .failed(error.localizedDescription)
        }
    }

    /// The account changed: this note's conversation under that account opens instead.
    func switchAccount() async {
        connection?.close()
        connection = nil
        state = .idle
        context = nil
        items = []
        await start()
    }

    /// Starts this note's conversation over; the old one stays with the agent but is no longer opened.
    func restart() async {
        AgentHub.shared.forgetChat(savedKey)
        items = []
        context = nil
        await start()
    }

    func send(_ text: String, about note: String) async {
        if state != .ready { await start() }
        guard state == .ready, let connection else { return }
        // Turns this conversation has not seen (another AI's, on this note) go along first, so it carries on from them.
        let log = NoteChatLog(note: noteID)
        let turns = log.read()
        let unseen = Array(turns.dropFirst(min(AgentHub.shared.seenTurns(savedKey), turns.count)).filter { $0.agent != kind.name }.suffix(20))
        var handoff = ""
        if !unseen.isEmpty {
            handoff = "[Earlier in this note's chat, with other AIs — continue from here]\n"
                + unseen.map { "User: \($0.user)\n\($0.agent): \($0.reply)" }.joined(separator: "\n\n").suffix(12_000)
                + "\n[End of earlier chat]\n\n"
            let names = Set(unseen.map(\.agent)).sorted().joined(separator: ", ")
            items.append(ChatItem(role: .note, text: String(localized: "Carrying on from \(unseen.count) turns with \(names).")))
        }
        let replyStart = items.count + 1
        items.append(ChatItem(role: .user, text: text))
        let prompt = UUID()
        activePrompt = prompt
        busy = true
        defer {
            activePrompt = nil
            busy = false
            AgentHub.shared.working[noteID] = nil
        }
        do {
            let result = try await connection.request("session/prompt", ["sessionId": sessionID, "prompt": [["type": "text", "text": "\(notePrefix) \(note)\n\n\(handoff)\(text)"]]])
            let reply = items.dropFirst(replyStart).filter { $0.role == .agent }.map(\.text).joined(separator: "\n")
            // Some agents say the limit was hit as a short reply instead of an error.
            if reply.count < 400, Self.outOfUsage(reply), let next = AgentHub.shared.fallback(after: kind) {
                items.removeSubrange((replyStart - 1)...)
                AgentHub.shared.switchChat(note: noteID, from: kind, to: next)
                AgentHub.shared.session(next, note: noteID).items.append(ChatItem(role: .note, text: String(localized: "\(kind.name) ran out of usage, so \(next.name) carries on.")))
                AgentHub.shared.pending[noteID] = text
                return
            }
            log.append(NoteChatLog.Turn(agent: kind.name, user: text, reply: reply))
            AgentHub.shared.setSeenTurns(savedKey, log.read().count)
            if kind.id == "codex" { AgentHub.shared.readCodexLimits(AgentHub.shared.activeAccount(kind)) }
            if let reason = result["stopReason"] as? String, reason != "end_turn" {
                items.append(ChatItem(role: .note, text: reason == "cancelled" ? String(localized: "Stopped.") : reason))
            }
        } catch let error as AgentError where error.needsLogin {
            state = .needsLogin
        } catch {
            // Out of usage: the next AI with some left takes the conversation over and gets the same message.
            if Self.outOfUsage(error.localizedDescription), let next = AgentHub.shared.fallback(after: kind) {
                items.removeSubrange((replyStart - 1)...)
                AgentHub.shared.switchChat(note: noteID, from: kind, to: next)
                AgentHub.shared.session(next, note: noteID).items.append(ChatItem(role: .note, text: String(localized: "\(kind.name) ran out of usage, so \(next.name) carries on.")))
                AgentHub.shared.pending[noteID] = text
                return
            }
            items.append(ChatItem(role: .note, text: error.localizedDescription))
        }
    }

    /// Whether an agent's error means its plan's usage ran out (each agent words it its own way).
    nonisolated static func outOfUsage(_ message: String) -> Bool {
        let lower = message.lowercased()
        return ["rate limit", "rate_limit", "usage limit", "limit reached", "hit your limit", "out of usage", "quota"].contains { lower.contains($0) }
    }

    private func takeOptions(_ value: Any?, merging: Bool = false) {
        guard let list = value as? [[String: Any]] else { return }
        let found = list.compactMap(AgentOption.init)
        if let model = found.first(where: { $0.category == "model" }) { AgentHub.shared.rememberModels(kind, model) }
        if merging {
            for option in found {
                if let index = options.firstIndex(where: { $0.id == option.id }) { options[index] = option } else { options.append(option) }
            }
        } else {
            options = found
        }
    }

    /// Changes a setting for this conversation, and remembers it for this agent's next ones.
    func choose(_ option: AgentOption, _ value: String) async {
        AgentHub.shared.setChoice(kind, option.id, value)
        await set(option.id, value)
    }

    private func set(_ id: String, _ value: String) async {
        guard let connection, !sessionID.isEmpty else { return }
        do {
            let result = try await connection.request("session/set_config_option", ["sessionId": sessionID, "configId": id, "value": value])
            if result["configOptions"] != nil { takeOptions(result["configOptions"]) }
            else if let index = options.firstIndex(where: { $0.id == id }) { options[index].current = value }
        } catch {
            items.append(ChatItem(role: .note, text: String(localized: "Could not change the setting: \(error.localizedDescription)")))
        }
    }

    /// The user's last choices for this agent, model first (effort levels depend on the model). A choice the agent no
    /// longer offers is skipped.
    private func applySavedChoices() async {
        let saved = AgentHub.shared.choices(kind)
        for category in AgentOption.shown {
            guard let option = options.first(where: { $0.category == category }), let value = saved[option.id],
                  value != option.current, option.choices.contains(where: { $0.value == value }) else { continue }
            await set(option.id, value)
        }
    }

    /// Adds what the chat hook did, without the AI. Returns the item's id so its text can be filled in later.
    @discardableResult
    func addLocal(_ role: ChatItem.Role, _ text: String, action: String = "") -> UUID {
        let item = ChatItem(role: role, text: text, status: action)
        items.append(item)
        return item.id
    }

    func updateLocal(_ id: UUID, _ text: String) {
        if let index = items.firstIndex(where: { $0.id == id }) { items[index].text = text }
    }

    func cancel() {
        if let permission { answer(permission, optionID: nil) }
        connection?.notify("session/cancel", ["sessionId": sessionID])
    }

    func answer(_ ask: PermissionAsk, optionID: String?) {
        let outcome: [String: Any] = optionID.map { ["outcome": "selected", "optionId": $0] } ?? ["outcome": "cancelled"]
        connection?.respond(ask.requestID, result: ["outcome": outcome])
        permission = nil
    }

    private func received(_ method: String, _ params: [String: Any], _ id: Any?) {
        switch method {
        case "session/update":
            guard let update = params["update"] as? [String: Any] else { return }
            updated(update)
        case "session/request_permission":
            guard let id else { return }
            let call = params["toolCall"] as? [String: Any] ?? [:]
            let options = (params["options"] as? [[String: Any]] ?? []).map {
                ($0["optionId"] as? String ?? "", $0["name"] as? String ?? "", $0["kind"] as? String ?? "")
            }
            let ask = PermissionAsk(requestID: id, title: call["title"] as? String ?? String(localized: "The agent wants to use a tool."), options: options)
            Task { await guardThenAsk(ask, call: call) }
        default:
            // Requests we do not offer (files, terminals) get an error; other notifications need nothing.
            if let id { connection?.respond(id, error: AgentError(code: -32601, message: "Method not found: \(method)")) }
        }
    }

    private func updated(_ update: [String: Any]) {
        let text = (update["content"] as? [String: Any])?["text"] as? String ?? ""
        switch update["sessionUpdate"] as? String {
        case "agent_message_chunk":
            append(.agent, text)
        case "user_message_chunk":
            // Replayed when a saved conversation opens; the note line we add to each message is not the user's.
            var said = text
            if said.hasPrefix(notePrefix) || said.hasPrefix(oldNotePrefix), let end = said.range(of: "\n\n") { said = String(said[end.upperBound...]) }
            if said.hasPrefix("[Earlier in this note's chat"), let end = said.range(of: "[End of earlier chat]\n\n") { said = String(said[end.upperBound...]) }
            append(.user, said)
        case "tool_call":
            items.append(ChatItem(role: .tool, text: update["title"] as? String ?? "", status: update["status"] as? String ?? "", toolID: update["toolCallId"] as? String ?? ""))
            noteWorkingPage(update)
            // Replayed tools and verdicts from an earlier turn cannot stop the current prompt.
            if let prompt = activePrompt {
                Task {
                    if let reason = await blocked(update), activePrompt == prompt { stop(because: reason) }
                }
            }
        case "tool_call_update":
            guard let id = update["toolCallId"] as? String, let index = items.lastIndex(where: { $0.toolID == id }) else { return }
            if let title = update["title"] as? String, !title.isEmpty { items[index].text = title }
            if let status = update["status"] as? String { items[index].status = status }
            noteWorkingPage(update)
        case "config_option_update":
            takeOptions(update["configOptions"], merging: true)
        case "usage_update":
            if let used = update["used"] as? Int, let size = update["size"] as? Int, size > 0 { context = (used, size) }
            let windows = ((update["_meta"] as? [String: Any])?["_claude/rateLimit"] as? [String: Any])?["unifiedWindows"] as? [String: Any]
            if let windows {
                let limits = [("five_hour", String(localized: "5-hour limit")), ("seven_day", String(localized: "Weekly limit"))].compactMap { key, name -> UsageLimit? in
                    guard let window = windows[key] as? [String: Any], let used = window["utilization"] as? Double else { return nil }
                    return UsageLimit(name: name, used: used, resets: (window["resetsAt"] as? Double).map(Date.init(timeIntervalSince1970:)))
                }
                AgentHub.shared.setLimits(kind, limits)
            }
        default:
            break
        }
    }

    /// A Lapal tool naming a page of this note marks that page as the one the AI is on.
    private func noteWorkingPage(_ call: [String: Any]) {
        guard let input = call["rawInput"] as? [String: Any] else { return }
        let page = (input["page_id"] as? NSNumber)?.int64Value ?? (input["to_page_id"] as? NSNumber)?.int64Value
        let note = (input["note_id"] as? NSNumber)?.int64Value
        guard let page, note == nil || note == noteID else { return }
        AgentHub.shared.working[noteID] = (page, kind.name)
    }

    /// The hook's verdict on a tool call: why it must not run, if it must not.
    private func blocked(_ call: [String: Any]) async -> String? {
        let described = [call["title"], call["rawInput"], call["content"], call["locations"]].compactMap { $0 }
            .map { value in
                (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])).map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
            }
            .joined(separator: "\n")
        struct Verdict: Decodable { let blocked: String? }
        guard let output = try? await core(["guard-tool"], stdin: described),
              let verdict = try? JSONDecoder().decode(Verdict.self, from: Data(output.utf8)) else { return nil }
        return verdict.blocked.map { String(localized: String.LocalizationValue($0)) }
    }

    private func guardThenAsk(_ ask: PermissionAsk, call: [String: Any]) async {
        if let reason = await blocked(call) {
            let reject = ask.options.first { $0.2.hasPrefix("reject") }?.0
            answer(ask, optionID: reject)
            items.append(ChatItem(role: .hook, text: String(localized: "Blocked by Lapal: \(reason)."), status: "block"))
        } else {
            permission = ask
        }
    }

    private func stop(because reason: String) {
        cancel()
        items.append(ChatItem(role: .hook, text: String(localized: "Stopped by Lapal: \(reason)."), status: "block"))
    }

    private func append(_ role: ChatItem.Role, _ text: String) {
        if items.last?.role == role, items.last?.agent == (role == .agent ? kind.id : "") { items[items.count - 1].text += text }
        else { items.append(ChatItem(role: role, text: text, agent: role == .agent ? kind.id : "")) }
    }

    /// The chat as it stood with the AI the user switched from: shown here, so it reads as one conversation. The
    /// words themselves reach this AI through `NoteChatLog` with the next message.
    private var carried: [ChatItem]?

    func carryOver(_ earlier: [ChatItem]) {
        guard !busy, !earlier.isEmpty else { return }
        carried = earlier
        items = earlier
    }
}

private let notePrefix = "[Lapal]"
/// What chats saved before the Lapal name start with.
private let oldNotePrefix = "[Peer Notes]"
/// The notes MCP server the app gives each AI session.
let agentServerName = "lapal-app"

struct AgentAccount: Codable, Identifiable, Hashable {
    /// "" for the system default: the agent's usual login (~/.claude, ~/.codex).
    let id: String
    var name: String
}

/// Agents' sessions, installs, accounts and sign-in status, for the whole app.
@MainActor final class AgentHub: ObservableObject {
    static let shared = AgentHub()
    /// The page the user has in view, per note, so the AI is told where they are looking.
    @Published var viewing: [Int64: Int64] = [:]
    /// A request another screen hands to a note's chat (a repository's exam plan), sent once the chat is ready.
    @Published var pending: [Int64: String] = [:]
    /// The page an AI is working on right now, per note, and which AI: shown on the page while it works.
    @Published var working: [Int64: (page: Int64, agent: String)] = [:]
    @Published private(set) var sessions: [String: ChatSession] = [:]
    @Published private(set) var installing: Set<String> = []
    /// Accounts added in Lapal, per agent.
    @Published private(set) var added: [String: [AgentAccount]]
    /// The account each agent uses now, per agent ("" = system default).
    @Published private(set) var active: [String: String]
    /// Who each account is signed in as, keyed "agent/account"; "" when signed out, nil until checked.
    @Published private(set) var labels: [String: String] = [:]
    /// Subscription limits the agent last reported, keyed "agent/account": they belong to the account, not a chat.
    /// Last usage each account reported, kept across launches so the footer shows it before the next chat.
    @Published private(set) var limits: [String: [UsageLimit]] = AgentHub.savedLimits()

    private static func savedLimits() -> [String: [UsageLimit]] {
        guard let saved = UserDefaults.standard.dictionary(forKey: "agentLimits") as? [String: [[String: Any]]] else { return [:] }
        return saved.mapValues { $0.compactMap { item in
            guard let name = item["name"] as? String, let used = item["used"] as? Double else { return nil }
            return UsageLimit(name: name, used: used, resets: (item["resets"] as? Double).map { Date(timeIntervalSince1970: $0) })
        } }
    }
    @Published var problem: String?

    init() {
        let defaults = UserDefaults.standard
        added = (defaults.data(forKey: "agentAccounts")).flatMap { try? JSONDecoder().decode([String: [AgentAccount]].self, from: $0) } ?? [:]
        active = defaults.dictionary(forKey: "agentActiveAccounts") as? [String: String] ?? [:]
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(added), forKey: "agentAccounts")
        UserDefaults.standard.set(active, forKey: "agentActiveAccounts")
    }

    /// The note's conversation with the agent.
    func session(_ kind: AgentKind, note: Int64) -> ChatSession {
        let key = "\(note)/\(kind.id)"
        if let session = sessions[key] { return session }
        let session = ChatSession(kind: kind, noteID: note)
        sessions[key] = session
        return session
    }

    func existingSession(_ kind: AgentKind, note: Int64) -> ChatSession? { sessions["\(note)/\(kind.id)"] }

    /// Each AI's models as it last listed them, so the model menu can offer another AI's models before it starts.
    @Published private(set) var knownModels: [String: (option: String, choices: [AgentOption.Choice])] = {
        guard let saved = UserDefaults.standard.dictionary(forKey: "agentModels") as? [String: [String: Any]] else { return [:] }
        return saved.compactMapValues { entry in
            guard let option = entry["option"] as? String, let list = entry["choices"] as? [[String]] else { return nil }
            return (option, list.filter { $0.count == 2 }.map { AgentOption.Choice(value: $0[0], name: $0[1], detail: "") })
        }
    }()

    func rememberModels(_ kind: AgentKind, _ model: AgentOption) {
        knownModels[kind.id] = (model.id, model.choices.map { AgentOption.Choice(value: $0.value, name: $0.name, detail: "") })
        UserDefaults.standard.set(knownModels.mapValues { ["option": $0.option, "choices": $0.choices.map { [$0.value, $0.name] }] as [String: Any] },
                                  forKey: "agentModels")
    }

    /// The model last chosen for an AI, by name, for the chat's model button.
    func chosenModelName(_ kind: AgentKind) -> String? {
        guard let known = knownModels[kind.id], let value = choices(kind)[known.option] else { return nil }
        return known.choices.first { $0.value == value }?.name
    }

    /// Moves a note's chat to another AI, optionally with a model chosen: the conversation so far comes along.
    /// Another installed, signed-in AI with usage left, in the usual order, to carry on when `kind` runs out.
    func fallback(after kind: AgentKind) -> AgentKind? {
        agentKinds.first { other in
            other.id != kind.id && installed(other) && label(other, activeAccount(other))?.isEmpty == false
                && currentLimits(other).allSatisfy { $0.used < 0.95 }
        }
    }

    func switchChat(note: Int64, from: AgentKind, to: AgentKind, model: String? = nil) {
        if let model, let known = knownModels[to.id] { setChoice(to, known.option, model) }
        guard from.id != to.id else { return }
        let target = session(to, note: note)
        if let source = existingSession(from, note: note) { target.carryOver(source.items) }
        UserDefaults.standard.set(to.id, forKey: "agent")
    }

    func savedChat(_ key: String) -> String? { (UserDefaults.standard.dictionary(forKey: "agentChats") as? [String: String])?[key] }

    func saveChat(_ key: String, _ id: String) {
        var chats = UserDefaults.standard.dictionary(forKey: "agentChats") as? [String: String] ?? [:]
        chats[key] = id
        UserDefaults.standard.set(chats, forKey: "agentChats")
    }

    func forgetChat(_ key: String) {
        var chats = UserDefaults.standard.dictionary(forKey: "agentChats") as? [String: String] ?? [:]
        chats[key] = nil
        UserDefaults.standard.set(chats, forKey: "agentChats")
    }

    /// How many turns of a note's shared chat log a conversation ("note/agent/account") has seen.
    func seenTurns(_ key: String) -> Int { (UserDefaults.standard.dictionary(forKey: "agentSeenTurns") as? [String: Int])?[key] ?? 0 }

    func setSeenTurns(_ key: String, _ count: Int) {
        var seen = UserDefaults.standard.dictionary(forKey: "agentSeenTurns") as? [String: Int] ?? [:]
        seen[key] = count
        UserDefaults.standard.set(seen, forKey: "agentSeenTurns")
    }

    /// The model, effort and speed last chosen per agent (by option id), for its next conversations.
    func choices(_ kind: AgentKind) -> [String: String] {
        (UserDefaults.standard.dictionary(forKey: "agentChoices") as? [String: [String: String]])?[kind.id] ?? [:]
    }

    func setChoice(_ kind: AgentKind, _ id: String, _ value: String) {
        var all = UserDefaults.standard.dictionary(forKey: "agentChoices") as? [String: [String: String]] ?? [:]
        all[kind.id, default: [:]][id] = value
        UserDefaults.standard.set(all, forKey: "agentChoices")
    }

    func setLimits(_ kind: AgentKind, _ found: [UsageLimit], account: String? = nil) {
        limits["\(kind.id)/\(account ?? activeAccount(kind))"] = found
        UserDefaults.standard.set(limits.mapValues { $0.map { limit -> [String: Any] in
            var item: [String: Any] = ["name": limit.name, "used": limit.used]
            if let resets = limit.resets { item["resets"] = resets.timeIntervalSince1970 }
            return item
        } }, forKey: "agentLimits")
    }

    /// Claude reports its limits only during a chat; its local `/usage` command (no model call, no usage spent) tells
    /// them at any time, so the usage row is right from launch.
    private func readClaudeLimits(_ connection: AgentConnection, account: String) async {
        guard let kind = agentKinds.first(where: { $0.id == "claude" }) else { return }
        var text = ""
        connection.received = { method, params, _ in
            guard method == "session/update", let update = params["update"] as? [String: Any],
                  update["sessionUpdate"] as? String == "agent_message_chunk" else { return }
            text += (update["content"] as? [String: Any])?["text"] as? String ?? ""
        }
        guard let session = try? await connection.request("session/new", ["cwd": agentWorkspace.path, "mcpServers": []]),
              let id = session["sessionId"] as? String,
              (try? await connection.request("session/prompt", ["sessionId": id, "prompt": [["type": "text", "text": "/usage"]]])) != nil else { return }
        let found = Self.claudeLimits(text)
        if !found.isEmpty { setLimits(kind, found, account: account) }
    }

    /// Reads the adapter's `/usage` report: "**5-hour limit** — **43%** · Resets Dec 11, 3:00 PM GMT+9".
    nonisolated static func claudeLimits(_ report: String, now: Date = Date()) -> [UsageLimit] {
        let names = [("5-hour limit", String(localized: "5-hour limit")), ("Weekly · all models", String(localized: "Weekly limit"))]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy MMM d, h:mm a z"
        let year = Calendar.current.component(.year, from: now)
        return names.compactMap { label, name -> UsageLimit? in
            guard let line = report.split(separator: "\n").first(where: { $0.hasPrefix("**\(label)**") }),
                  let percent = line.split(separator: "**").dropFirst(2).first.flatMap({ Double($0.dropLast()) }) else { return nil }
            var resets: Date?
            if let range = line.range(of: " · Resets "), var date = formatter.date(from: "\(year) " + line[range.upperBound...]) {
                // The report leaves out the year: a date already well past is next year's (a reset in late December).
                if date < now.addingTimeInterval(-86_400) { date = formatter.date(from: "\(year + 1) " + line[range.upperBound...]) ?? date }
                resets = date
            }
            return UsageLimit(name: name, used: percent / 100, resets: resets)
        }
    }

    /// codex-acp keeps the plan limits to itself, but Codex writes them into every session log: read the newest one.
    func readCodexLimits(_ account: String) {
        guard let kind = agentKinds.first(where: { $0.id == "codex" }) else { return }
        let folder = environment(kind, account: account)["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex"
        let found = Self.codexLimits(sessions: URL(fileURLWithPath: folder).appendingPathComponent("sessions"))
        if !found.isEmpty { setLimits(kind, found, account: account) }
    }

    /// shortcut: looks only at the newest day's logs (sessions/YYYY/MM/DD); walk back further if that day can lack limits.
    nonisolated static func codexLimits(sessions: URL, now: Date = Date()) -> [UsageLimit] {
        let manager = FileManager.default
        var day = sessions
        for _ in 0..<3 {
            guard let newest = (try? manager.contentsOfDirectory(atPath: day.path))?.filter({ Int($0) != nil }).max() else { return [] }
            day = day.appendingPathComponent(newest)
        }
        let logs = ((try? manager.contentsOfDirectory(at: day, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "jsonl" }
            .sorted { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        for log in logs.prefix(5) {
            guard let handle = try? FileHandle(forReadingFrom: log) else { continue }
            defer { try? handle.close() }
            // Logs grow large; the latest limits are near the end.
            let size = (try? handle.seekToEnd()) ?? 0
            try? handle.seek(toOffset: size > 1_000_000 ? size - 1_000_000 : 0)
            let text = String(decoding: handle.readDataToEndOfFile(), as: UTF8.self)
            for line in text.split(separator: "\n").reversed() where line.contains("\"rate_limits\"") {
                guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let limits = (event["payload"] as? [String: Any])?["rate_limits"] as? [String: Any] else { continue }
                let found = [("primary", String(localized: "5-hour limit")), ("secondary", String(localized: "Weekly limit"))].compactMap { key, name -> UsageLimit? in
                    guard let window = limits[key] as? [String: Any], let percent = (window["used_percent"] as? NSNumber)?.doubleValue else { return nil }
                    let resets = (window["resets_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                    // A window that has reset since the log was written starts again from nothing.
                    return UsageLimit(name: name, used: resets.map { $0 < now } == true ? 0 : percent / 100, resets: resets)
                }
                if !found.isEmpty { return found }
            }
        }
        return []
    }

    /// A window whose reset time has passed is shown as unused rather than as the last number the AI reported.
    func currentLimits(_ kind: AgentKind) -> [UsageLimit] {
        (limits["\(kind.id)/\(activeAccount(kind))"] ?? []).map { limit in
            limit.resets.map { $0 < Date() } == true ? UsageLimit(name: limit.name, used: 0, resets: nil) : limit
        }
    }

    func installed(_ kind: AgentKind) -> Bool { toolPath(kind.command) != nil }

    func accounts(_ kind: AgentKind) -> [AgentAccount] {
        [AgentAccount(id: "", name: String(localized: "System default"))] + added[kind.id, default: []]
    }

    func activeAccount(_ kind: AgentKind) -> String {
        let id = active[kind.id] ?? ""
        return accounts(kind).contains { $0.id == id } ? id : ""
    }

    func label(_ kind: AgentKind, _ account: String) -> String? { labels["\(kind.id)/\(account)"] }

    private func home(_ kind: AgentKind, _ account: String) -> URL {
        agentsDirectory.appendingPathComponent("accounts/\(kind.id)/\(account)", isDirectory: true)
    }

    /// The environment an agent runs in for one account: the system default as is, an added account in its own home.
    func environment(_ kind: AgentKind, account: String) -> [String: String] {
        var environment = toolEnvironment
        guard !account.isEmpty, let variable = kind.homeVariable else { return environment }
        let home = home(kind, account)
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        environment[variable] = home.path
        // A token in the environment would override the account's own login.
        environment["CLAUDE_CODE_OAUTH_TOKEN"] = nil
        if kind.id == "codex" {
            // As Orca does: added Codex accounts keep the settings of the usual ~/.codex/config.toml.
            let source = URL(fileURLWithPath: NSHomeDirectory() + "/.codex/config.toml")
            if let settings = try? Data(contentsOf: source), !settings.isEmpty {
                try? settings.write(to: home.appendingPathComponent("config.toml"), options: .atomic)
            }
        }
        return environment
    }

    func addAccount(_ kind: AgentKind) {
        let account = AgentAccount(id: UUID().uuidString, name: String(localized: "Account \(added[kind.id, default: []].count + 2)"))
        added[kind.id, default: []].append(account)
        save()
        logIn(kind, account: account.id)
    }

    /// Forgets an added account and its folder (its login there goes with it).
    func removeAccount(_ kind: AgentKind, _ account: String) {
        guard !account.isEmpty else { return }
        try? FileManager.default.trashItem(at: home(kind, account), resultingItemURL: nil)
        added[kind.id]?.removeAll { $0.id == account }
        labels["\(kind.id)/\(account)"] = nil
        if activeAccount(kind) == account || active[kind.id] == account { select(kind, "") } else { save() }
    }

    func select(_ kind: AgentKind, _ account: String) {
        guard active[kind.id] != account else { return }
        active[kind.id] = account
        save()
        for session in sessions.values where session.kind == kind && session.state != .idle {
            Task { await session.switchAccount() }
        }
    }

    func install(_ kind: AgentKind) async {
        guard let npm = toolPath("npm") else { problem = String(localized: "Installing agents needs Node.js."); return }
        installing.insert(kind.id)
        defer { installing.remove(kind.id) }
        do {
            try FileManager.default.createDirectory(at: agentsDirectory, withIntermediateDirectories: true)
            let environment = toolEnvironment
            let directory = agentsDirectory.path
            try await Task.detached {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: npm)
                process.arguments = ["install", "--prefix", directory, "--no-fund", "--no-audit", kind.package]
                process.environment = environment
                let output = Pipe()
                process.standardOutput = output
                process.standardError = output
                try process.run()
                let log = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if process.terminationStatus != 0 {
                    throw AgentError(code: 0, message: String(decoding: log.suffix(1500), as: UTF8.self))
                }
            }.value
            await refresh(kind)
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Opens Terminal on the agent's own sign-in command, in the account's folder; Lapal never sees its secrets.
    func logIn(_ kind: AgentKind, account: String) {
        guard let command = toolPath(kind.login[0]) ?? bundledLogin(kind) else { problem = String(localized: "Install \(kind.name) first."); return }
        let quote = { (text: String) in "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-\(kind.id)-login.command")
        var lines = ["#!/bin/zsh", "export PATH=\(quote(toolDirectories.joined(separator: ":")))"]
        if let variable = kind.homeVariable, let home = environment(kind, account: account)[variable] {
            lines += ["export \(variable)=\(quote(home))", "unset CLAUDE_CODE_OAUTH_TOKEN"]
        }
        lines.append(([command] + kind.login.dropFirst()).map(quote).joined(separator: " "))
        do {
            try (lines.joined(separator: "\n") + "\n").write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            NSWorkspace.shared.open(script)
        } catch {
            problem = error.localizedDescription
        }
    }

    /// The Claude adapter carries its own `claude` program, for people without Claude Code installed.
    private func bundledLogin(_ kind: AgentKind) -> String? {
        guard kind.id == "claude" else { return nil }
        return ["arm64", "x64"].map { agentsDirectory.appendingPathComponent("node_modules/@anthropic-ai/claude-agent-sdk-darwin-\($0)/claude").path }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func refresh(_ kind: AgentKind) async {
        for account in accounts(kind) { await refresh(kind, account.id) }
    }

    /// Reads who an account is signed in as: from the agent when it can say, else from the files its sign-in writes.
    func refresh(_ kind: AgentKind, _ account: String) async {
        let key = "\(kind.id)/\(account)"
        guard installed(kind) else { labels[key] = nil; return }
        let environment = environment(kind, account: account)
        var label: String?
        if let connection = try? AgentConnection(kind, environment: environment) {
            defer { connection.close() }
            let started = try? await connection.initialize()
            let capabilities = (started?["agentCapabilities"] as? [String: Any])?["auth"] as? [String: Any]
            if capabilities?["status"] != nil, let status = try? await connection.request("auth/status", [:]) {
                switch status["state"] as? String {
                case "authenticated":
                    let signedIn = (status["accounts"] as? [[String: Any]])?.first { $0["active"] as? Bool == true }
                    label = [signedIn?["label"] as? String, signedIn?["email"] as? String].compactMap { $0 }.joined(separator: " · ")
                    if label?.isEmpty != false { label = String(localized: "Signed in") }
                case "unauthenticated":
                    label = ""
                default:
                    break
                }
            }
            if kind.id == "claude", label?.isEmpty == false { await readClaudeLimits(connection, account: account) }
        }
        if label == nil {
            let file = ["codex": "auth.json", "gemini": "oauth_creds.json"][kind.id]
            let folder = kind.homeVariable.flatMap { environment[$0] } ?? NSHomeDirectory() + "/.\(kind.id)"
            label = file.map { FileManager.default.fileExists(atPath: folder + "/" + $0) } == true ? String(localized: "Signed in") : ""
        }
        labels[key] = label
        if kind.id == "codex" { readCodexLimits(account) }
    }
}

/// Chat with an agent beside a note: each note has its own conversation with each agent.
struct AgentPanel: View {
    let noteID: Int64
    let title: String
    @ObservedObject private var hub = AgentHub.shared
    @AppStorage("agent") private var agentID = "claude"
    private var kind: AgentKind { agentKinds.first { $0.id == agentID } ?? agentKinds[0] }

    var body: some View {
        AgentChat(session: hub.session(kind, note: noteID), agentID: $agentID, title: title)
            .id("\(noteID)/\(kind.id)")
    }
}

private struct AgentChat: View {
    @ObservedObject var session: ChatSession
    @Binding var agentID: String
    let title: String
    @ObservedObject private var hub = AgentHub.shared
    @EnvironmentObject private var library: NoteLibrary
    @State private var draft = ""
    /// The Turtleneck sheet the chat hook opened: search words, the note to add to (nil: a new note), and tab.
    @State private var hookSheet: HookSheet?

    struct HookSheet: Identifiable {
        let id = UUID()
        let search: String
        let target: Int64?
        let tab: Int
    }
    @FocusState private var typing: Bool

    private var note: String {
        let page = hub.viewing[session.noteID].map { " The user is looking at page id \($0)." } ?? ""
        return "Open note: id \(session.noteID), title “\(title)”.\(page) Edit notes with the \(agentServerName) tools (this app's notes), not any other notes server."
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if !hub.installed(session.kind) {
                banner(String(localized: "\(session.kind.name) is not installed."), action: String(localized: "Install \(session.kind.name)"), busy: hub.installing.contains(session.kind.id)) {
                    Task { await hub.install(session.kind) }
                }
            } else if session.state == .needsLogin {
                banner(String(localized: "Sign in to \(session.kind.name) to start."), action: String(localized: "Sign in…"), busy: false) {
                    hub.logIn(session.kind, account: hub.activeAccount(session.kind))
                }
            }
            if session.items.isEmpty && session.state != .starting {
                emptyState
            } else {
                messages
            }
            if let ask = session.permission { permissionCard(ask) }
            composer
        }
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: hub.installing) { if hub.installed(session.kind) && session.state == .idle { await session.start() } }
        .task(id: "\(hub.pending[session.noteID] ?? "")|\(session.state == .ready)") {
            guard session.state == .ready, !session.busy, let text = hub.pending[session.noteID] else { return }
            hub.pending[session.noteID] = nil
            submit(text)
        }
        .sheet(item: $hookSheet) { sheet in
            TurtleneckSheet(target: sheet.target, initialSearch: sheet.search, initialTab: sheet.tab).environmentObject(library)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Spacer()
                Button { Task { await session.restart() } } label: { Image(systemName: "square.and.pencil") }
                    .buttonStyle(.borderless).disabled(session.busy).help("New conversation")
                SettingsLink { Image(systemName: "person.crop.circle") }.buttonStyle(.borderless).help("AI accounts")
            }
            HStack(spacing: 8) {
                Label(title, systemImage: "doc.text").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    /// One button for which AI and model answer, small at the top level: each AI is a submenu of its own models
    /// (switching keeps the chat), then effort and fast mode for the one in use. "✳ Opus 5.5 · High ⚡".
    private var settingsMenu: some View {
        let model = session.options.first { $0.category == "model" }
        let effort = session.options.first { $0.category == "thought_level" }
        let speed = session.options.first { $0.category == "speed" }
        let fast = speed?.current == "on"
        let modelName = model?.currentName ?? hub.chosenModelName(session.kind) ?? session.kind.name
        let summary = [modelName, effort.map { $0.current == "default" ? nil : $0.currentName } ?? nil].compactMap { $0 }.joined(separator: " · ")
        return Menu {
            ForEach(agentKinds.filter { hub.installed($0) }, id: \.id) { kind in
                Menu {
                    let current = kind.id == session.kind.id
                    let choices = current ? (model?.choices ?? []) : (hub.knownModels[kind.id]?.choices ?? [])
                    let chosen = current ? model?.current : hub.knownModels[kind.id].flatMap { hub.choices(kind)[$0.option] }
                    if choices.isEmpty {
                        Button(current ? String(localized: "Default model") : String(localized: "Use \(kind.name)")) { switchTo(kind, model: nil) }
                    }
                    ForEach(choices, id: \.value) { choice in
                        Toggle(choice.name, isOn: Binding(get: { current && chosen == choice.value }, set: { _ in
                            if current, let model { Task { await session.choose(model, choice.value) } } else { switchTo(kind, model: choice.value) }
                        }))
                    }
                } label: {
                    Label { Text(kind.id == session.kind.id ? String(localized: "\(kind.name) (in use)") : kind.name) } icon: { AgentMark(kind: kind) }
                }
            }
            if let effort {
                Divider()
                Picker(String(localized: "Effort"), selection: Binding(get: { effort.current }, set: { value in Task { await session.choose(effort, value) } })) {
                    ForEach(effort.choices, id: \.self) { Text($0.name).tag($0.value) }
                }
                .pickerStyle(.menu)
            }
            if let speed, speed.choices.contains(where: { $0.value == "on" }) {
                Toggle("Fast Mode", isOn: Binding(get: { fast }, set: { on in Task { await session.choose(speed, on ? "on" : "off") } }))
            }
        } label: {
            HStack(spacing: 4) {
                AgentMark(kind: session.kind)
                Text(summary).lineLimit(1)
                if fast { Image(systemName: "bolt.fill").foregroundStyle(.orange) }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
        }
        .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize()
        .disabled(session.busy)
        .help("AI, model, effort and fast mode")
    }

    /// The AI that wrote `item`, when it is not the one that wrote the previous reply (and more than one has answered).
    private func speakerChange(_ item: ChatItem) -> AgentKind? {
        let replies = session.items.filter { $0.role == .agent && !$0.agent.isEmpty }
        guard Set(replies.map(\.agent)).count > 1, let index = replies.firstIndex(where: { $0.id == item.id }) else { return nil }
        guard index == 0 || replies[index - 1].agent != item.agent else { return nil }
        return agentKinds.first { $0.id == item.agent }
    }

    /// Another AI (or another AI's model) takes over this note's chat; what was said so far stays on screen.
    private func switchTo(_ kind: AgentKind, model: String?) {
        hub.switchChat(note: session.noteID, from: session.kind, to: kind, model: model)
        agentID = kind.id
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "sparkles").font(.system(size: 34)).foregroundStyle(.tint)
            Text("Ask \(session.kind.name) about this note").font(.headline)
            Text("It can read and edit this note, add pages, and make exams.").font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            VStack(spacing: 8) {
                ForEach([String(localized: "Summarize this note"),
                         String(localized: "Make a 10-question exam from this note"),
                         String(localized: "Put the key ideas on a new page")], id: \.self) { suggestion in
                    Button { submit(suggestion) } label: {
                        Text(suggestion).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 8)
                            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .disabled(!hub.installed(session.kind) || session.state == .needsLogin)
                }
            }
            .frame(maxWidth: 300)
            if case .failed(let message) = session.state {
                Text(message).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var messages: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(session.items) { item in row(item).id(item.id) }
                    if session.state == .starting {
                        // While the agent starts and replays the conversation, the turns Lapal kept are shown.
                        if session.items.isEmpty {
                            ForEach(Array(NoteChatLog(note: session.noteID).read().suffix(6).enumerated()), id: \.offset) { _, turn in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(turn.user).font(.callout).padding(8)
                                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                                        .frame(maxWidth: .infinity, alignment: .trailing)
                                    Text(turn.reply).font(.callout).lineLimit(8)
                                }
                                .opacity(0.55)
                            }
                        }
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(session.startStep).font(.caption).foregroundStyle(.secondary)
                        }
                    } else if session.busy && session.items.last?.role != .agent {
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Thinking…").font(.caption).foregroundStyle(.secondary) }
                    }
                    if case .failed(let message) = session.state {
                        Text(message).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(14)
            }
            .onChange(of: session.items.last?.text) { proxy.scrollTo("end", anchor: .bottom) }
            .onChange(of: session.items.count) { proxy.scrollTo("end", anchor: .bottom) }
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
        }
    }

    @ViewBuilder private func row(_ item: ChatItem) -> some View {
        switch item.role {
        case .user:
            HStack {
                Spacer(minLength: 40)
                Text(item.text).textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 14))
            }
        case .agent:
            VStack(alignment: .leading, spacing: 4) {
                // In a chat that more than one AI has answered, each AI's turn starts with its name.
                if let kind = speakerChange(item) {
                    HStack(spacing: 4) { AgentMark(kind: kind); Text(kind.name) }.font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
                Text((try? AttributedString(markdown: item.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(item.text))
                    .textSelection(.enabled)
                    .lineSpacing(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .tool:
            Label(item.text, systemImage: item.status == "completed" ? "checkmark.circle.fill" : item.status == "failed" ? "xmark.circle.fill" : "gearshape")
                .font(.caption).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(item.status == "failed" ? Color.red : .secondary)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.quaternary.opacity(0.5), in: Capsule())
        case .note:
            Text(item.text).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
        case .hook:
            hookCard(item)
        }
    }

    private func permissionCard(_ ask: PermissionAsk) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(ask.title, systemImage: "hand.raised.fill").font(.callout.weight(.semibold))
            HStack {
                ForEach(ask.options, id: \.0) { option in
                    if option.2.hasPrefix("allow") {
                        Button(option.1) { session.answer(ask, optionID: option.0) }.buttonStyle(.borderedProminent)
                    } else {
                        Button(option.1) { session.answer(ask, optionID: option.0) }.buttonStyle(.bordered)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 12).padding(.bottom, 8)
    }

    /// The message box: what you type on top; the model, effort and fast mode (as the agent offers them) and send below.
    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Ask \(session.kind.name) about this note", text: $draft, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(1...8)
                .focused($typing)
                .onSubmit(send)
            HStack(spacing: 8) {
                settingsMenu
                Spacer(minLength: 0)
                sendButton
            }
        }
        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 7)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(typing ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.25)))
        .padding(12)
    }

    @ViewBuilder private var sendButton: some View {
            if session.busy {
                Button { session.cancel() } label: { Image(systemName: "stop.circle.fill").font(.title2) }
                    .buttonStyle(.plain).help("Stop")
            } else {
                let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.title2).foregroundStyle(empty ? Color.secondary : Color.accentColor) }
                    .buttonStyle(.plain).disabled(empty || !hub.installed(session.kind)).help("Send")
            }
    }

    private func banner(_ message: String, action: String, busy: Bool, perform: @escaping () -> Void) -> some View {
        HStack {
            Text(message).font(.callout)
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            Button(action, action: perform).disabled(busy)
        }
        .padding(10).background(.yellow.opacity(0.12))
    }

    private func hookCard(_ item: ChatItem) -> some View {
        let blocked = item.status == "block"
        return VStack(alignment: .leading, spacing: 8) {
            Label(blocked ? String(localized: "Blocked") : String(localized: "Done by Lapal with Turtleneck"),
                  systemImage: blocked ? "hand.raised.fill" : "graduationcap.fill")
                .font(.caption.weight(.bold))
                .foregroundStyle(blocked ? Color.red : Color.accentColor)
            Text(item.text).font(.callout).textSelection(.enabled)
            if item.status == "assignments" {
                Button("Open Assignment Calendar") { library.selection = .calendar }.buttonStyle(.link)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((blocked ? Color.red : Color.accentColor).opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private func send() {
        submit(draft)
        draft = ""
    }

    /// Every message passes the hook first: secrets stop here, TLS requests go straight to Turtleneck's runner, the
    /// rest goes to the AI.
    private func submit(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !session.busy else { return }
        Task {
            struct Route: Decodable { let action: String; let reason: String?; let query: String?; let target: String? }
            let route = (try? await core(["route-message"], stdin: text)).flatMap { try? JSONDecoder().decode(Route.self, from: Data($0.utf8)) }
            switch route?.action {
            case "block":
                // Not shown in the chat either: the secret stays out of everything.
                session.addLocal(.hook, String(localized: "Not sent: the message contains \(String(localized: String.LocalizationValue(route?.reason ?? "a secret"))). Never type passwords, cookies or tokens into a chat; Turtleneck keeps school logins in the Keychain."), action: "block")
            case "tls-files":
                session.addLocal(.user, text)
                let newNote = route?.target == "new"
                session.addLocal(.hook, newNote ? String(localized: "Opened TLS files to make a new note.") : String(localized: "Opened TLS files to add to this note."), action: "tls-files")
                hookSheet = HookSheet(search: route?.query ?? "", target: newNote ? nil : session.noteID, tab: 0)
            case "exams":
                session.addLocal(.user, text)
                session.addLocal(.hook, String(localized: "Opened your Turtleneck exams."), action: "exams")
                hookSheet = HookSheet(search: "", target: session.noteID, tab: 1)
            case "assignments":
                session.addLocal(.user, text)
                let card = session.addLocal(.hook, String(localized: "Checking TLS for your assignments through Turtleneck… (up to two minutes)"), action: "assignments")
                struct Checked: Decodable { let report: String }
                do {
                    let report = try JSONDecoder().decode(Checked.self, from: Data(await core(["turtleneck-check-assignments"]).utf8)).report
                    session.updateLocal(card, report.isEmpty ? String(localized: "Turtleneck found nothing new to report.") : report)
                } catch {
                    session.updateLocal(card, String(localized: "The check did not finish: \(error.localizedDescription)"))
                }
            default:
                await session.send(text, about: note)
            }
        }
    }
}

/// Settings › AI Accounts: install each agent, and add and sign in to as many accounts of it as you like.
struct AgentAccountsView: View {
    @ObservedObject private var hub = AgentHub.shared

    var body: some View {
        Form {
            if toolPath("npm") == nil {
                Section {
                    Text("Installing agents needs Node.js.")
                    Link("Download Node.js", destination: URL(string: "https://nodejs.org/en/download")!)
                }
            }
            ForEach(agentKinds) { kind in
                Section {
                    if !hub.installed(kind) {
                        HStack {
                            Text("Not installed").foregroundStyle(.secondary)
                            Spacer()
                            if hub.installing.contains(kind.id) { ProgressView().controlSize(.small) }
                            Button("Install") { Task { await hub.install(kind) } }.disabled(hub.installing.contains(kind.id))
                        }
                    } else {
                        ForEach(hub.accounts(kind)) { account in row(kind, account) }
                        if kind.homeVariable != nil {
                            Button("Add account…", systemImage: "plus") { hub.addAccount(kind) }
                        } else {
                            Text("\(kind.name) uses one account on this Mac.").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    HStack {
                        Text(kind.name)
                        Spacer()
                        if hub.installed(kind) {
                            Button("Check", systemImage: "arrow.clockwise") { Task { await hub.refresh(kind) } }
                                .labelStyle(.iconOnly).buttonStyle(.borderless)
                        }
                    }
                }
            }
            Section {
                Text("Each added account keeps its own login in its own folder, so switching needs no new sign-in and the others stay signed in. Usage counts against each account's own plan. Signing in happens in Terminal with each agent's own command. Downloads go to \(agentsDirectory.path).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let problem = hub.problem {
                Text(problem).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 560)
        .task { for kind in agentKinds { await hub.refresh(kind) } }
        .tabItem { Label("AI Accounts", systemImage: "sparkles") }
    }

    private func row(_ kind: AgentKind, _ account: AgentAccount) -> some View {
        let isActive = hub.activeAccount(kind) == account.id
        let label = hub.label(kind, account.id)
        return HStack {
            Image(systemName: isActive ? "checkmark.circle.fill" : "circle").foregroundStyle(isActive ? Color.accentColor : .secondary)
            VStack(alignment: .leading) {
                Text(account.name)
                Text(label == nil ? String(localized: "Checking…") : label!.isEmpty ? String(localized: "Not signed in") : label!)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !isActive { Button("Use") { hub.select(kind, account.id) } }
            Button(label?.isEmpty == false ? "Sign in again…" : "Sign in…") { hub.logIn(kind, account: account.id) }
            if !account.id.isEmpty {
                Button("Remove", systemImage: "trash", role: .destructive) { hub.removeAccount(kind, account.id) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
        }
    }
}

/// Under the note list: the AI account in use and how much is left, for the agent picked in the AI panel.
/// The sidebar's foot: how much of each AI's plan is used, in one row ("Usage ✳ 43%  ◎ 0%  ⚠✦  ↻"). Hover for the
/// account, every limit and when it resets; click to switch or add an account.
struct AgentUsageFooter: View {
    /// The open note, whose conversation's length goes in the help of the AI in use.
    let noteID: Int64?
    @ObservedObject private var hub = AgentHub.shared
    @State private var refreshing = false

    var body: some View {
        HStack(spacing: 10) {
            Text("Usage").foregroundStyle(.secondary)
            ForEach(agentKinds.filter { hub.installed($0) }, id: \.id) { kind in
                UsageChip(kind: kind, noteID: noteID)
            }
            Spacer(minLength: 0)
            Button {
                refreshing = true
                Task { for kind in agentKinds where hub.installed(kind) { await hub.refresh(kind) }; refreshing = false }
            } label: {
                Image(systemName: "arrow.clockwise").rotationEffect(.degrees(refreshing ? 360 : 0))
                    .animation(refreshing ? .linear(duration: 1).repeatForever(autoreverses: false) : .default, value: refreshing)
            }
            .buttonStyle(.borderless).help("Check the AI accounts again")
        }
        .font(.callout)
    }
}

private struct UsageChip: View {
    let kind: AgentKind
    let noteID: Int64?
    @ObservedObject private var hub = AgentHub.shared

    var body: some View {
        let current = hub.activeAccount(kind)
        let signedOut = hub.label(kind, current) == ""
        // The shortest window (the five-hour one) is what runs out first.
        let used = hub.currentLimits(kind).first.map { min(max($0.used, 0), 1) }
        Menu {
            ForEach(hub.accounts(kind)) { account in
                Toggle(isOn: Binding(get: { account.id == current }, set: { if $0 { hub.select(kind, account.id) } })) {
                    Text([account.name, hub.label(kind, account.id).flatMap { $0.isEmpty ? String(localized: "Not signed in") : $0 }].compactMap { $0 }.joined(separator: " — "))
                }
            }
            if kind.homeVariable != nil {
                Divider()
                Button("Add account…") { hub.addAccount(kind) }
            }
        } label: {
            HStack(spacing: 3) {
                if signedOut { Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary) }
                AgentMark(kind: kind)
                if !signedOut {
                    Text(used.map { "\(Int(($0 * 100).rounded()))%" } ?? "–").monospacedDigit()
                        .foregroundStyle(used.map { $0 > 0.85 ? Color.red : $0 > 0.6 ? Color.orange : Color.primary } ?? Color.secondary)
                }
            }
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(help(signedOut: signedOut))
        .task(id: current) { if hub.label(kind, current) == nil { await hub.refresh(kind, current) } }
    }

    private func help(signedOut: Bool) -> String {
        let account = hub.label(kind, hub.activeAccount(kind)).flatMap { $0.isEmpty ? nil : $0 }
        var lines = [kind.name + (account.map { " · \($0)" } ?? "")]
        if signedOut { lines.append(String(localized: "Not signed in")) }
        lines += hub.currentLimits(kind).map { limit in
            "\(limit.name): \(Int((limit.used * 100).rounded()))% " + String(localized: "used") +
                (limit.resets.map { " · " + String(localized: "Resets \($0.formatted(date: .abbreviated, time: .shortened))") } ?? "")
        }
        if let context = noteID.flatMap({ hub.existingSession(kind, note: $0) })?.context {
            lines.append(String(localized: "\(context.used.formatted(.number.notation(.compactName))) of \(context.size.formatted(.number.notation(.compactName))) tokens used"))
        }
        if hub.currentLimits(kind).isEmpty, !signedOut { lines.append(String(localized: "Usage shows after the first chat with it.")) }
        return lines.joined(separator: "\n")
    }
}

/// Each AI's mark in its own colour, for the usage row and the model menu: Claude's burst, Codex's ◎, Gemini's spark.
struct AgentMark: View {
    let kind: AgentKind

    var body: some View {
        switch kind.id {
        case "claude": ClaudeBurst().fill(Color(red: 0.85, green: 0.47, blue: 0.34)).frame(width: 13, height: 13)
        case "codex": Image(systemName: "smallcircle.circle").fontWeight(.semibold).foregroundStyle(.primary)
        case "gemini": Image(systemName: "sparkle").foregroundStyle(LinearGradient(colors: [.blue, .purple, .pink], startPoint: .bottomLeading, endPoint: .topTrailing))
        default: Image(systemName: "sparkles")
        }
    }
}

/// Claude's mark: thick rounded rays of uneven length around a centre.
private struct ClaudeBurst: Shape {
    func path(in rect: CGRect) -> Path {
        let centre = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        let width = radius * 0.2
        let lengths: [CGFloat] = [1, 0.8, 0.95, 0.75, 1, 0.85, 0.9, 0.78, 1, 0.82, 0.93, 0.76]
        var rays = Path()
        for (index, length) in lengths.enumerated() {
            let angle = CGFloat(index) / CGFloat(lengths.count) * 2 * .pi - .pi / 2
            rays.move(to: centre)
            rays.addLine(to: CGPoint(x: centre.x + cos(angle) * (radius * length - width / 2), y: centre.y + sin(angle) * (radius * length - width / 2)))
        }
        return rays.strokedPath(StrokeStyle(lineWidth: width, lineCap: .round))
    }
}

/// Every turn of a note's chat, whichever AI answered, so another AI can pick the conversation up. Kept in the data
/// folder, readable only by this user; blocked messages never get here.
struct NoteChatLog {
    struct Turn: Codable {
        let agent: String
        let user: String
        let reply: String
    }

    let note: Int64

    private var url: URL {
        URL(fileURLWithPath: lapalDirectory).appendingPathComponent("agent-chats", isDirectory: true).appendingPathComponent("\(note).json")
    }

    func read() -> [Turn] {
        (try? JSONDecoder().decode([Turn].self, from: Data(contentsOf: url))) ?? []
    }

    /// shortcut: keeps the last 200 turns per note, which is plenty to hand over; keep more if a handover ever needs it.
    func append(_ turn: Turn) {
        let folder = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let turns = (read() + [turn]).suffix(200)
        guard let data = try? JSONEncoder().encode(Array(turns)) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
