import AVFoundation
import Speech

/// One stretch of recognized speech, in seconds from the start of the recording.
struct SpokenLine: Equatable, Codable {
    var start: Double
    var end: Double
    var text: String
}

// SpeechTranscriber is in the macOS 26 SDK (Swift 6.2); older SDKs build the app without transcription.
#if compiler(>=6.2)

/// Reads the speech in a recording's audio files (played one after another, `offset` seconds into the recording)
/// with Apple's on-device recognizer. Nothing leaves the Mac. Lines are split at sentence ends, and before they run
/// past `longest` seconds, so a line found by search plays from close to where it was said.
@available(macOS 26, *)
func transcribeSpeech(_ files: [(url: URL, offset: Double)], locale: Locale, longest: Double = 15,
                      onPartial: @escaping @Sendable ([SpokenLine]) -> Void = { _ in }) async throws -> [SpokenLine] {
    guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
        throw NSError(domain: "Lapal", code: 40, userInfo: [NSLocalizedDescriptionKey: "Speech recognition does not support \(locale.identifier)"])
    }
    var lines: [SpokenLine] = []
    for (url, offset) in files {
        let transcriber = SpeechTranscriber(locale: supported, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [.audioTimeRange])
        // Downloads the language model the first time; nothing to do once it is installed.
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collector = Task {
            var found: [SpokenLine] = []
            for try await result in transcriber.results {
                let incoming = splitLines(result.text, offset: offset, longest: longest)
                for line in incoming {
                    if let index = found.lastIndex(where: { abs($0.start - line.start) < 0.75 }) { found[index] = line }
                    else { found.append(line) }
                }
                onPartial(found)
            }
            return found
        }
        let audio = try AVAudioFile(forReading: url)
        if let last = try await analyzer.analyzeSequence(from: audio) {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        lines += try await collector.value
    }
    return lines
}

/// Splits one recognized result into lines using the time range the recognizer gives each word.
@available(macOS 26, *)
private func splitLines(_ text: AttributedString, offset: Double, longest: Double) -> [SpokenLine] {
    var lines: [SpokenLine] = []
    var current: SpokenLine?
    for run in text.runs {
        let piece = String(text[run.range].characters)
        guard let range = run.audioTimeRange, range.start.isNumeric else {
            current?.text += piece
            continue
        }
        let start = offset + range.start.seconds, end = offset + range.end.seconds
        if var line = current, end - line.start > longest, !line.text.trimmingCharacters(in: .whitespaces).isEmpty {
            line.text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append(line)
            current = nil
        }
        var line = current ?? SpokenLine(start: start, end: end, text: "")
        line.text += piece
        line.end = max(line.end, end)
        current = line
        if let last = piece.trimmingCharacters(in: .whitespaces).last, ".?!。".contains(last), var line = current {
            line.text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append(line)
            current = nil
        }
    }
    if var line = current {
        line.text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !line.text.isEmpty { lines.append(line) }
    }
    return lines.filter { !$0.text.isEmpty && $0.end > $0.start }
}
#else
@available(macOS 26, *)
func transcribeSpeech(_ files: [(url: URL, offset: Double)], locale: Locale, longest: Double = 15,
                      onPartial: @escaping @Sendable ([SpokenLine]) -> Void = { _ in }) async throws -> [SpokenLine] { [] }
#endif
