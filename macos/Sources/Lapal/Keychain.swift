import Foundation
import LocalAuthentication
import Security
import SwiftUI

/// Touch ID (or the Mac's login password when Touch ID is unavailable) before a change to saved
/// secrets or to which devices can reach this Mac. Viewing names needs no confirmation.
@MainActor func confirmOwner(_ reason: String) async -> Bool {
    await withCheckedContinuation { continuation in
        LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
            continuation.resume(returning: ok)
        }
    }
}

/// One Keychain item Lapal or Turtleneck made. Only attributes: listing never reads a secret,
/// so it never triggers Keychain's access dialog.
struct SavedSecret: Identifiable, Hashable {
    let service: String
    let account: String
    let modified: Date?
    var id: String { service + "\n" + account }

    var owner: String { service.hasPrefix("com.lapal") ? "Lapal" : "Turtleneck" }

    /// `university-agent/tls` or `university-agent/tls/<site>`: a school password Turtleneck forgets as a whole.
    var tlsSite: String? {
        if service == "university-agent/tls" { return "tls.kku.ac.kr" }
        if service.hasPrefix("university-agent/tls/") { return String(service.dropFirst("university-agent/tls/".count)) }
        return nil
    }

    var title: LocalizedStringKey {
        if tlsSite != nil { return "School account password" }
        if service.hasPrefix("university-agent/tls-session") { return "School sign-in session" }
        if service.contains("canvas") { return "Canvas token" }
        if service.contains("moodle-api") { return "Moodle API token" }
        if service.contains("everytime") { return "Everytime session" }
        if service == "university-agent/mesh-device" { return "This Mac's sharing key" }
        if service == "com.lapal.mac.session-vault" { return "Lapal conversation resume key" }
        return LocalizedStringKey(service)
    }

    /// What removing it costs, shown before the user confirms.
    var removalNote: LocalizedStringKey {
        if tlsSite != nil { return "Turtleneck forgets this account's password, session and saved marker. You sign in again to use it." }
        if service == "university-agent/mesh-device" { return "Sharing on this Mac stops. Set it up again and re-invite your devices." }
        if service == "com.lapal.mac.session-vault" { return "Agent chats start fresh instead of resuming. Nothing else is lost." }
        return "The app that saved it will ask you to sign in again."
    }
}

enum KeychainList {
    static let prefixes = ["university-agent", "com.lapal"]

    static func load() -> [SavedSecret] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { item -> SavedSecret? in
            guard let service = item[kSecAttrService as String] as? String,
                  prefixes.contains(where: service.hasPrefix) else { return nil }
            return SavedSecret(service: service, account: item[kSecAttrAccount as String] as? String ?? "",
                               modified: item[kSecAttrModificationDate as String] as? Date)
        }
        .sorted { ($0.owner, $0.service, $0.account) < ($1.owner, $1.service, $1.account) }
    }

    /// Items belong to whichever program saved them, so Lapal cannot delete Turtleneck's directly
    /// (errSecInvalidOwnerEdit). Apple's `security` tool can, without a dialog; only names go in its arguments.
    static func remove(_ secret: SavedSecret) async throws {
        if let site = secret.tlsSite {
            let request = try JSONSerialization.data(withJSONObject: ["site": site, "alias": secret.account])
            _ = try await core(["turtleneck-vault", "forget-tls"], stdin: String(decoding: request, as: UTF8.self))
            return
        }
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
            process.arguments = ["delete-generic-password", "-s", secret.service, "-a", secret.account]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus != 0 { throw coreError(String(localized: "Keychain did not remove the item.")) }
        }.value
        if secret.service == "university-agent/mesh-device" { await MainActor.run { MeshService.shared.forgetDevice() } }
    }
}

struct KeychainSettingsView: View {
    private struct Profile: Decodable, Identifiable {
        let site: String
        let alias: String
        let active: Bool
        var id: String { site + "/" + alias }
    }
    private struct Profiles: Decodable { let profiles: [Profile] }
    @State private var profiles: [Profile] = []
    @State private var switching = false
    @State private var secrets: [SavedSecret] = []
    @State private var removing: SavedSecret?
    @State private var adding = false
    @State private var problem: String?

    var body: some View {
        Form {
            if !profiles.isEmpty {
                Section("TLS 계정") {
                    ForEach(profiles) { profile in
                        HStack {
                            Text(profile.alias)
                            Spacer()
                            if profile.active {
                                Label("사용 중", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
                            } else {
                                Button("전환") { Task { await activate(profile) } }
                                    .disabled(switching)
                            }
                        }
                    }
                }
            }
            ForEach(["Turtleneck", "Lapal"], id: \.self) { owner in
                Section(owner) {
                    let mine = secrets.filter { $0.owner == owner }
                    if mine.isEmpty { Text("Nothing saved.").foregroundStyle(.secondary) }
                    ForEach(mine) { secret in row(secret) }
                    if owner == "Turtleneck" {
                        Button("Add school account…", systemImage: "plus") { adding = true }
                    }
                }
            }
            Section {
                Text("Only names and dates are shown here; passwords never leave Keychain. Lapal is re-signed on every build, so Keychain may ask once per new build before Lapal can read its own key. It never asks while Lapal is starting.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let problem { Text(problem).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
        }
        .formStyle(.grouped)
        .task { await reload() }
        .sheet(isPresented: $adding) { AddSchoolAccount { Task { await reload(changed: true) } } }
        .confirmationDialog("Remove from Keychain?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { secret in
            Button("Remove", role: .destructive) {
                Task {
                    guard await confirmOwner(String(localized: "remove a saved password or key")) else { return }
                    do { try await KeychainList.remove(secret); problem = nil } catch { problem = error.localizedDescription }
                    await reload(changed: secret.tlsSite != nil)
                }
            }
        } message: { secret in
            Text(secret.removalNote)
        }
    }

    private func activate(_ profile: Profile) async {
        switching = true
        defer { switching = false }
        guard await confirmOwner("TLS 계정 전환") else { return }
        do {
            let data = try JSONSerialization.data(withJSONObject: ["alias": profile.alias, "site": profile.site])
            _ = try await core(["turtleneck-vault", "activate-tls"], stdin: String(decoding: data, as: UTF8.self))
            problem = nil
            await reload(changed: true)
        } catch { problem = error.localizedDescription }
    }

    private func reload(changed: Bool = false) async {
        secrets = KeychainList.load()
        if changed { profiles = [] }
        async let update: Void = refreshFeed(changed)
        do {
            let raw = try await core(["turtleneck-vault", "list"], stdin: "{}")
            profiles = try JSONDecoder().decode(Profiles.self, from: Data(raw.utf8)).profiles.filter { $0.site == "tls.kku.ac.kr" }
        } catch { problem = error.localizedDescription }
        await update
    }

    private func refreshFeed(_ changed: Bool) async {
        if changed { await TLSStore.shared.accountChanged() }
    }

    private func row(_ secret: SavedSecret) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(secret.title)
                Text([secret.tlsSite, secret.account.isEmpty ? nil : secret.account].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                if let modified = secret.modified {
                    Text("Changed \(modified, style: .date)").font(.caption2).foregroundStyle(.tertiary)
                }
            }
            Spacer()
            Button("Remove…", role: .destructive) { removing = secret }.controlSize(.small)
        }
    }
}

/// The password goes to Turtleneck on stdin and straight into Keychain; it is never logged or kept here.
private struct AddSchoolAccount: View {
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var site = "tls.kku.ac.kr"
    @State private var alias = ""
    @State private var username = ""
    @State private var password = ""
    @State private var saving = false
    @State private var problem: String?

    var body: some View {
        Form {
            TextField("School site", text: $site)
            TextField("Name for this account", text: $alias, prompt: Text("e.g. Konkuk"))
            TextField("Username", text: $username).textContentType(.username)
            SecureField("Password", text: $password).textContentType(.password)
            Text("Turtleneck checks the sign-in the next time it syncs.").font(.caption).foregroundStyle(.secondary)
            if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || username.isEmpty || password.isEmpty)
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
    }

    private func save() async {
        saving = true
        defer { saving = false }
        guard await confirmOwner(String(localized: "save a school account to Keychain")) else { return }
        do {
            let request = try JSONSerialization.data(withJSONObject: ["site": site, "alias": alias, "username": username, "password": password])
            _ = try await core(["turtleneck-vault", "put-tls"], stdin: String(decoding: request, as: UTF8.self))
            password = ""
            saved()
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
