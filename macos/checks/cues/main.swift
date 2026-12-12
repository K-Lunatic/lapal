// Self-check for lecture cue detection. Run: macos/checks/run.sh
// Lecture cues are found by phrase, exam first; ordinary talk carries none.
precondition(LectureCue.find(in: "이 부분은 시험에 나옵니다") == .exam)
precondition(LectureCue.find(in: "중요하고 시험 에 낼 거예요") == .exam)
precondition(LectureCue.find(in: "이건 꼭 기억하세요") == .important)
precondition(LectureCue.find(in: "과제는 금요일까지 제출하세요") == .assignment)
precondition(LectureCue.find(in: "자 그럼 다음 슬라이드로 넘어가죠") == nil)
