import SwiftUI
import UniformTypeIdentifiers

/// This confirmation records the student's acknowledgement. TLS still decides
/// whether the resource can be downloaded. Never use a restricted cached path.
struct TLSAccess<Label: View>: View {
    let item: TLSItem
    let receive: (TLSFeed.File) -> Void
    @ViewBuilder let label: () -> Label
    @State private var showing = false
    @State private var agreed = false
    @State private var instructor = ""
    @State private var statement = ""
    @State private var loading = false
    @State private var problem: String?
    @State private var picking = false

    private var isLecture: Bool { if case .lecture = item { return true }; return false }

    var body: some View {
        Button { agreed = false; (instructor, statement) = TLSApproval.saved(item.reference.courseID); problem = nil; showing = true } label: { label() }
            .sheet(isPresented: $showing) {
                VStack(alignment: .leading, spacing: 14) {
                    Text(item.title).font(.headline).lineLimit(3)
                    if isLecture {
                        Text("Select a video supplied separately for study. This does not play the TLS lecture or change attendance.")
                    } else {
                        warning()
                        TextField("Instructor who authorized the download", text: $instructor)
                        TextField("Describe the permission you received for this file", text: $statement, axis: .vertical)
                            .lineLimit(2...4)
                    }
                    Toggle("I have the copyright holder’s permission and accept responsibility for downloading and using this material.", isOn: $agreed)
                        .fixedSize(horizontal: false, vertical: true).disabled(loading)
                    if let problem { Text(problem).foregroundStyle(.red).font(.caption) }
                    HStack {
                        Button("Cancel") { showing = false }.disabled(loading)
                        Spacer()
                        if loading { ProgressView().controlSize(.small) }
                        Button("Choose approved copy…") { picking = true }.disabled(!agreed || loading)
                        if !isLecture {
                            Button("Download approved file") { Task { await recheck() } }
                                .buttonStyle(.borderedProminent).disabled(!agreed || loading || instructor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || statement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
                .padding(20).frame(width: 460)
                .interactiveDismissDisabled(loading)
                .fileImporter(isPresented: $picking, allowedContentTypes: isLecture ? [.mpeg4Movie, UTType(filenameExtension: "webm") ?? .movie] : [.pdf, .image, .mpeg4Movie] + ["ppt", "pptx", "doc", "docx", "xlsx", "odp", "hwpx", "webm"].compactMap { UTType(filenameExtension: $0) }) { result in
                    if case .success(let url) = result { accept(url, local: true) }
                }
            }
    }

    private func warning() -> some View {
        Text("TLS marks this file as download prohibited. Only download with permission. If TLS still blocks it, choose a copy provided by the copyright holder.")
            .fixedSize(horizontal: false, vertical: true)
    }

    private func record(_ method: String) { TLSApproval.record(item.reference, method) }

    private func accept(_ url: URL, local: Bool) {
        guard agreed else { return }
        if local { record("local") }
        showing = false
        receive(TLSFeed.File(id: item.reference.id, courseId: item.reference.courseID, title: item.title,
                             extension: url.pathExtension.lowercased(), status: local ? "LOCAL_COPY" : "DOWNLOADED", localPath: url.path))
    }

    private func recheck() async {
        guard agreed, !loading, case .file(let file) = item else { return }
        loading = true
        defer { loading = false }
        do {
            let saved = try await TLSApproval.download(file, instructor: instructor, statement: statement)
            showing = false
            receive(saved)
        } catch {
            problem = String(localized: "TLS did not provide the file. Check access or choose an approved copy.")
        }
        await TLSStore.shared.load(again: true)
    }
}

/// The approval steps shared by one file and many: the student's statement is sent to Turtleneck one file at a time
/// (its single-file permission), and the wording is remembered per course so the same approval can be reused.
enum TLSApproval {
    static func saved(_ course: String) -> (String, String) {
        let words = UserDefaults.standard.stringArray(forKey: "tlsApproval.\(peerNotesDirectory).\(course)") ?? []
        return words.count == 2 ? (words[0], words[1]) : ("", "")
    }

    static func record(_ ref: TLSItemReference, _ method: String) {
        UserDefaults.standard.set(["confirmedAt": Date(), "method": method, "version": 1] as [String: Any],
                                  forKey: "tlsPermission.\(peerNotesDirectory).\(ref.courseID).\(ref.id).\(method)")
    }

    private struct Fetched: Decodable { let path: String }

    /// One approved download; the returned file points at Turtleneck's saved copy.
    static func download(_ file: TLSFeed.File, instructor: String, statement: String) async throws -> TLSFeed.File {
        let instructor = instructor.trimmingCharacters(in: .whitespacesAndNewlines)
        let statement = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        record(TLSItem.file(file).reference, "download")
        let consent: [String: Any] = ["courseId": file.courseId, "title": file.title, "confirmed": true,
                                      "instructor": instructor, "statement": statement]
        let data = try JSONSerialization.data(withJSONObject: consent)
        let result = try await core(["turtleneck-approved-file", file.id], stdin: String(decoding: data, as: UTF8.self))
        let path = try JSONDecoder().decode(Fetched.self, from: Data(result.utf8)).path
        UserDefaults.standard.set([instructor, statement], forKey: "tlsApproval.\(peerNotesDirectory).\(file.courseId)")
        return TLSFeed.File(id: file.id, courseId: file.courseId, title: file.title, extension: URL(fileURLWithPath: path).pathExtension.lowercased(),
                            status: "DOWNLOADED", localPath: path)
    }
}

/// Download-prohibited files found in a multi-file download: one statement, confirmed once, sent for each file.
struct TLSBatchApproval: View {
    let files: [TLSFeed.File]
    let ready: Int
    /// nil: cancelled; otherwise the approved files (empty when the restricted ones are skipped) and what TLS refused.
    let done: ([TLSFeed.File]?, [String]) -> Void
    @State private var instructor = ""
    @State private var statement = ""
    @State private var agreed = false
    @State private var working: String?
    @State private var failed: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(files.count) selected files are marked download prohibited").font(.headline)
            if ready > 0 { Text("\(ready) other files can be downloaded without approval.").foregroundStyle(.secondary) }
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(files, id: \.id) { file in Label(file.title, systemImage: "lock.fill").lineLimit(1) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 120)
            Text("TLS marks this file as download prohibited. Only download with permission. If TLS still blocks it, choose a copy provided by the copyright holder.")
                .fixedSize(horizontal: false, vertical: true)
            TextField("Instructor who authorized the download", text: $instructor)
            TextField("Describe the permission you received for these files", text: $statement, axis: .vertical).lineLimit(2...4)
            Toggle("I have the copyright holder’s permission for every file listed and accept responsibility for downloading and using this material.", isOn: $agreed)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(failed, id: \.self) { Text($0).font(.caption).foregroundStyle(.red) }
            HStack {
                Button("Cancel") { done(nil, []) }
                Spacer()
                if let working { ProgressView().controlSize(.small); Text(working).font(.caption) }
                Button(ready > 0 ? "Skip restricted files" : "Skip") { done([], []) }
                Button("Approve and download \(files.count)") { Task { await approve() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!agreed || working != nil || instructor.trimmingCharacters(in: .whitespaces).isEmpty || statement.trimmingCharacters(in: .whitespaces).isEmpty)
            }.disabled(working != nil)
        }
        .padding(20).frame(width: 480)
        .interactiveDismissDisabled(working != nil)
        .onAppear { if let course = files.first?.courseId { (instructor, statement) = TLSApproval.saved(course) } }
    }

    private func approve() async {
        var approved: [TLSFeed.File] = []
        failed = []
        for (i, file) in files.enumerated() {
            working = "\(i + 1)/\(files.count)"
            do { approved.append(try await TLSApproval.download(file, instructor: instructor, statement: statement)) }
            catch { failed.append(String(localized: "TLS did not provide \(file.title).")) }
        }
        working = nil
        await TLSStore.shared.load(again: true)
        done(approved, failed)
    }
}
