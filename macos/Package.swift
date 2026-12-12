// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Lapal",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Lapal", targets: ["Lapal"])],
    targets: [.executableTarget(name: "Lapal")]
)
