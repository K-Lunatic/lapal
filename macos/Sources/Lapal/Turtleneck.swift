import AppKit
import SwiftUI

/// Turtleneck inside Lapal: the TLS course files it has, to make into notes or add to one, and every exam it has
/// saved. All of it goes through Turtleneck's own runner (see core/src/mcp/turtleneck.rs); Lapal never talks to
/// TLS itself, and Turtleneck downloads a file only after its own permission checks.
struct TurtleneckSheet: View {
    /// The note to add files to, when opened from one.
    let target: Int64?
    /// What to look for, and which tab, when the chat hook opens it.
    var initialSearch = ""
    var initialTab = 0
    @EnvironmentObject private var library: NoteLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var tab = 0
    @State private var status: TurtleneckStatus?
    @State private var materials: [TLSMaterial] = []
    @State private var loading = true
    @State private var problem: String?
    @State private var search = ""
    @State private var chosen = Set<String>()
    @State private var progress: String?
    @State private var updating = false
    @State private var confirmingUpdate = false
    @AppStorage("tlsNoteCourses") private var courseLinks = Data()
    @AppStorage("tlsNoteFiles") private var fileLinks = Data()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Picker("", selection: $tab) {
                Text("TLS Files").tag(0)
                Text("Exams").tag(1)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            if tab == 0 { files } else { ExamsList(noteID: nil) }
            HStack {
                if let progress { ProgressView().controlSize(.small); Text(progress).font(.callout).foregroundStyle(.secondary) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 680, height: 560)
        .task { await load() }
        .onAppear { search = initialSearch; tab = initialTab }
        .alert("Update Turtleneck to \(status?.remoteVersion ?? "")?", isPresented: $confirmingUpdate) {
            Button("Update") { Task { await update(apply: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Turtleneck's own updater installs the new release. Lapal uses it right away if it still keeps Lapal's contract.")
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "graduationcap.fill").font(.title).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text("Turtleneck").font(.title2.bold())
                statusLine.font(.caption)
            }
            Spacer()
            if let status, status.installed {
                if status.bundled == true {
                    Text("Included with Lapal").font(.caption).foregroundStyle(.secondary)
                        .help("This Turtleneck came with Lapal and updates with it. Install Turtleneck separately to update it on its own.")
                } else if status.updateAvailable == true {
                    Button("Update to \(status.remoteVersion ?? "")") { confirmingUpdate = true }.disabled(updating)
                }
                Button { Task { await update(apply: false) } } label: {
                    if updating { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.triangle.2.circlepath") }
                }
                .buttonStyle(.borderless).disabled(updating).help("Check for a new Turtleneck")
            }
        }
    }

    @ViewBuilder private var statusLine: some View {
        if let status {
            if !status.installed {
                Text("Turtleneck is not installed on this Mac.").foregroundStyle(.orange)
            } else if !status.ok {
                Text("Turtleneck \(status.version ?? "") no longer has what Lapal uses: \(status.missing.joined(separator: ", "))")
                    .foregroundStyle(.red).textSelection(.enabled)
            } else {
                Text("Turtleneck \(status.version ?? "") · contract \(status.contract) OK").foregroundStyle(.secondary)
                    + (status.newerThanTested == true ? Text(" · newer than tested (\(status.testedWith))") : Text("")).foregroundStyle(.secondary)
            }
        } else {
            Text("Checking Turtleneck…").foregroundStyle(.secondary)
        }
    }

    // MARK: Files

    private var files: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let target, let course = linkedCourse(target) {
                let fresh = materials.filter { $0.courseId == course && $0.status != "PROHIBITED" && !linkedFiles(target).contains($0.id) }
                if !fresh.isEmpty {
                    HStack {
                        Image(systemName: "sparkles").foregroundStyle(.tint)
                        Text("\(fresh.count) files from \(fresh[0].course) aren't in this note yet")
                        Spacer()
                        Button("Add All") { Task { await bring(fresh, into: target) } }.disabled(progress != nil)
                    }
                    .padding(10)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            TextField("Search courses and files", text: $search).textFieldStyle(.roundedBorder)
            if let problem {
                Text(problem).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if loading {
                HStack { ProgressView().controlSize(.small); Text("Reading Turtleneck's TLS files…").foregroundStyle(.secondary) }
            }
            List(selection: $chosen) {
                ForEach(courses, id: \.self) { course in
                    Section(course) {
                        ForEach(shown.filter { $0.course == course }) { item in
                            row(item).tag(item.id)
                        }
                    }
                }
            }
            .frame(minHeight: 260)
            HStack {
                Text(chosen.isEmpty ? String(localized: "Select files (⌘-click for several)") : String(localized: "\(chosen.count) selected"))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Make a New Note") { Task { await bring(picked, into: nil) } }
                    .disabled(picked.isEmpty || progress != nil)
                if let target {
                    Button("Add to the End of This Note") { Task { await bring(picked, into: target) } }
                        .buttonStyle(.borderedProminent)
                        .disabled(picked.isEmpty || progress != nil)
                }
            }
        }
    }

    private func row(_ item: TLSMaterial) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon(item.extension)).frame(width: 22).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).lineLimit(1)
                Text(item.fileName ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if item.status == "PROHIBITED" {
                Text("Download not allowed").font(.caption).foregroundStyle(.red)
                TLSAccess(item: .file(.init(id: item.id, courseId: item.courseId, title: item.title, extension: item.extension, status: item.status, localPath: nil)), receive: { file in
                    let approved = TLSMaterial(id: item.id, courseId: item.courseId, course: item.course, title: item.title, fileName: item.fileName, extension: file.extension, status: file.status, localPath: file.localPath)
                    Task { await bring([approved], into: target) }
                }) { Text("Approved import…") }.buttonStyle(.borderless).disabled(progress != nil)
            } else if item.status == "APPROVED_COPY" {
                Text("Restricted · approved copy").font(.caption).foregroundStyle(.orange)
            } else if item.localPath == nil {
                Label("Downloads when added", systemImage: "icloud.and.arrow.down").font(.caption).foregroundStyle(.secondary)
            }
            if let target, linkedFiles(target).contains(item.id) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Already in this note")
            }
        }
    }

    private var shown: [TLSMaterial] {
        // Every word must match somewhere (course, title or file name), so "자료구조 3주차" finds week 3 of that course.
        let words = search.lowercased().split(whereSeparator: \.isWhitespace)
        return materials.filter { item in
            let text = "\(item.course) \(item.title) \(item.fileName ?? "")".lowercased()
            return words.allSatisfy { text.contains($0) }
        }
    }

    private var courses: [String] { Array(Set(shown.map(\.course))).sorted() }

    private var picked: [TLSMaterial] { materials.filter { chosen.contains($0.id) && $0.status != "PROHIBITED" } }

    private func icon(_ ext: String) -> String {
        switch ext {
        case "pdf": "doc.richtext"
        case "ppt", "pptx", "odp": "rectangle.on.rectangle"
        case "png", "jpg", "jpeg": "photo"
        case "xlsx": "tablecells"
        default: "doc.text"
        }
    }

    // MARK: Actions

    private func load() async {
        defer { loading = false }
        status = try? JSONDecoder().decode(TurtleneckStatus.self, from: Data(await core(["turtleneck-status"]).utf8))
        do {
            materials = try JSONDecoder().decode(TLSMaterials.self, from: Data(await core(["turtleneck-materials"]).utf8)).materials
                .sorted { ($0.course, $0.title) < ($1.course, $1.title) }
            if materials.isEmpty { problem = String(localized: "Turtleneck has no TLS files yet. Connect TLS in Turtleneck first.") }
        } catch {
            problem = error.localizedDescription
        }
    }

    private func update(apply: Bool) async {
        updating = true
        defer { updating = false }
        do {
            status = try JSONDecoder().decode(TurtleneckStatus.self, from: Data(await core(["turtleneck-update", apply ? "apply" : "check"]).utf8))
            if let message = status?.message, !message.isEmpty { library.status = message }
        } catch {
            library.status = error.localizedDescription
        }
    }

    /// Adds the files' pages to `note`, or to a new note named after them, downloading through Turtleneck when needed.
    /// The note remembers the course, so next time its new files can be added in one go.
    private func bring(_ items: [TLSMaterial], into note: Int64?) async {
        guard !items.isEmpty else { return }
        var destination = note
        if destination == nil {
            let title = items.count == 1 ? items[0].title : items[0].course
            guard let made = try? await core(["note-new", title]), let id = Int64(made.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                problem = String(localized: "Note could not be created.")
                return
            }
            destination = id
        }
        guard let destination else { return }
        defer { progress = nil }
        for (index, item) in items.enumerated() {
            progress = String(localized: "Adding \(index + 1) of \(items.count): \(item.title)")
            var path = item.localPath
            if path == nil {
                struct Fetched: Decodable { let path: String }
                do {
                    path = try JSONDecoder().decode(Fetched.self, from: Data(await core(["turtleneck-fetch", item.id]).utf8)).path
                } catch {
                    problem = String(localized: "\(item.title): \(error.localizedDescription)")
                    continue
                }
            }
            guard let path else { continue }
            let url = URL(fileURLWithPath: path)
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard await library.importFile(into: destination, from: url) else { problem = library.status; continue }
            link(destination, course: item.courseId, file: item.id)
        }
        await library.reload()
        chosen = []
        await load()
        if note == nil {
            library.selection = .note(destination)
            dismiss()
        }
    }

    private func linkedCourse(_ note: Int64) -> String? {
        (try? JSONDecoder().decode([String: String].self, from: courseLinks))?["\(note)"]
    }

    private func linkedFiles(_ note: Int64) -> Set<String> {
        Set((try? JSONDecoder().decode([String: [String]].self, from: fileLinks))?["\(note)"] ?? [])
    }

    private func link(_ note: Int64, course: String, file: String) {
        var courses = (try? JSONDecoder().decode([String: String].self, from: courseLinks)) ?? [:]
        courses["\(note)"] = course
        courseLinks = (try? JSONEncoder().encode(courses)) ?? courseLinks
        var files = (try? JSONDecoder().decode([String: [String]].self, from: fileLinks)) ?? [:]
        files["\(note)", default: []].append(file)
        fileLinks = (try? JSONEncoder().encode(files)) ?? fileLinks
    }
}

private struct TLSMaterials: Decodable { let materials: [TLSMaterial] }

private struct TLSMaterial: Decodable, Identifiable {
    let id: String
    let courseId: String
    let course: String
    let title: String
    let fileName: String?
    let `extension`: String
    let status: String?
    let localPath: String?
}

private struct TurtleneckStatus: Decodable {
    let installed: Bool
    let version: String?
    let contract: Int
    let testedWith: String
    let ok: Bool
    let missing: [String]
    let newerThanTested: Bool?
    let remoteVersion: String?
    let updateAvailable: Bool?
    let bundled: Bool?
    let message: String?
}
