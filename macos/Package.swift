// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PeerNotesMac",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "PeerNotesMac", targets: ["PeerNotesMac"])],
    targets: [.executableTarget(name: "PeerNotesMac")]
)
