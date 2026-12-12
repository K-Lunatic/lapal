import Foundation

/// What `turtleneck-feed` returns: this term's notices, files, lecture videos and assignments, from Turtleneck's records.
struct TLSFeed: Decodable {
    struct Course: Decodable, Hashable { let id: String; let name: String }
    struct Notice: Decodable { let id: String; let courseId: String?; let title: String; let content: String?; let publishedAt: String? }
    struct Lecture: Decodable {
        let id: String
        let courseId: String
        let title: String
        let durationSeconds: Double?
        let availableUntil: String?
        /// Percent watched, 0–100.
        let watchProgress: Double?
        let completed: Bool?
        let attendanceRequired: Bool?
        let resourceId: String?
    }
    struct File: Decodable { let id: String; let courseId: String; let title: String; let `extension`: String; let status: String?; let localPath: String?
        var isVideo: Bool { ["mp4", "webm"].contains(self.extension.lowercased()) }
        /// The file itself is on this Mac (not only listed on TLS): opening it needs no download.
        var isLocal: Bool { localPath.map { FileManager.default.fileExists(atPath: $0) } ?? false }
    }

    func video(for lecture: Lecture) -> File? {
        guard let id = lecture.resourceId else { return nil }
        return files.first { $0.id == id && $0.courseId == lecture.courseId && $0.status != "PROHIBITED" && $0.isVideo }
    }
    struct Task: Decodable { let id: String; let course: String; let title: String; let dueAt: String?; let status: String? }

    let courses: [Course]
    let notices: [Notice]
    let lectures: [Lecture]
    let files: [File]
    let assignments: [Task]
}

