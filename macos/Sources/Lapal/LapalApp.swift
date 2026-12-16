import AppKit
import CoreImage.CIFilterBuiltins
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

func coreURL() throws -> URL {
    if let path = ProcessInfo.processInfo.environment["LAPAL_CORE"], FileManager.default.isExecutableFile(atPath: path) {
        return URL(fileURLWithPath: path)
    }
    if let bundled = Bundle.main.resourceURL?.appendingPathComponent("lapal-core"),
       FileManager.default.isExecutableFile(atPath: bundled.path) {
        return bundled
    }
    throw NSError(domain: "Lapal", code: 1, userInfo: [NSLocalizedDescriptionKey: "Set LAPAL_CORE to the built Rust executable path."])
}

func runCore(_ dataDirectory: String, _ arguments: [String], input: Data? = nil) throws -> String {
    let process = Process()
    process.executableURL = try coreURL()
    process.arguments = [dataDirectory] + arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    let feed = input.map { _ in Pipe() }
    if let feed { process.standardInput = feed }
    try process.run()
    if let feed, let input {
        feed.fileHandleForWriting.write(input)
        try? feed.fileHandleForWriting.close()
    }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let text = String(data: data, encoding: .utf8) ?? ""
    if process.terminationStatus != 0 {
        throw NSError(domain: "Lapal", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: text])
    }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Keeps a helper from outliving the app that started it. A helper runs as the same app, so one left running
/// (its app force-quit) makes macOS hand the next launch's "open a window" to it, and Lapal opens with no window.
private nonisolated(unsafe) var parentWatch: DispatchSourceTimer?

private func exitWithParent() {
    let parent = getppid()
    let timer = DispatchSource.makeTimerSource(queue: .global())
    timer.schedule(deadline: .now() + 1, repeating: 1)
    timer.setEventHandler { if getppid() != parent { exit(3) } }
    timer.resume()
    parentWatch = timer
}

@main
enum Launch {
    static func main() {
        // Text recognition runs in a short-lived copy of the app (see `recognizeInHelper`).
        let arguments = CommandLine.arguments
        // Every helper mode (`--recognize`, `--pdf-pages`, `--page-ink-height`, `--hwpx-json`, exports…) runs
        // background-only: otherwise each copy flashes an icon in the Dock. The MCP server starts these while an
        // assistant reads or draws on pages, so a missed mode made the Dock jump throughout AI work.
        if arguments.dropFirst().first?.hasPrefix("--") == true {
            NSApplication.shared.setActivationPolicy(.prohibited)
        }
        if ["--recognize", "--locate"].contains(arguments.dropFirst().first) { exitWithParent() }
        // --recognize <PDF or image, or - for none> pdf|image [page] [handwriting JSON]
        if (4...6).contains(arguments.count), arguments[1] == "--recognize" {
            let page = arguments.count >= 5 ? Int(arguments[4]) ?? 0 : 0
            let ink = arguments.count == 6 ? (try? Data(contentsOf: URL(fileURLWithPath: arguments[5]))).flatMap { try? JSONDecoder().decode(InkDocument.self, from: $0) } : nil
            let file = arguments[2] == "-" ? nil : URL(fileURLWithPath: arguments[2])
            do {
                FileHandle.standardOutput.write(Data(try recognizedText(fileAt: file, pdf: arguments[3] == "pdf", page: page, ink: ink).utf8))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("Text recognition: \(error)\n".utf8))
                exit(2)
            }
        }
        // --locate <PDF or image, or -> pdf|image <page> <text> [handwriting JSON]: where the text is, as JSON
        if (6...7).contains(arguments.count), arguments[1] == "--locate" {
            let ink = arguments.count == 7 ? (try? Data(contentsOf: URL(fileURLWithPath: arguments[6]))).flatMap { try? JSONDecoder().decode(InkDocument.self, from: $0) } : nil
            let file = arguments[2] == "-" ? nil : URL(fileURLWithPath: arguments[2])
            let boxes = locate(arguments[5], fileAt: file, pdf: arguments[3] == "pdf", page: Int(arguments[4]) ?? 0, ink: ink)
            FileHandle.standardOutput.write((try? JSONEncoder().encode(boxes.map { [$0.minX, $0.minY, $0.width, $0.height] })) ?? Data())
            exit(0)
        }
        // --pdf-pages <file>: how many pages a PDF has (for the MCP server's import_file)
        if arguments.count == 3, arguments[1] == "--pdf-pages" {
            guard let document = PDFDocument(url: URL(fileURLWithPath: arguments[2])), !document.isLocked else { exit(1) }
            print(document.pageCount)
            exit(0)
        }
        // --page-ink-height <PDF or image> <extra rotation degrees>: width 1024 plus 400 units below the image.
        if arguments.count == 4, arguments[1] == "--page-ink-height", let extra = Int(arguments[3]) {
            let url = URL(fileURLWithPath: arguments[2])
            let size: NSSize
            let rotation: Int
            if let document = PDFDocument(url: url), let page = document.page(at: 0), !document.isLocked {
                size = page.bounds(for: .mediaBox).size
                rotation = page.rotation + extra
            } else if let image = NSImage(contentsOf: url) {
                size = image.size
                rotation = extra
            } else { exit(1) }
            guard size.width > 0, size.height > 0 else { exit(1) }
            let ratio = rotation % 180 == 0 ? size.height / size.width : size.width / size.height
            print(1024 * ratio + 400)
            exit(0)
        }
        if arguments.count == 3, arguments[1] == "--hwpx-json" {
            do {
                FileHandle.standardOutput.write(try JSONEncoder().encode(parseHWPX(URL(fileURLWithPath: arguments[2]))))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("HWPX import: \(error)\n".utf8))
                exit(2)
            }
        }
        // --export-pdf <note id> <file>: the note as one PDF, as "Export Note as PDF…" makes it
        if arguments.count == 4, arguments[1] == "--export-pdf", let note = Int64(arguments[2]) {
            NSApplication.shared.setActivationPolicy(.prohibited)
            Task { @MainActor in
                let library = NoteLibrary()
                await library.reload()
                await library.exportNotePDF(note, to: URL(fileURLWithPath: arguments[3]))
                print(library.status)
                exit(library.status.hasPrefix(String(localized: "Export failed")) ? 1 : 0)
            }
            RunLoop.main.run()
        }
        if arguments.count == 4, arguments[1] == "--export-html", let note = Int64(arguments[2]) {
            NSApplication.shared.setActivationPolicy(.prohibited)
            Task { @MainActor in
                let library = NoteLibrary()
                await library.reload()
                await library.exportNoteHTML(note, to: URL(fileURLWithPath: arguments[3]))
                print(library.status)
                exit(library.status.hasPrefix("HTML export failed") ? 1 : 0)
            }
            RunLoop.main.run()
        }
        // --import-notability <extraction folder> [data folder, for trying it out on a copy]
        if (3...4).contains(arguments.count), arguments[1] == "--import-notability" {
            do {
                print(try importNotability(from: URL(fileURLWithPath: arguments[2], isDirectory: true),
                                           dataDirectory: arguments.count == 4 ? arguments[3] : lapalDirectory))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("Import failed: \(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }
        // Folders and settings from before the Lapal name, then a staged restore, before anything opens the notes.
        LegacyMigration.run()
        BackupManager.finishPendingRestore()
        Task { @MainActor in MeshService.shared.startIfReady() }
        LapalApp.main()
    }
}

struct LapalApp: App {
    @StateObject private var recording = RecordingController()
    var body: some Scene {
        WindowGroup("Lapal") { RootView().environmentObject(recording).joinsWindowTabs().tint(.ink) }
            // ⌘N makes a note (RootView), not a second window.
            // ⌘P opens Quick Open (see RootView) rather than Print.
            .commands {
                CommandGroup(replacing: .newItem) {
                    Button("New Browser Tab") { BrowserHub.shared.open("", asTab: true) }.keyboardShortcut("t")
                    Button("New Browser Window") { BrowserHub.shared.open("", asTab: false) }.keyboardShortcut("n", modifiers: [.command, .option])
                }
                CommandGroup(replacing: .printItem) {}
                UpdateCommands()
                BackupCommands()
                GoCommands()
            }
        // A note on its own, as a window or a tab of another window.
        WindowGroup("Note", id: "note", for: Int64.self) { $note in
            if let note { NoteWindow(noteID: note).environmentObject(recording).tint(.ink) }
        }
        WindowGroup("Browser", id: "browser", for: BrowserStart.self) { $start in
            if let start {
                BrowserView(start: start).id(start.id).environmentObject(recording).tint(.ink)
            } else {
                ProgressView("Opening browser…")
                    .frame(minWidth: 560, minHeight: 420)
            }
        }
        Window("Lapal Updates", id: "update") { UpdateView().environmentObject(recording).tint(.ink) }
            .windowResizability(.contentSize)
        WindowGroup("Explanation", id: "reader", for: ReaderPage.self) { $page in
            if let page { ReaderWindow(page: page).tint(.ink) }
        }
        .defaultSize(width: 760, height: 820)
        Window("Backups", id: "backup") { BackupView().environmentObject(recording).tint(.ink) }
            .windowResizability(.contentSize)
        MenuBarExtra {
            MenuBarPanel().environmentObject(recording).tint(.ink)
        } label: {
            Image(nsImage: MenuBarIcon.image)
        }
        .menuBarExtraStyle(.window)
        Settings {
            TabView {
                AgentAccountsView().tabItem { Label("AI", systemImage: "person.crop.circle") }
                MeshSettingsView().tabItem { Label("Sharing", systemImage: "point.3.connected.trianglepath.dotted") }
                KeychainSettingsView().tabItem { Label("Keychain", systemImage: "key") }
            }
            .tint(.ink)
        }
    }
}

var lapalDirectory: String {
    if let target = ProcessInfo.processInfo.environment["LAPAL_DATA_DIR"], !target.isEmpty { return target }
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return base.appendingPathComponent("Lapal", isDirectory: true).path
}

/// Recordings, transcripts and device pairing. Notes live in `RootView`.
struct DevicesView: View {
    @EnvironmentObject private var recording: RecordingController
    @AppStorage("deviceAlias") private var name = Host.current().localizedName ?? "My Mac"
    @State private var listenAddress = "0.0.0.0:44881"
    @State private var invitationAddress = "127.0.0.1:44881"
    @State private var invitation = ""
    @State private var incomingInvitation = ""
    @State private var ownFingerprint = ""
    @State private var selectedPeer = ""
    @State private var peers: [Peer] = []
    @State private var discoveries = ""
    @State private var status = String(localized: "Ready for local work")
    @State private var server: Process?

    private var dataDirectory: String { lapalDirectory }

    private var incomingFingerprint: String? {
        let prefix = "lapal://pair/v1/"
        guard incomingInvitation.hasPrefix(prefix) else { return nil }
        let encoded = String(incomingInvitation.dropFirst(prefix.count))
        let padded = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let data = Data(base64Encoded: padded + String(repeating: "=", count: (4 - padded.count % 4) % 4)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["fingerprint"] as? String
    }

    var body: some View {
        Form {
            Section("Audio") {
                DisclosureGroup {
                    RecordingSection(recording: recording)
                } label: {
                    Label(recording.isRecording ? "Recording in progress" : recording.isPlaying ? "Playing recording" : "Lecture recordings",
                          systemImage: recording.isRecording ? "record.circle.fill" : "waveform")
                }
            }
            Section("Device sharing") {
                DisclosureGroup("This device") {
                TextField("Device name", text: $name)
                TextField("Listen on (IP:port)", text: $listenAddress)
                TextField("Address other devices can reach (IP:port)", text: $invitationAddress)
                if !ownFingerprint.isEmpty { Text("My fingerprint: \(ownFingerprint)").font(.caption).textSelection(.enabled) }
                HStack {
                    Button(server == nil ? "Start sharing" : "Stop sharing") { toggleServer() }
                        .disabled(recording.isRecording)
                    Button("Create invitation") { makeInvitation() }
                    Button("Find nearby devices") { findPeers() }.disabled(recording.isRecording)
                }
                if !discoveries.isEmpty { Text(discoveries).font(.caption).textSelection(.enabled) }
                if !invitation.isEmpty {
                    Text("Exchange invitations in both directions. Check the fingerprint in person before trusting a device.")
                        .font(.caption)
                    if let qr = qrImage(invitation) { Image(nsImage: qr).interpolation(.none).resizable().frame(width: 160, height: 160) }
                    Text(invitation).font(.caption).textSelection(.enabled)
                    Button("Copy invitation") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(invitation, forType: .string) }
                }
            }
                DisclosureGroup("Trusted devices") {
                TextField("Paste invitation URI", text: $incomingInvitation)
                if let fingerprint = incomingFingerprint {
                    Text("Check this fingerprint with the other device before pairing: \(fingerprint)")
                        .font(.caption).textSelection(.enabled)
                }
                Button("Pair device") { pairDevice() }
                Picker("Send to", selection: $selectedPeer) {
                    Text("Select a device").tag("")
                    ForEach(peers) { peer in Text("\(peer.name) · \(peer.fingerprint.prefix(12))").tag(peer.fingerprint) }
                }
                Button("Send file") { sendFile() }.disabled(selectedPeer.isEmpty || recording.isRecording)
            }
                Text(status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
        .onAppear { initialize() }
        .onChange(of: name) { _, _ in invitation = ""; status = String(localized: "Alias saved. Restart sharing to update nearby discovery.") }
        .onChange(of: recording.isRecording) { _, active in
            if active, let server { server.terminate(); self.server = nil; status = String(localized: "Sharing paused to protect recording") }
        }
        .onDisappear { server?.terminate() }
    }

    private func run(_ arguments: [String]) throws -> String {
        try runCore(dataDirectory, arguments)
    }

    private func initialize() {
        do { ownFingerprint = try run(["init"]); refreshPeers() } catch { status = error.localizedDescription }
    }

    private func refreshPeers() {
        do {
            peers = try JSONDecoder().decode([Peer].self, from: Data(run(["peers"]).utf8))
        } catch { status = error.localizedDescription }
    }

    private func makeInvitation() {
        do { invitation = try run(["offer", name, invitationAddress]); status = String(localized: "Invitation ready") }
        catch { status = error.localizedDescription }
    }

    private func pairDevice() {
        do {
            _ = try run(["pair", incomingInvitation])
            incomingInvitation = ""
            refreshPeers()
            status = String(localized: "Device paired")
        } catch { status = error.localizedDescription }
    }

    private func toggleServer() {
        if let server { server.terminate(); self.server = nil; status = String(localized: "Sharing stopped"); return }
        do {
            let process = Process()
            process.executableURL = try coreURL()
            process.arguments = [dataDirectory, "serve", listenAddress, "--alias", name]
            try process.run()
            server = process
            status = String(localized: "Sharing started at \(listenAddress)")
        } catch { status = error.localizedDescription }
    }

    private func findPeers() {
        status = String(localized: "Looking for nearby devices…")
        let directory = dataDirectory
        Task.detached {
            let result = (try? runCore(directory, ["discover"])) ?? "Discovery failed"
            await MainActor.run { discoveries = result.isEmpty ? String(localized: "No nearby devices found") : result; status = String(localized: "Discovery complete") }
        }
    }

    private func sendFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        status = String(localized: "Sending \(url.lastPathComponent)…")
        let peer = selectedPeer
        let directory = dataDirectory
        Task.detached {
            do {
                let digest = try runCore(directory, ["send", peer, url.path])
                await MainActor.run { status = String(localized: "Delivered and verified: \(String(digest.prefix(12)))") }
            } catch {
                await MainActor.run { status = error.localizedDescription }
            }
        }
    }

    private func qrImage(_ value: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        filter.correctionLevel = "L"
        guard let output = filter.outputImage,
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: 160, height: 160))
    }
}

struct Peer: Decodable, Identifiable {
    let name: String
    let fingerprint: String
    var id: String { fingerprint }
}
