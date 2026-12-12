import Foundation

// The shapes `turtleneck-feed` really returns (field types copied from a live run; values made up).
let sample = #"""
{"courses":[{"id":"tls-course-1","name":"자료구조 (8229)"}],
 "notices":[{"content":"안내","courseId":"tls-course-1","externalId":"1","id":"tls-notice-1","publishedAt":"2026-11-09 17:58:00+09:00","source":"tls","title":"공지"}],
 "lectures":[{"availableFrom":null,"availableUntil":"2026-10-01T14:00:00+09:00","completed":false,"courseId":"tls-course-1","durationSeconds":2820,"externalId":"2","id":"tls-lecture-2","source":"tls","title":"1주차","watchProgress":1.0,"watchedSeconds":28}],
 "files":[{"course":"자료구조 (8229)","courseId":"tls-course-1","extension":"pdf","fileName":"a.pdf","id":"tls-resource-3","localPath":"/x/a.pdf","status":"AVAILABLE","title":"a"}],
 "assignments":[{"course":"자료구조 (8229)","dueAt":"2026-09-08 14:50:00+09:00","id":"tls-assignment-4","status":"SUBMITTED","submittedAt":null,"title":"과제"}]}
"""#
let feed = try JSONDecoder().decode(TLSFeed.self, from: Data(sample.utf8))
precondition(feed.lectures.first?.completed == false && feed.lectures.first?.durationSeconds == 2820)
precondition(feed.notices.count == 1 && feed.files.count == 1 && feed.assignments.count == 1)
print("feed checks passed")

// Availability depends on the linked resource, independent of attendance.
func videoFeed(_ flag: String, status: String = "AVAILABLE", course: String = "tls-course-1") throws -> TLSFeed {
    let sample = """
    {"courses":[],"notices":[],"assignments":[],
    "lectures":[{"id":"lesson","courseId":"tls-course-1","title":"class","completed":false,
    "attendanceRequired":\(flag),"resourceId":"v"}],
    "files":[{"id":"v","courseId":"\(course)","title":"class","extension":"mp4","status":"\(status)"}]}
    """
    return try JSONDecoder().decode(TLSFeed.self, from: Data(sample.utf8))
}
for example in try [videoFeed("false",status:"PROHIBITED"),videoFeed("false",course:"other")] {
    precondition(example.video(for: example.lectures[0]) == nil)
}
for allowed in try [videoFeed("true"),videoFeed("null"),videoFeed("false")] {
    precondition(allowed.video(for: allowed.lectures[0])?.id == "v")
}
print("attendance and resource checks passed")
