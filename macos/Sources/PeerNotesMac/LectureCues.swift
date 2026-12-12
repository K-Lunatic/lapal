import Foundation

/// A moment in a lecture worth keeping, found by rules alone (no AI): the professor says it will be on the exam,
/// stresses it, or gives an assignment or deadline.
enum LectureCue: String, Codable, CaseIterable {
    case exam, important, assignment

    /// Phrases as Korean (and English) lecturers say them. Matched after removing spaces, so "시험 에 나와" matches too.
    private var phrases: [String] {
        switch self {
        case .exam:
            ["시험에나", "시험에낼", "시험에내", "시험문제", "시험에출제", "출제", "기출", "중간고사", "기말고사", "시험범위",
             "시험때", "시험에서", "시험에꼭", "ontheexam", "onthetest", "exam"]
        case .important:
            ["중요", "핵심", "반드시", "꼭기억", "꼭알아", "외워", "암기", "강조", "명심", "주의", "잊지마", "놓치지마",
             "잘봐", "잘들어", "포인트", "important", "remember", "keyinmind", "crucial"]
        case .assignment:
            ["과제", "숙제", "레포트", "리포트", "보고서", "제출", "마감", "까지내", "due", "assignment", "homework", "deadline"]
        }
    }

    var symbol: String {
        switch self {
        case .exam: "pencil.and.list.clipboard"
        case .important: "exclamationmark.circle.fill"
        case .assignment: "tray.and.arrow.up.fill"
        }
    }

    /// The strongest cue a spoken line carries, exam first: "중요하고 시험에 나와요" is an exam cue.
    static func find(in line: String) -> LectureCue? {
        let squeezed = line.lowercased().filter { !$0.isWhitespace }
        return allCases.first { cue in cue.phrases.contains { squeezed.contains($0) } }
    }
}
