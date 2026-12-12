// Signs Twill releases so installed copies accept only updates made here.
//   swift macos/release/sign-update.swift keygen            makes the private key (once), prints the public key
//   swift macos/release/sign-update.swift pubkey            prints the public key
//   swift macos/release/sign-update.swift feed <dmg> <url> <version> <build> [notes]   prints update.json
// The private key stays in ~/.peer-notes/release-key (mode 600) and never goes into the repository.
import CryptoKit
import Foundation

let keyFile = ProcessInfo.processInfo.environment["PEER_NOTES_RELEASE_KEY"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".peer-notes/release-key")

func privateKey() throws -> Curve25519.Signing.PrivateKey {
    let text = try String(contentsOf: keyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    guard let raw = Data(base64Encoded: text) else { throw NSError(domain: "sign", code: 1, userInfo: [NSLocalizedDescriptionKey: "bad key file"]) }
    return try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "keygen":
    if FileManager.default.fileExists(atPath: keyFile.path) { fail("A release key already exists at \(keyFile.path); not replacing it.") }
    try FileManager.default.createDirectory(at: keyFile.deletingLastPathComponent(), withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let key = Curve25519.Signing.PrivateKey()
    FileManager.default.createFile(atPath: keyFile.path, contents: Data(key.rawRepresentation.base64EncodedString().utf8),
                                   attributes: [.posixPermissions: 0o600])
    print(key.publicKey.rawRepresentation.base64EncodedString())
case "pubkey":
    print(try privateKey().publicKey.rawRepresentation.base64EncodedString())
case "feed" where args.count == 5 || args.count == 6:
    let data = try Data(contentsOf: URL(fileURLWithPath: args[1]), options: .mappedIfSafe)
    guard let build = Int(args[4]) else { fail("build must be a number") }
    guard args[2].hasPrefix("https://") else { fail("the download url must be https") }
    let digest = Data(SHA256.hash(data: data))
    let signature = try privateKey().signature(for: digest)
    var feed: [String: Any] = ["version": args[3], "build": build, "url": args[2], "size": data.count,
                               "sha256": digest.map { String(format: "%02x", $0) }.joined(),
                               "signature": signature.base64EncodedString()]
    if args.count == 6 { feed["notes"] = args[5] }
    let json = try JSONSerialization.data(withJSONObject: feed, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: json, as: UTF8.self))
default:
    fail("usage: keygen | pubkey | feed <dmg> <https url> <version> <build> [notes]")
}
