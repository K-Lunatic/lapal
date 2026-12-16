import Foundation

var lapalDirectory: String { NSTemporaryDirectory() }

@main
@MainActor
struct SessionVaultCheck {
    static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? NSTemporaryDirectory(), isDirectory: true)
        let file = folder.appendingPathComponent("sessions.json")
        let service = "com.lapal.check.session-vault.\(UUID().uuidString)"
        let broker = KeychainBroker(service: service)
        defer {
            broker.remove()
            UserDefaults.standard.removeObject(forKey: "agentChats")
            UserDefaults.standard.removeObject(forKey: "agentSeenTurns")
            try? FileManager.default.removeItem(at: folder)
        }
        let vault = SessionVault(fileURL: file, broker: broker)
        let expected = SessionVaultState(chats: ["1/claude/default": "session-opaque-id"], seenTurns: ["1/claude/default": 3])
        guard vault.save(expected) == .encrypted else { throw NSError(domain: "SessionVaultCheck", code: 1) }
        let reopened = SessionVault(fileURL: file, broker: broker)
        guard reopened.load().chats == expected.chats, reopened.load().seenTurns == expected.seenTurns else {
            throw NSError(domain: "SessionVaultCheck", code: 2)
        }
        let raw = try Data(contentsOf: file)
        guard !String(decoding: raw, as: UTF8.self).contains("session-opaque-id") else {
            throw NSError(domain: "SessionVaultCheck", code: 3)
        }
        guard vault.setFallbackSimulation(true) == .legacyFallback,
              vault.save(expected) == .legacyFallback else {
            throw NSError(domain: "SessionVaultCheck", code: 4)
        }
        guard vault.setFallbackSimulation(false) == .encrypted,
              vault.load().chats == expected.chats else {
            throw NSError(domain: "SessionVaultCheck", code: 5)
        }
        print("session vault ok")
    }
}
