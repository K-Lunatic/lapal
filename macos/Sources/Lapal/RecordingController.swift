import AVFoundation
import Combine
import Foundation

struct RecordingMarker: Codable {
    let seconds: Double
    let note: String
}

struct TranscriptSegment: Codable, Identifiable {
    let id: UUID
    let start: Double
    let end: Double
    let text: String
    let engine: String
    let revision: Int

    init(id: UUID = UUID(), start: Double, end: Double, text: String,
         engine: String = "unknown", revision: Int = 1) {
        self.id = id
        self.start = start
        self.end = end
        self.text = text
        self.engine = engine
        self.revision = revision
    }

    private enum CodingKeys: String, CodingKey { case id, start, end, text, engine, revision }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        start = try values.decode(Double.self, forKey: .start)
        end = try values.decode(Double.self, forKey: .end)
        text = try values.decode(String.self, forKey: .text)
        engine = try values.decodeIfPresent(String.self, forKey: .engine) ?? "unknown"
        revision = try values.decodeIfPresent(Int.self, forKey: .revision) ?? 1
    }
}

struct RecordingSegment: Codable, Identifiable {
    let id: UUID
    let startedAt: Date
    let fileName: String
    var duration: Double
    var byteCount: Int64
    var state: String

}

struct RecordingInfo: Codable, Identifiable {
    let id: UUID
    let startedAt: Date
    var duration: Double
    var state: String
    var markers: [RecordingMarker]
    var segments: [RecordingSegment]
    var transcript: [TranscriptSegment]
    /// Note the recording was started from; its pages replay along with it.
    var noteID: Int64?
    /// Whether on-device speech recognition has read it, so a recording without speech isn't read again.
    var transcribed = false

    private enum CodingKeys: String, CodingKey { case id, startedAt, duration, state, markers, segments, transcript, noteID, transcribed }

    init(id: UUID, startedAt: Date, duration: Double, state: String,
         markers: [RecordingMarker], segments: [RecordingSegment] = [], transcript: [TranscriptSegment] = [], noteID: Int64? = nil) {
        self.id = id
        self.startedAt = startedAt
        self.duration = duration
        self.state = state
        self.markers = markers
        self.segments = segments
        self.transcript = transcript
        self.noteID = noteID
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        startedAt = try values.decode(Date.self, forKey: .startedAt)
        duration = try values.decode(Double.self, forKey: .duration)
        state = try values.decode(String.self, forKey: .state)
        markers = try values.decodeIfPresent([RecordingMarker].self, forKey: .markers) ?? []
        segments = try values.decodeIfPresent([RecordingSegment].self, forKey: .segments) ?? []
        transcript = try values.decodeIfPresent([TranscriptSegment].self, forKey: .transcript) ?? []
        noteID = try values.decodeIfPresent(Int64.self, forKey: .noteID)
        transcribed = try values.decodeIfPresent(Bool.self, forKey: .transcribed) ?? false
    }
}

@MainActor
final class RecordingController: NSObject, ObservableObject, AVAudioPlayerDelegate {
    /// Executes local MCP recording requests using this app's existing microphone and save path.
    /// Commands expire, so starting the app later cannot unexpectedly start a stale recording.
    func followAssistantCommands() async {
        struct Request: Decodable {
            let action: String
            let note_id: Int64?
            let note: String?
            let created_ms: Int64
        }
        let folder = URL(fileURLWithPath: lapalDirectory).appendingPathComponent("notes/mcp-recording-commands", isDirectory: true)
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(500))
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { continue }
            for name in names.sorted() where name.hasSuffix(".command") {
                let source = folder.appendingPathComponent(name)
                let claimed = folder.appendingPathComponent(String(name.dropLast(8)) + ".processing")
                guard (try? FileManager.default.moveItem(at: source, to: claimed)) != nil else { continue }
                let result = folder.appendingPathComponent(String(name.dropLast(8)) + ".result")
                guard let data = try? Data(contentsOf: claimed) else {
                    try? FileManager.default.removeItem(at: claimed)
                    continue
                }
                let request = try? JSONDecoder().decode(Request.self, from: data)
                var response: [String: Any] = ["ok": false]
                if let request, abs(Int64(Date().timeIntervalSince1970 * 1000) - request.created_ms) <= 30_000 {
                    switch request.action {
                    case "start":
                        if isRecording { response["error"] = "A recording is already active" }
                        else {
                            await start(noteID: request.note_id)
                            response = isRecording ? ["ok": true, "recording_id": info?.id.uuidString ?? ""] : ["ok": false, "error": status]
                        }
                    case "stop":
                        if isRecording { stop(); response = ["ok": true] }
                        else { response["error"] = "No recording is active" }
                    case "mark":
                        if isRecording, let note = request.note { mark(note); response = ["ok": true] }
                        else { response["error"] = "No recording is active" }
                    default: response["error"] = "Unknown recording action"
                    }
                } else { response["error"] = "Recording command expired or malformed" }
                if let bytes = try? JSONSerialization.data(withJSONObject: response) {
                    let partial = result.appendingPathExtension("partial")
                    if (try? bytes.write(to: partial)) != nil { try? FileManager.default.moveItem(at: partial, to: result) }
                }
                try? FileManager.default.removeItem(at: claimed)
            }
        }
    }
    @Published private(set) var isRecording = false
    @Published private(set) var elapsed = 0.0
    @Published private(set) var status = String(localized: "Ready to record")
    @Published private(set) var lastFile: URL?
    @Published private(set) var lowStorage = false
    @Published private(set) var sessions: [RecordingInfo] = []
    @Published private(set) var isPlaying = false
    @Published private(set) var playbackTime = 0.0
    @Published private(set) var playbackSessionID: UUID?
    @Published private(set) var timelineTime = 0.0

    private var recorder: AVAudioRecorder?
    private var timer: Timer?
    private var info: RecordingInfo?
    private var sessionFolder: URL?
    private var segmentIndex = 0
    private let segmentSeconds: TimeInterval = 5 * 60
    private let warningBytes: UInt64 = 256 * 1024 * 1024
    private var player: AVAudioPlayer?
    private var playbackTimer: Timer?
    private var playbackSession: RecordingInfo?
    private var playbackSegmentIndex = 0
    private var playbackCompleted = 0.0
    private var lastStorageCheck = -1

    /// Inside the data folder, so a copy of the app run on other data (LAPAL_DATA_DIR) never touches these.
    private var folder: URL {
        URL(fileURLWithPath: lapalDirectory).appendingPathComponent("recordings", isDirectory: true)
    }

    /// The app's recorder, for code that brings in audio from elsewhere (a lecture video put into a note).
    static weak var current: RecordingController?

    override init() {
        super.init()
        Self.current = self
        refreshSessions()
        timelineClock = { [weak self] in
            (Thread.isMainThread ? MainActor.assumeIsolated { self?.timelineNow() } : nil) ?? Date()
        }
    }

    func refreshSessions() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        recoverInterruptedSessions()
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        sessions = files
            .filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(RecordingInfo.self, from: Data(contentsOf: $0)) }
            .map(withLegacyFile)
            .filter { $0.state != "recording" && !$0.segments.isEmpty }
            .sorted { $0.startedAt > $1.startedAt }
    }

    func play(_ session: RecordingInfo) {
        stopPlayback()
        guard !session.segments.isEmpty else { return }
        playbackSession = session
        playbackSessionID = session.id
        playbackSegmentIndex = 0
        playbackCompleted = 0
        playbackTime = 0
        playNextSegment()
    }

    /// Recording currently open for replay (playing or paused).
    var replaySession: RecordingInfo? { playbackSession }

    /// Wall-clock moment being replayed.
    var replayMoment: Date? { playbackSession.map { $0.startedAt.addingTimeInterval(playbackTime) } }

    func sessions(noteID: Int64) -> [RecordingInfo] { sessions.filter { $0.noteID == noteID } }

    /// Moves playback to `seconds` into the open recording, across segment files, keeping play/pause state.
    /// Plays, from `lead` seconds before it, the recording that was running at clock time `seconds`: the one being
    /// replayed if it covers that moment, else one of this note's, else any. False if none was running then.
    @discardableResult
    func jump(toClock seconds: Double, noteID: Int64?, lead: Double = 2) -> Bool {
        let covers = { (session: RecordingInfo) in
            let offset = seconds - session.startedAt.timeIntervalSince1970
            return offset >= 0 && offset <= session.duration
        }
        let candidates = [replaySession].compactMap { $0 } + (noteID.map { sessions(noteID: $0) } ?? []) + sessions
        guard let session = candidates.first(where: covers) else {
            showStatus(String(localized: "No recording was running when that was written."))
            return false
        }
        if replaySession?.id != session.id { play(session) }
        seek(to: seconds - session.startedAt.timeIntervalSince1970 - lead)
        resume()
        return true
    }

    func seek(to seconds: Double) {
        guard let session = playbackSession, !session.segments.isEmpty else { return }
        let resume = isPlaying
        stopPlayback()
        let target = min(max(seconds, 0), session.duration)
        var completed = 0.0
        var index = 0
        while index < session.segments.count - 1, completed + session.segments[index].duration <= target {
            completed += session.segments[index].duration
            index += 1
        }
        playbackSegmentIndex = index
        playbackCompleted = completed
        playbackTime = target
        playNextSegment(offset: target - completed, autoplay: resume)
    }

    func pause() {
        player?.pause()
        playbackTimer?.invalidate()
        playbackTimer = nil
        isPlaying = false
    }

    func resume() {
        guard let session = playbackSession else { return }
        guard let player else { play(session); return }
        if player.play() {
            isPlaying = true
            startPlaybackTimer()
        }
    }

    /// Leaves replay: pages show everything again.
    func closeReplay() {
        stopPlayback()
        playbackSession = nil
        playbackSessionID = nil
        playbackTime = 0
    }

    /// Deletes a recording's audio and transcript for good. What was written during it stays (its times are clock
    /// times), it just can't be replayed with this audio any more.
    func delete(_ session: RecordingInfo) throws {
        if playbackSessionID == session.id { closeReplay() }
        let files = FileManager.default
        for url in [folder.appendingPathComponent(session.id.uuidString, isDirectory: true),
                    folder.appendingPathComponent(session.id.uuidString).appendingPathExtension("m4a"),
                    // Last, so a failure above leaves it listed rather than silently orphaning audio.
                    folder.appendingPathComponent(session.id.uuidString).appendingPathExtension("json")]
        where files.fileExists(atPath: url.path) {
            try files.removeItem(at: url)
        }
        refreshSessions()
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playbackTimer?.invalidate()
        playbackTimer = nil
        isPlaying = false
    }

    func importTranscript(from url: URL, for session: RecordingInfo) throws {
        let data = try Data(contentsOf: url)
        guard data.count <= 32 * 1024 * 1024 else {
            throw NSError(domain: "Lapal", code: 30, userInfo: [NSLocalizedDescriptionKey: "Transcript file is larger than 32 MiB"])
        }
        let segments = try JSONDecoder().decode([TranscriptSegment].self, from: data)
        var previousEnd = 0.0
        for segment in segments {
            guard segment.start >= 0, segment.end > segment.start,
                  segment.end <= session.duration + 1,
                  segment.start >= previousEnd,
                  !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  segment.text.count <= 20_000 else {
                throw NSError(domain: "Lapal", code: 31, userInfo: [NSLocalizedDescriptionKey: "Transcript timestamps or text are invalid"])
            }
            previousEnd = segment.end
        }
        try saveTranscript(segments, for: session.id, transcribed: session.transcribed)
        status = String(localized: "Imported \(segments.count) transcript segments")
    }

    /// Writes a transcript into the recording's saved description, read fresh so nothing else in it is lost.
    private func saveTranscript(_ segments: [TranscriptSegment], for id: UUID, transcribed: Bool) throws {
        let manifest = folder.appendingPathComponent(id.uuidString).appendingPathExtension("json")
        var updated = try JSONDecoder().decode(RecordingInfo.self, from: Data(contentsOf: manifest))
        updated.transcript = segments
        updated.transcribed = transcribed
        try JSONEncoder().encode(updated).write(to: manifest, options: .atomic)
        refreshSessions()
        if transcribed, let noteID = updated.noteID {
            StudyPreparation.shared.noteContentDidChange(noteID)
        }
    }

    /// Finished recordings speech recognition has not read yet; 0 when none or while it is not running.
    @Published private(set) var transcriptionsLeft = 0
    /// The visible queue/current item for the recordings footer and task popover.
    @Published private(set) var transcriptionQueue: [UUID] = []
    @Published private(set) var transcriptionCurrent: UUID?
    private var transcription: Task<Void, Never>?
    private var cohereProcess: Process?
    private var transcriptionRun = 0

    /// Adds a lecture's audio (from Turtleneck) as a finished recording of `noteID`, copied into the recordings folder,
    /// so it plays and searches like one made here; its transcript is made the usual way.
    func importLectureAudio(_ source: URL, noteID: Int64, startedAt: Date = Date()) throws {
        let id = UUID()
        let directory = folder.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = "segment-0000.m4a"
        try FileManager.default.copyItem(at: source, to: directory.appendingPathComponent(name))
        let duration = (try? AVAudioFile(forReading: source)).map { Double($0.length) / $0.fileFormat.sampleRate } ?? 0
        let bytes = (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int64) ?? 0
        let segment = RecordingSegment(id: UUID(), startedAt: startedAt, fileName: name, duration: duration, byteCount: bytes, state: "finished")
        let imported = RecordingInfo(id: id, startedAt: startedAt, duration: duration, state: "finished", markers: [], segments: [segment], noteID: noteID)
        try JSONEncoder().encode(imported).write(to: folder.appendingPathComponent(id.uuidString).appendingPathExtension("json"), options: .atomic)
        refreshSessions()
        transcribePending()
    }

    /// Reads the speech of finished recordings not read yet, newest first and one at a time, on this Mac only.
    /// It stops while recording so the microphone keeps priority; stopping a recording starts it again.
    func transcribePending() {
        guard transcription == nil, !isRecording else { return }
        guard #available(macOS 26, *) else { return }
        transcriptionRun += 1
        let run = transcriptionRun
        transcription = Task { [weak self] in
            await self?.transcribeEach()
            if self?.transcriptionRun == run { self?.transcription = nil }
        }
    }

    @available(macOS 26, *)
    private func transcribeEach() async {
        var failed: Set<UUID> = []
        // Lectures are in the language the Mac is set to.
        let locale = Locale(identifier: Locale.preferredLanguages.first ?? "ko-KR")
        while !Task.isCancelled, !isRecording {
            let pending = sessions.filter { !$0.transcribed && !failed.contains($0.id) }
            transcriptionsLeft = pending.count
            transcriptionQueue = pending.map(\.id)
            guard let session = pending.first else { break }
            transcriptionCurrent = session.id
            var offset = 0.0
            var files: [(url: URL, offset: Double)] = []
            for segment in session.segments {
                files.append((audioURL(session, segment), offset))
                offset += segment.duration
            }
            let sessionID = session.id
            do {
                let lines = try await transcribeSpeech(files, locale: locale) { [weak self] partial in
                    guard !partial.isEmpty else { return }
                    Task { @MainActor [weak self] in
                        guard let self, !Task.isCancelled else { return }
                        let segments = partial.map { TranscriptSegment(start: $0.start, end: $0.end, text: $0.text, engine: "apple-speech-partial") }
                        try? self.saveTranscript(segments, for: sessionID, transcribed: false)
                        self.refreshSessions()
                    }
                }
                guard !Task.isCancelled else { break }
                try saveTranscript(lines.map { TranscriptSegment(start: $0.start, end: $0.end, text: $0.text, engine: "apple-speech") },
                                   for: sessionID, transcribed: true)
            } catch {
                failed.insert(session.id)
                status = String(localized: "Transcription failed: \(error.localizedDescription)")
            }
        }
        transcriptionsLeft = 0
        transcriptionQueue = []
        transcriptionCurrent = nil
    }

    /// Runs the optional 2B model only on a finished recording; starting a new recording terminates it.
    func transcribeWithCohere(_ session: RecordingInfo) async {
        guard !isRecording, session.state != "recording", cohereProcess == nil, transcription == nil else { return }
        guard let script = Bundle.main.resourceURL?.appendingPathComponent("cohere_transcribe.py"),
              FileManager.default.fileExists(atPath: script.path) else {
            status = "Cohere runner is available in a packaged build."
            return
        }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("lapal-cohere-\(UUID().uuidString).json")
        let errors = output.appendingPathExtension("log")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        FileManager.default.createFile(atPath: errors.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: output); try? FileManager.default.removeItem(at: errors) }
        do {
            let handle = try FileHandle(forWritingTo: output)
            let errorHandle = try FileHandle(forWritingTo: errors)
            defer { try? handle.close(); try? errorHandle.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LAPAL_COHERE_PYTHON"] ?? "/usr/bin/python3")
            var arguments = [script.path, "ko"]
            var offset = 0.0
            for segment in session.segments {
                arguments += [audioURL(session, segment).path, "\(offset)"]
                offset += segment.duration
            }
            process.arguments = arguments
            process.standardOutput = handle
            process.standardError = errorHandle
            cohereProcess = process
            status = "Transcribing locally with Cohere…"
            let exitCode: Int32 = try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { child in continuation.resume(returning: child.terminationStatus) }
                do { try process.run() } catch { continuation.resume(throwing: error) }
            }
            cohereProcess = nil
            guard !isRecording else { return }
            guard exitCode == 0 else {
                let detail = (try? String(contentsOf: errors, encoding: .utf8))?.split(separator: "\n").last.map(String.init) ?? "Check Python dependencies and model."
                throw coreError("Cohere runner failed: \(detail)")
            }
            let lines = try JSONDecoder().decode([SpokenLine].self, from: Data(contentsOf: output))
            try saveTranscript(lines.map { TranscriptSegment(start: $0.start, end: $0.end, text: $0.text, engine: "cohere-transcribe-2.0") },
                               for: session.id, transcribed: true)
            status = "Cohere transcription saved."
        } catch {
            cohereProcess = nil
            status = "Cohere transcription failed: \(error.localizedDescription)"
        }
    }

    /// The transcript line being said `seconds` into the recording, if any.
    func line(in sessionID: UUID, at seconds: Double) -> TranscriptSegment? {
        sessions.first { $0.id == sessionID }?.transcript.last { $0.start <= seconds && seconds < $0.end + 1.5 }
    }

    private func audioURL(_ session: RecordingInfo, _ segment: RecordingSegment) -> URL {
        segment.state == "legacy"
            ? folder.appendingPathComponent(session.id.uuidString).appendingPathExtension("m4a")
            : folder.appendingPathComponent(session.id.uuidString, isDirectory: true).appendingPathComponent(segment.fileName)
    }

    func showStatus(_ message: String) {
        status = message
    }

    var playbackMarkers: [RecordingMarker] {
        playbackSession?.markers.filter { $0.seconds <= playbackTime } ?? []
    }

    private func playNextSegment(offset: Double = 0, autoplay: Bool = true) {
        guard let session = playbackSession, playbackSegmentIndex < session.segments.count else {
            stopPlayback()
            return
        }
        let segment = session.segments[playbackSegmentIndex]
        let url = audioURL(session, segment)
        do {
            let audio = try AVAudioPlayer(contentsOf: url)
            audio.delegate = self
            audio.prepareToPlay()
            audio.currentTime = max(0, offset)
            player = audio
            guard autoplay else { return }
            guard audio.play() else { throw NSError(domain: "Lapal", code: 20, userInfo: [NSLocalizedDescriptionKey: "Audio playback could not start"]) }
            isPlaying = true
            startPlaybackTimer()
        } catch {
            status = String(localized: "Playback failed: \(error.localizedDescription)")
            stopPlayback()
        }
    }

    private func startPlaybackTimer() {
        playbackTimer?.invalidate()
        playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updatePlaybackTime() }
        }
    }

    private func updatePlaybackTime() {
        playbackTime = playbackCompleted + (player?.currentTime ?? 0)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedDuration = player.duration
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.playbackCompleted += self.playbackSession?.segments[safe: self.playbackSegmentIndex]?.duration ?? finishedDuration
            self.playbackSegmentIndex += 1
            self.playNextSegment()
        }
    }

    /// The recording that input is timed against: the one being made, or the one open for replay, so writing
    /// during replay joins that recording at the playing point.
    var sessionID: UUID? { isRecording ? info?.id : playbackSession?.id }

    /// The moment input is stamped with: while recording or replaying, the recording's start plus the player's or
    /// recorder's own clock, so stamps line up with the audio exactly; otherwise now.
    func timelineNow() -> Date {
        if isRecording, let info { return info.startedAt.addingTimeInterval(now()) }
        if let playbackSession { return playbackSession.startedAt.addingTimeInterval(now()) }
        return Date()
    }

    /// Seconds into that recording, read at the moment of input rather than from the last timer tick.
    func now() -> Double {
        if !isRecording, playbackSession != nil { return playbackCompleted + (player?.currentTime ?? playbackTime - playbackCompleted) }
        let completed = info?.segments.dropLast().reduce(0) { $0 + $1.duration } ?? 0
        return completed + (recorder?.currentTime ?? 0)
    }

    func start(noteID: Int64? = nil) async {
        guard !isRecording else { return }
        cohereProcess?.terminate()
        transcription?.cancel()
        transcription = nil
        transcriptionsLeft = 0
        guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
            status = String(localized: "Use the packaged app to enable microphone recording")
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                status = String(localized: "Microphone access was not granted")
                return
            }
        default:
            status = String(localized: "Allow microphone access in System Settings")
            return
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            recoverInterruptedSessions()
            let available = try freeBytes()
            let id = UUID()
            let directory = folder.appendingPathComponent(id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            sessionFolder = directory
            segmentIndex = 0
            info = RecordingInfo(id: id, startedAt: Date(), duration: 0, state: "recording", markers: [], noteID: noteID)
            try saveInfo()
            try startSegment()
            isRecording = true
            elapsed = 0
            timelineTime = 0
            lastStorageCheck = -1
            lowStorage = available < warningBytes
            status = lowStorage ? String(localized: "Low storage: recording continues; close other work") : String(localized: "Recording locally · AAC 48 kb/s")
            // Input times come from now(); this timer only rotates segments and updates the clock, so the
            // views observing this controller redraw twice a second while recording instead of 20 times.
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
            // Live captions run beside the recorder, never in its way: if they fail, only captions are missing.
            if UserDefaults.standard.object(forKey: "liveCaptions") as? Bool ?? true {
                Task { [weak self] in
                    await LiveLecture.shared.start(clock: { self?.elapsed ?? 0 }) { line in
                        self?.mark("[\(line.cue?.label ?? "")] \(line.text)")
                    }
                }
            }
        } catch {
            recorder?.stop()
            recorder = nil
            isRecording = false
            status = error.localizedDescription
        }
    }

    func mark(_ note: String) {
        guard let recorder, recorder.isRecording, var info else { return }
        let completed = info.segments.dropLast().reduce(0) { $0 + $1.duration }
        info.markers.append(RecordingMarker(seconds: completed + recorder.currentTime, note: String(note.prefix(200))))
        self.info = info
        do { try saveInfo() } catch { status = String(localized: "Marker could not be saved: \(error.localizedDescription)") }
    }

    func stop(reason: String = String(localized: "Recording saved"), interrupted: Bool = false) {
        Task { await LiveLecture.shared.stop() }
        let segmentDuration = recorder?.currentTime
        recorder?.stop()
        self.recorder = nil
        timer?.invalidate()
        timer = nil
        isRecording = false
        lowStorage = false
        timelineTime = elapsed
        if let segmentDuration {
            finalizeCurrentSegment(duration: segmentDuration, state: interrupted ? "interrupted" : "finished")
            elapsed = info?.duration ?? segmentDuration
        }
        info?.state = interrupted ? "interrupted" : "finished"
        do {
            try saveInfo()
            status = reason
        } catch {
            status = String(localized: "Audio saved; metadata error: \(error.localizedDescription)")
        }
        refreshSessions()
        transcribePending()
    }

    private func tick() {
        guard let recorder else { return }
        if !recorder.isRecording {
            stop(reason: String(localized: "Recording stopped unexpectedly; check the audio file"), interrupted: true)
            return
        }
        let completed = info?.segments.dropLast().reduce(0) { $0 + $1.duration } ?? 0
        elapsed = completed + recorder.currentTime
        timelineTime = elapsed
        if recorder.currentTime >= segmentSeconds {
            do {
                try rotateSegment()
            } catch {
                stop(reason: String(localized: "Recording segment could not be rotated: \(error.localizedDescription)"), interrupted: true)
                return
            }
        }
        let elapsedSecond = Int(elapsed)
        if elapsedSecond != lastStorageCheck && elapsedSecond % 5 == 0 {
            lastStorageCheck = elapsedSecond
            updateCurrentSegment(duration: recorder.currentTime)
            do {
                let available = try freeBytes()
                lowStorage = available < warningBytes
                status = lowStorage
                    ? String(localized: "Low storage (\(available / 1_048_576) MB): recording continues; stop other work")
                    : String(localized: "Recording locally · AAC 48 kb/s")
            } catch {
                status = String(localized: "Storage check failed; recording continues")
            }
        }
    }

    private func freeBytes() throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: folder.path)
        return (attributes[.systemFreeSize] as? NSNumber)?.uint64Value ?? 0
    }

    private func saveInfo() throws {
        guard let info else { return }
        let url = folder.appendingPathComponent(info.id.uuidString).appendingPathExtension("json")
        try JSONEncoder().encode(info).write(to: url, options: .atomic)
    }

    private func audioSettings() -> [String: Any] {
        [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
        ]
    }

    private func startSegment() throws {
        guard let sessionFolder, var info else { throw NSError(domain: "Lapal", code: 2, userInfo: [NSLocalizedDescriptionKey: "Recording session is unavailable"]) }
        segmentIndex += 1
        let id = UUID()
        let fileName = String(format: "segment-%04d.m4a", segmentIndex)
        let url = sessionFolder.appendingPathComponent(fileName)
        let audio = try AVAudioRecorder(url: url, settings: audioSettings())
        guard audio.prepareToRecord(), audio.record() else {
            throw NSError(domain: "Lapal", code: 3, userInfo: [NSLocalizedDescriptionKey: "Audio input could not start"])
        }
        info.segments.append(RecordingSegment(id: id, startedAt: Date(), fileName: fileName, duration: 0, byteCount: 0, state: "recording"))
        self.info = info
        recorder = audio
        lastFile = url
        try saveInfo()
    }

    private func finalizeCurrentSegment(duration: Double, state: String) {
        guard var info, let sessionFolder, !info.segments.isEmpty else { return }
        let index = info.segments.count - 1
        let segment = info.segments[index]
        let url = sessionFolder.appendingPathComponent(segment.fileName)
        info.segments[index].duration = max(0, duration)
        info.segments[index].byteCount = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        info.segments[index].state = state
        info.duration = info.segments.reduce(0) { $0 + $1.duration }
        self.info = info
    }

    private func updateCurrentSegment(duration: Double) {
        guard var info, let sessionFolder, !info.segments.isEmpty else { return }
        let index = info.segments.count - 1
        let url = sessionFolder.appendingPathComponent(info.segments[index].fileName)
        info.segments[index].duration = max(0, duration)
        info.segments[index].byteCount = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        info.duration = info.segments.reduce(0) { $0 + $1.duration }
        self.info = info
        try? saveInfo()
    }

    private func rotateSegment() throws {
        guard let recorder else { return }
        let duration = recorder.currentTime
        recorder.stop()
        self.recorder = nil
        finalizeCurrentSegment(duration: duration, state: "finished")
        try saveInfo()
        try startSegment()
    }

    /// Recordings made before segmented recording are one file next to the manifest; play them as one segment.
    private func withLegacyFile(_ session: RecordingInfo) -> RecordingInfo {
        let file = folder.appendingPathComponent(session.id.uuidString).appendingPathExtension("m4a")
        guard session.segments.isEmpty, FileManager.default.fileExists(atPath: file.path) else { return session }
        var updated = session
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        updated.segments = [RecordingSegment(id: session.id, startedAt: session.startedAt, fileName: file.lastPathComponent,
                                             duration: session.duration, byteCount: size, state: "legacy")]
        return updated
    }

    private func recoverInterruptedSessions() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        for manifestURL in files where manifestURL.pathExtension == "json" {
            guard var saved = try? JSONDecoder().decode(RecordingInfo.self, from: Data(contentsOf: manifestURL)), saved.state == "recording" else { continue }
            let directory = folder.appendingPathComponent(saved.id.uuidString, isDirectory: true)
            var recoveredDuration = 0.0
            for index in saved.segments.indices {
                let url = directory.appendingPathComponent(saved.segments[index].fileName)
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                saved.segments[index].byteCount = size
                if saved.segments[index].state == "recording" {
                    saved.segments[index].state = size > 0 ? "recovered" : "discarded"
                }
                recoveredDuration += saved.segments[index].duration
            }
            saved.duration = recoveredDuration
            saved.state = "interrupted"
            try? JSONEncoder().encode(saved).write(to: manifestURL, options: .atomic)
        }
    }
}

private extension Array {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
