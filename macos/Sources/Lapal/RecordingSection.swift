import AppKit
import SwiftUI

struct RecordingSection: View {
    @ObservedObject var recording: RecordingController
    @EnvironmentObject private var library: NoteLibrary
    @State private var markerText = ""
    @State private var confirmingDelete: RecordingInfo?

    var body: some View {
        Section("Lecture recording") {
            HStack {
                Button(recording.isRecording ? "Stop recording" : "Start recording") {
                    if recording.isRecording { recording.stop() }
                    else { Task { await recording.start() } }
                }
                Text("\(Int(recording.elapsed)) s")
                Text(recording.status).font(.caption).lineLimit(1).minimumScaleFactor(0.7)
            }
            HStack {
                TextField("Emphasis or memo at this point", text: $markerText)
                Button("Mark time") {
                    recording.mark(markerText)
                    markerText = ""
                }.disabled(!recording.isRecording)
            }
            if let lastFile = recording.lastFile {
                Text(lastFile.path).font(.caption).textSelection(.enabled)
            }
            if !recording.sessions.isEmpty {
                Divider()
                Text("Saved recordings").font(.headline)
                ForEach(recording.sessions) { session in
                    HStack {
                        Text(session.startedAt, style: .date).font(.caption)
                        Text("· \(Int(session.duration)) s · \(session.segments.count) segments · \(session.transcript.count) transcript").font(.caption)
                        Spacer()
                        Button("Import transcript") {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = true
                            panel.canChooseDirectories = false
                            panel.allowedContentTypes = [.json]
                            guard panel.runModal() == .OK, let url = panel.url else { return }
                            do { try recording.importTranscript(from: url, for: session) }
                            catch { recording.showStatus(String(localized: "Transcript import failed: \(error.localizedDescription)")) }
                        }
                        Button("Save Transcript as a Note") { Task { await saveTranscript(session) } }
                            .disabled(session.transcript.isEmpty || session.noteID == nil)
                            .help("Keeps the transcript as its own note in the course's 강의 전사 folder, as material for preparation and exams.")
                        Button("Cohere Transcribe 2") { Task { await recording.transcribeWithCohere(session) } }
                            .disabled(recording.isRecording || session.state == "recording")
                        Button("Correct with AI", systemImage: "wand.and.stars") {
                            guard let note = session.noteID else { return }
                            let prompt = AgentPrompt.labeled(String(localized: "Correct transcript"), String(localized: "Read recording (session.id.uuidString)'s transcript. Check likely speech-recognition errors against the recording context and course notes, then call correct_transcript with only confident line index/text corrections. Preserve timestamps and do not rewrite correct lines."))
                            AgentHub.shared.pending[note] = prompt
                            library.selection = .note(note)
                            UserDefaults.standard.set(true, forKey: "showingAgent")
                        }
                            .disabled(session.transcript.isEmpty || session.noteID == nil)
                            .help("Have the selected AI review and stream confident transcript corrections")
                        Button(recording.isPlaying && recording.playbackSessionID == session.id ? "Stop" : "Play") {
                            if recording.isPlaying && recording.playbackSessionID == session.id { recording.stopPlayback() }
                            else { recording.play(session) }
                        }
                        Button("Delete", systemImage: "trash", role: .destructive) { confirmingDelete = session }
                            .labelStyle(.iconOnly)
                            .help("Delete this recording")
                    }
                }
                if recording.isPlaying {
                    let duration = recording.sessions.first(where: { $0.id == recording.playbackSessionID })?.duration ?? 1
                    ProgressView(value: recording.playbackTime, total: max(1, duration))
                    Text("Playback \(Int(recording.playbackTime)) s · \(recording.playbackMarkers.last?.note ?? "no marker yet")")
                        .font(.caption)
                        .textSelection(.enabled)
                }
            }
        }
        .deleteRecordingAlert($confirmingDelete)
    }

    /// The transcript as its own note (core `transcripts::save`), then opened.
    private func saveTranscript(_ session: RecordingInfo) async {
        struct Saved: Decodable { let note_id: Int64 }
        do {
            let saved = try JSONDecoder().decode(Saved.self, from: Data(try await core(["recording-transcript-note", session.id.uuidString]).utf8))
            Go.to("note:\(saved.note_id)")
        } catch {
            recording.showStatus(error.localizedDescription)
        }
    }

}
