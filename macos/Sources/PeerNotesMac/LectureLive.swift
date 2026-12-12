@preconcurrency import AVFoundation
import Speech
import SwiftUI

/// A line heard live, seconds into the recording, with the cue it carries if any.
struct LiveLine: Identifiable {
    let id = UUID()
    let seconds: Double
    let text: String
    let cue: LectureCue?
}

/// Live captions while a lecture records: the microphone is heard a second time, apart from the recorder (which keeps
/// writing its files untouched), by Apple's on-device recognizer. Lines where the professor says something is on the
/// exam, stresses it, or gives an assignment are kept as highlights and as markers in the recording. Nothing leaves
/// the Mac. The saved transcript still comes from the recording afterwards, which is more accurate.
@MainActor final class LiveLecture: ObservableObject {
    static let shared = LiveLecture()
    @Published private(set) var lines: [LiveLine] = []
    @Published private(set) var hearing = ""
    @Published private(set) var running = false
    @Published private(set) var problem: String?
    private var stopper: (() async -> Void)?

    var highlights: [LiveLine] { lines.filter { $0.cue != nil } }

    /// Starts captions; `clock` gives seconds into the recording, `cued` is told of each highlight.
    func start(clock: @escaping @MainActor () -> Double, cued: @escaping @MainActor (LiveLine) -> Void) async {
        guard !running else { return }
        lines = []
        hearing = ""
        problem = nil
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            do {
                stopper = try await listen(clock: clock, cued: cued)
                running = true
            } catch {
                problem = error.localizedDescription
            }
            return
        }
        #endif
        problem = String(localized: "Live captions need macOS 26 or later.")
    }

    func stop() async {
        let stopper = stopper
        self.stopper = nil
        running = false
        hearing = ""
        await stopper?()
    }

    #if compiler(>=6.2)
    @available(macOS 26, *)
    private func listen(clock: @escaping @MainActor () -> Double, cued: @escaping @MainActor (LiveLine) -> Void) async throws -> () async -> Void {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ko-KR")) else {
            throw NSError(domain: "PeerNotes", code: 41, userInfo: [NSLocalizedDescriptionKey: String(localized: "Korean speech recognition is not available on this Mac.")])
        }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw NSError(domain: "PeerNotes", code: 42, userInfo: [NSLocalizedDescriptionKey: String(localized: "No audio format for speech recognition.")])
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (stream, feed) = AsyncStream<AnalyzerInput>.makeStream()
        try await analyzer.start(inputSequence: stream)

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let heard = input.outputFormat(forBus: 0)
        guard let converter = AVAudioConverter(from: heard, to: format) else {
            throw NSError(domain: "PeerNotes", code: 43, userInfo: [NSLocalizedDescriptionKey: String(localized: "No audio format for speech recognition.")])
        }
        let tap = Tap(converter: converter, format: format, feed: feed)
        input.installTap(onBus: 0, bufferSize: 4096, format: heard) { buffer, _ in tap.take(buffer) }
        try engine.start()

        let results = Task { @MainActor [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self else { return }
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    if result.isFinal {
                        self.hearing = ""
                        guard !text.isEmpty else { continue }
                        let line = LiveLine(seconds: clock(), text: text, cue: LectureCue.find(in: text))
                        self.lines.append(line)
                        if line.cue != nil { cued(line) }
                    } else {
                        self.hearing = text
                    }
                }
            } catch {
                self?.problem = error.localizedDescription
            }
        }
        return {
            input.removeTap(onBus: 0)
            engine.stop()
            feed.finish()
            try? await analyzer.finalizeAndFinishThroughEndOfInput()
            results.cancel()
        }
    }
    #endif
}

#if compiler(>=6.2)
/// The converter asks for input until told there is none; one buffer is given per call.
private final class Given: @unchecked Sendable { var done = false }

/// Converts microphone buffers to the recognizer's format on the audio thread.
@available(macOS 26, *)
private final class Tap: @unchecked Sendable {
    let converter: AVAudioConverter
    let format: AVAudioFormat
    let feed: AsyncStream<AnalyzerInput>.Continuation

    init(converter: AVAudioConverter, format: AVAudioFormat, feed: AsyncStream<AnalyzerInput>.Continuation) {
        self.converter = converter
        self.format = format
        self.feed = feed
    }

    func take(_ buffer: AVAudioPCMBuffer) {
        let ratio = format.sampleRate / buffer.format.sampleRate
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16) else { return }
        let given = Given()
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given.done { status.pointee = .noDataNow; return nil }
            given.done = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, out.frameLength > 0 { feed.yield(AnalyzerInput(buffer: out)) }
    }
}
#endif

extension LectureCue {
    var color: Color {
        switch self {
        case .exam: .red
        case .important: .orange
        case .assignment: .blue
        }
    }

    var label: String {
        switch self {
        case .exam: String(localized: "On the exam")
        case .important: String(localized: "Stressed")
        case .assignment: String(localized: "Assignment")
        }
    }
}

/// Beside the note while recording: highlights on top, then the lecture's flow in five-minute stretches.
struct LiveLecturePanel: View {
    let noteID: Int64
    @ObservedObject private var live = LiveLecture.shared
    @State private var writing = false
    @State private var wrote = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: live.running ? "captions.bubble.fill" : "captions.bubble").foregroundStyle(live.running ? .red : .secondary)
                Text("Live Captions").font(.headline)
                Spacer()
                if !live.highlights.isEmpty {
                    Button(wrote ? String(localized: "Written") : String(localized: "Write Highlights to Note")) {
                        Task { await writeHighlights() }
                    }
                    .disabled(writing || wrote)
                    .font(.caption)
                }
            }
            .padding(12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if let problem = live.problem {
                            Text(problem).font(.caption).foregroundStyle(.red)
                        }
                        if !live.highlights.isEmpty {
                            Text("HIGHLIGHTS").font(.caption2.weight(.black)).foregroundStyle(.secondary)
                            ForEach(live.highlights) { line in highlight(line) }
                            Divider()
                        }
                        Text("LECTURE FLOW").font(.caption2.weight(.black)).foregroundStyle(.secondary)
                        if live.lines.isEmpty && live.hearing.isEmpty {
                            Text(live.running ? String(localized: "Listening…") : String(localized: "Captions start with a recording."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(stretches, id: \.minute) { stretch in
                            Text("\(stretch.minute)–\(stretch.minute + 5) min").font(.caption.weight(.bold)).foregroundStyle(.tint)
                            ForEach(stretch.lines) { line in
                                Text(line.text)
                                    .font(.callout)
                                    .padding(.horizontal, line.cue == nil ? 0 : 6).padding(.vertical, line.cue == nil ? 0 : 3)
                                    .background(line.cue.map { $0.color.opacity(0.15) } ?? .clear, in: RoundedRectangle(cornerRadius: 5))
                                    .textSelection(.enabled)
                            }
                        }
                        if !live.hearing.isEmpty {
                            Text(live.hearing).font(.callout).foregroundStyle(.secondary).italic()
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(12)
                }
                .onChange(of: live.lines.count) { proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: live.hearing) { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
    }

    private func highlight(_ line: LiveLine) -> some View {
        let cue = line.cue ?? .important
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: cue.symbol).foregroundStyle(cue.color)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(cue.label) · \(clockText(line.seconds))").font(.caption2.weight(.bold)).foregroundStyle(cue.color)
                Text(line.text).font(.callout).textSelection(.enabled)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cue.color.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private var stretches: [(minute: Int, lines: [LiveLine])] {
        Dictionary(grouping: live.lines) { Int($0.seconds / 300) * 5 }
            .sorted { $0.key < $1.key }
            .map { (minute: $0.key, lines: $0.value) }
    }

    private func clockText(_ seconds: Double) -> String {
        String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }

    /// Adds the highlights to the end of the note, through the same path AI edits take, so the open note shows them.
    private func writeHighlights() async {
        writing = true
        defer { writing = false }
        var blocks: [[String: Any]] = [["text": String(localized: "Lecture highlights"), "kind": "heading2"]]
        blocks += live.highlights.map { ["text": "[\($0.cue?.label ?? "")] \(clockText($0.seconds)) \($0.text)", "kind": "bullet"] }
        if (try? await coreTool("add_blocks", ["note_id": noteID, "blocks": blocks])) != nil { wrote = true }
    }
}

/// Calls one of the core's MCP tools, as an AI would; edits show in the open note like an AI's.
func coreTool(_ name: String, _ arguments: [String: Any]) async throws -> String {
    let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]]
    let line = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self) + "\n"
    let output = try await core(["mcp"], stdin: line)
    guard let reply = output.split(separator: "\n").last.flatMap({ try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }),
          let result = reply["result"] as? [String: Any], result["isError"] as? Bool != true else {
        throw NSError(domain: "PeerNotes", code: 44, userInfo: [NSLocalizedDescriptionKey: output])
    }
    return output
}
