import CryptoKit
import Foundation
import Security

/// The small amount of state Lapal needs to resume an agent conversation.
///
/// This deliberately contains identifiers, not credentials. Agent CLIs keep their
/// own login material; Lapal keeps only the conversation handle and the number of
/// turns already shown in the UI.
struct SessionVaultState: Codable, Equatable {
    var chats: [String: String] = [:]
    var seenTurns: [String: Int] = [:]
    var updatedAt = Date()
}

enum SessionVaultStatus: Equatable {
    case encrypted
    case legacyFallback
    /// The key exists but Keychain wants the user to allow this build to read it.
    case needsPermission

    var label: String {
        switch self {
        case .encrypted: return "encrypted"
        case .legacyFallback: return "legacy fallback"
        case .needsPermission: return "needs permission"
        }
    }
}

/// One Keychain access point for the app's encrypted session store.
///
/// The broker stores only a randomly generated 256-bit wrapping key. The session
/// file itself is AES-GCM encrypted in the app support directory. Nothing in the
/// file is a password, cookie, API token or provider credential.
struct KeychainBroker {
    let service: String
    let account: String

    init(service: String = "com.lapal.mac.session-vault", account: String = "default") {
        self.service = service
        self.account = account
    }

    /// `interactive: false` never shows Keychain's "allow access" dialog. Each Lapal build is signed
    /// ad hoc, so Keychain sees a new app and would ask again; at launch that dialog blocked the
    /// main thread and froze the app. Only an explicit user action passes `interactive: true`.
    func loadOrCreateKey(interactive: Bool = false) throws -> SymmetricKey {
        if interactive { return try loadOrCreate() }
        return try Self.withoutPrompt { try loadOrCreate() }
    }

    /// SecKeychainSetUserInteractionAllowed is deprecated, but it is the only switch that also
    /// covers the login keychain's per-app access dialog (LAContext and kSecUseAuthenticationUI do not).
    private static let promptLock = NSLock()
    private static func withoutPrompt<T>(_ body: () throws -> T) rethrows -> T {
        promptLock.lock()
        defer { promptLock.unlock() }
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(true) }
        return try body()
    }

    private func loadOrCreate() throws -> SymmetricKey {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, data.count == 32 {
            return SymmetricKey(data: data)
        }
        guard status == errSecItemNotFound else { throw SessionVaultError.keychain(status) }

        let generated = SymmetricKey(size: .bits256)
        let data = generated.withUnsafeBytes { Data($0) }
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            // The app only resumes chats while the user is logged in and unlocked.
            // This also prevents the key from moving to another Mac via iCloud Keychain.
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess || addStatus == errSecDuplicateItem else {
            throw SessionVaultError.keychain(addStatus)
        }
        if addStatus == errSecDuplicateItem {
            return try loadOrCreate()
        }
        return SymmetricKey(data: data)
    }

    func remove() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        _ = SecItemDelete(query as CFDictionary)
    }
}

enum SessionVaultError: Error, Equatable {
    case keychain(OSStatus)
    case corrupt

    /// Keychain refused only because it wanted to ask the user.
    var needsPermission: Bool {
        if case .keychain(let status) = self { return status == errSecAuthFailed || status == errSecInteractionNotAllowed }
        return false
    }
}

/// AES-GCM encrypted session metadata with a Keychain-held wrapping key.
@MainActor final class SessionVault {
    static let shared = SessionVault()

    private struct Envelope: Codable {
        let version: Int
        let combined: Data
    }

    private let fileURL: URL
    private let broker: KeychainBroker
    private(set) var status: SessionVaultStatus = .encrypted
    private var cached: SessionVaultState?
    /// Read once per launch, so saves never touch Keychain again.
    private var key: SymmetricKey?
    /// In-app switch used to verify the degraded path without deleting the
    /// user's Keychain item or touching the encrypted file. It is intentionally
    /// not persisted and is reset on relaunch.
    private(set) var isFallbackSimulationEnabled = false

    init(fileURL: URL? = nil, broker: KeychainBroker = KeychainBroker()) {
        self.fileURL = fileURL ?? URL(fileURLWithPath: lapalDirectory)
            .appendingPathComponent("session-vault", isDirectory: true)
            .appendingPathComponent("sessions.json")
        self.broker = broker
    }

    func load(interactive: Bool = false) -> SessionVaultState {
        if let cached { return cached }
        let legacy = legacyState()
        do {
            let state: SessionVaultState
            if FileManager.default.fileExists(atPath: fileURL.path) {
                state = try decrypt(interactive: interactive)
            } else {
                state = legacy ?? SessionVaultState()
                try persist(state, interactive: interactive)
                removeLegacyState()
            }
            cached = state
            status = isFallbackSimulationEnabled ? .legacyFallback : .encrypted
            return state
        } catch {
            // Session identifiers are not credentials. Keep the app usable when
            // Keychain is temporarily locked or an old build left a bad envelope;
            // never write new secrets to this fallback.
            status = (error as? SessionVaultError)?.needsPermission == true ? .needsPermission : .legacyFallback
            let state = legacy ?? SessionVaultState()
            cached = state
            return state
        }
    }

    /// Re-read the encrypted store after a Keychain availability change. This is the one
    /// user-initiated path allowed to show Keychain's access dialog.
    /// Keeping this explicit avoids a window-wide refresh or a chat restart.
    @discardableResult
    func reload() -> SessionVaultStatus {
        cached = nil
        let next = loadAndReturnStatus(interactive: true)
        if next == .encrypted { removeLegacyState() }
        return next
    }

    /// Exercise the same in-memory fallback used when Keychain returns
    /// `errSecInteractionNotAllowed` (for example while the login session is
    /// locked). The encrypted file and Keychain item are left untouched.
    @discardableResult
    func setFallbackSimulation(_ enabled: Bool) -> SessionVaultStatus {
        isFallbackSimulationEnabled = enabled
        if enabled {
            if cached == nil { cached = load() }
            status = .legacyFallback
            return status
        }
        return reload()
    }

    @discardableResult
    func save(_ state: SessionVaultState) -> SessionVaultStatus {
        var next = state
        next.updatedAt = Date()
        if isFallbackSimulationEnabled {
            status = .legacyFallback
            cached = next
            saveLegacyState(next)
            return status
        }
        do {
            try persist(next)
            removeLegacyState()
            cached = next
            status = .encrypted
        } catch {
            status = (error as? SessionVaultError)?.needsPermission == true ? .needsPermission : .legacyFallback
            cached = next
            saveLegacyState(next)
        }
        return status
    }

    private func loadAndReturnStatus(interactive: Bool = false) -> SessionVaultStatus {
        _ = load(interactive: interactive)
        if isFallbackSimulationEnabled { status = .legacyFallback }
        return status
    }

    private func currentKey(interactive: Bool) throws -> SymmetricKey {
        if let key { return key }
        let loaded = try broker.loadOrCreateKey(interactive: interactive)
        key = loaded
        return loaded
    }

    private func decrypt(interactive: Bool = false) throws -> SessionVaultState {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(contentsOf: fileURL)),
              envelope.version == 1 else { throw SessionVaultError.corrupt }
        let box = try AES.GCM.SealedBox(combined: envelope.combined)
        let data = try AES.GCM.open(box, using: currentKey(interactive: interactive))
        guard let state = try? JSONDecoder().decode(SessionVaultState.self, from: data) else {
            throw SessionVaultError.corrupt
        }
        return state
    }

    private func persist(_ state: SessionVaultState, interactive: Bool = false) throws {
        let data = try JSONEncoder().encode(state)
        let sealed = try AES.GCM.seal(data, using: currentKey(interactive: interactive))
        guard let combined = sealed.combined else { throw SessionVaultError.corrupt }
        let envelope = try JSONEncoder().encode(Envelope(version: 1, combined: combined))
        let folder = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let temporary = folder.appendingPathComponent(".sessions-\(UUID().uuidString).tmp")
        try envelope.write(to: temporary, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: fileURL)
        }
    }

    private func legacyState() -> SessionVaultState? {
        let defaults = UserDefaults.standard
        let chats = (defaults.dictionary(forKey: "agentChats") ?? [:]).compactMapValues { $0 as? String }
        let seen = (defaults.dictionary(forKey: "agentSeenTurns") ?? [:]).compactMapValues {
            ($0 as? NSNumber).map { $0.intValue } ?? ($0 as? Int)
        }
        guard !chats.isEmpty || !seen.isEmpty else { return nil }
        return SessionVaultState(chats: chats, seenTurns: seen)
    }

    private func removeLegacyState() {
        UserDefaults.standard.removeObject(forKey: "agentChats")
        UserDefaults.standard.removeObject(forKey: "agentSeenTurns")
    }

    private func saveLegacyState(_ state: SessionVaultState) {
        // Only opaque conversation IDs and counters reach this path. Credentials
        // never use UserDefaults, even when the Keychain is locked.
        UserDefaults.standard.set(state.chats, forKey: "agentChats")
        UserDefaults.standard.set(state.seenTurns, forKey: "agentSeenTurns")
    }
}
