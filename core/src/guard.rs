//! The chat hook: every message to an AI in Twill, and every tool an AI wants to run, passes here first.
//! Secrets never reach an AI; TLS requests go straight to Turtleneck's runner (an AI tends to refuse them even when
//! they are allowed, and must not reach TLS any other way); everything else goes to the AI.

use serde_json::{json, Value};

/// What to do with a message the user typed: `block` (with a reason), `tls-files` (with words to search and where
/// the files go), `assignments`, `exams`, or `ai`.
pub fn route(text: &str) -> Value {
    if let Some(reason) = secret(text, false) {
        return json!({"action": "block", "reason": reason});
    }
    let lower = text.to_lowercase();
    let any = |words: &[&str]| words.iter().any(|w| lower.contains(w));
    let files = any(&["tls", "강의자료", "강의 자료", "수업자료", "수업 자료", "자료", "파일", "pdf", "ppt", "슬라이드"])
        && any(&["가져", "당겨", "받아", "붙여", "불러", "다운", "넣어"]);
    if files {
        let target = if any(&["새 노트", "새노트", "노트로 만들", "노트 만들"]) { "new" } else { "this" };
        return json!({"action": "tls-files", "query": query(&lower), "target": target});
    }
    if any(&["과제", "마감", "제출"]) && any(&["확인", "했", "여부", "뭐", "남", "언제", "목록", "있", "알려", "보여", "캘린더", "일정"]) {
        return json!({"action": "assignments"});
    }
    if !any(&["만들", "출제", "생성"]) && (any(&["시험지", "문제은행"]) || (lower.contains("시험") && any(&["열어", "보여", "목록", "불러"]))) {
        return json!({"action": "exams"});
    }
    json!({"action": "ai"})
}

/// Why a tool an AI wants to run must not run, if it must not: it carries a secret, or reaches TLS other than
/// through Turtleneck's runner scripts.
pub fn guard_tool(text: &str) -> Option<String> {
    if let Some(reason) = secret(text, true) {
        return Some(reason);
    }
    let lower = text.to_lowercase();
    let school = ["tls.kku.ac.kr", "/pluginfile.php", "/login/index.php", "/mod/ubfile/", "/mod/resource/", "moodlesession", "sesskey"];
    let runner = ["scripts/run_agent.py", "scripts/sync_tls.py", "scripts/academic_watch.py", "scripts/exam_web.py"];
    if school.iter().any(|s| lower.contains(s)) && !runner.iter().any(|r| lower.contains(r)) {
        return Some("TLS is reached only through Turtleneck's runner".into());
    }
    None
}

/// A password, cookie, session, token or key written out in `text`.
fn secret(text: &str, allow_recording_citations: bool) -> Option<String> {
    let lower = text.to_lowercase();
    if lower.contains("moodlesession") || lower.contains("sesskey=") {
        return Some("a TLS session value".into());
    }
    let words: Vec<&str> = text.split_whitespace().collect();
    for (index, word) in words.iter().enumerate() {
        let bare = word.trim_matches(|c: char| "\"'`,;()[]{}".contains(c));
        if bare.to_lowercase() == "bearer" && words.get(index + 1).is_some_and(|t| t.len() >= 16) {
            return Some("a bearer token".into());
        }
        if bare.starts_with("eyJ") && bare.len() >= 24 {
            return Some("a token".into());
        }
        let keyish = bare.chars().all(|c| c.is_ascii_alphanumeric() || "_-+/=.".contains(c));
        if bare.len() >= 32 && keyish && !bare.contains("://") && bare.chars().any(|c| c.is_ascii_digit())
            && bare.chars().any(|c| c.is_ascii_alphabetic()) && !bare.contains('/') {
            if allow_recording_citations && recording_citation(&words, index, bare) {
                continue;
            }
            return Some("what looks like a key or token".into());
        }
    }
    let labels = ["password", "passwd", "pwd", "비밀번호", "비번", "암호", "cookie", "쿠키", "token", "토큰", "api key", "apikey", "secret", "세션"];
    for label in labels {
        let mut from = 0;
        while let Some(found) = lower[from..].find(label) {
            let after = from + found + label.len();
            from = after;
            let rest = &lower[after..]; // the same string the label was found in, so byte offsets match
            let trimmed = rest.trim_start_matches(|c: char| c == ' ' || c == '\t');
            let (separated, value_start) = match trimmed.chars().next() {
                Some(':') | Some('=') => (true, &trimmed[1..]),
                _ => {
                    // Korean particles: 비밀번호는 abc123!
                    let particle = ["은 ", "는 ", "이 ", "가 ", "은", "는"].iter().find(|p| trimmed.starts_with(*p));
                    (false, particle.map(|p| &trimmed[p.len()..]).unwrap_or(trimmed))
                }
            };
            let value: String = value_start.trim_start().chars().take_while(|c| !c.is_whitespace()).collect();
            let value = value.trim_matches(|c: char| "\"'`,.;".contains(c));
            if value.is_empty() || value.chars().any(|c| ('가'..='힣').contains(&c)) {
                continue;
            }
            let mixed = value.chars().any(|c| c.is_ascii_digit() || (c.is_ascii_punctuation() && c != '-'));
            if (separated && value.chars().count() >= 4) || (mixed && value.chars().count() >= 6) {
                return Some(format!("a {} value", label_name(label)));
            }
        }
    }
    None
}

/// Study evidence contains the public recording reference emitted by the transcript exporter:
/// `녹음 <UUID> · <minutes>분`. Keep the broad key heuristic for other UUIDs and credential fields.
fn recording_citation(words: &[&str], index: usize, id: &str) -> bool {
    let fields = id.split('-').collect::<Vec<_>>();
    if fields.len() != 5 || !fields.iter().zip([8, 4, 4, 4, 12]).all(|(field, length)| {
        field.len() == length && field.bytes().all(|byte| byte.is_ascii_hexdigit())
    }) {
        return false;
    }
    let Some(previous) = index.checked_sub(1).and_then(|before| words.get(before)) else { return false };
    let label = previous.rsplit(['"', '\'', ':']).next();
    if label != Some("녹음") || words.get(index + 1) != Some(&"·") {
        return false;
    }
    words.get(index + 2).is_some_and(|word| {
        word.split_once('분').is_some_and(|(minute, _)| {
            !minute.is_empty() && minute.bytes().all(|byte| byte.is_ascii_digit())
        })
    })
}

fn label_name(label: &str) -> &'static str {
    match label {
        "cookie" | "쿠키" => "cookie",
        "token" | "토큰" => "token",
        "api key" | "apikey" | "secret" => "key",
        "세션" => "session",
        _ => "password",
    }
}

/// The words that name what to look for: the message without the request words and particles.
fn query(lower: &str) -> String {
    let drop = ["tls", "강의자료", "수업자료", "강의", "수업", "자료", "자료들", "파일", "파일들", "pdf", "ppt", "슬라이드", "가져와", "가져와줘",
        "가져다", "당겨와", "당겨와줘", "받아", "받아줘", "받아와", "붙여", "붙여줘", "불러와", "불러와줘", "다운", "넣어", "넣어줘", "줘", "주세요",
        "좀", "이", "그", "이번", "노트", "노트에", "노트로", "새", "여기", "여기에", "뒤에", "다", "모두", "전부", "에서", "해줘", "만들어줘", "거", "것"];
    lower.split(|c: char| c.is_whitespace() || ",.?!".contains(c))
        .map(|w| {
            let mut w = w.to_string();
            for particle in ["으로", "에서", "에", "의", "을", "를", "은", "는", "로", "도"] {
                if w.chars().count() > 2 && w.ends_with(particle) {
                    w.truncate(w.len() - particle.len());
                    break;
                }
            }
            w
        })
        .filter(|w| w.chars().count() >= 2 && !drop.contains(&w.as_str()))
        .collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn secrets_are_blocked_and_ordinary_words_are_not() {
        // A fake live key, put together here so secret scanners do not mistake the fixture for a real one.
        let key = format!("키는 sk_{}_51Habcdefghijklmnopqrstuvwxyz0123456789 야", "live");
        for text in ["내 TLS 비밀번호는 abc123! 이야", "password: hunter22", "Authorization: Bearer abcdefghijklmnop1234",
                     "쿠키=xyz98765", "MoodleSession=abc", key.as_str()] {
            assert_eq!(route(text)["action"], "block", "{text}");
        }
        for text in ["비밀번호 바꾸는 법 알려줘", "토큰 잔량 보여줘", "session continues tomorrow", "이 노트 요약해줘"] {
            assert_ne!(route(text)["action"], "block", "{text}");
        }
    }

    #[test]
    fn study_recording_citations_do_not_look_like_tool_credentials() {
        let id = "550e8400-e29b-41d4-a716-446655440000";
        let citation = format!("녹음 {id} · 3분");
        let output = json!({"content": [{"type": "text", "text": json!({"location": citation}).to_string()}]});
        assert_eq!(guard_tool(&output.to_string()), None);
        assert!(guard_tool(&format!("Authorization: Bearer {id}")).is_some());
        assert!(guard_tool(&format!("token: {id}")).is_some());
        assert!(guard_tool(&format!("녹음 {id} · 없음")).is_some());
        assert!(guard_tool(&format!("녹음 {id} · 3분 password: hunter22")).is_some());
        assert_eq!(route(&citation)["action"], "block");
    }

    #[test]
    fn tls_requests_go_to_turtleneck() {
        let files = route("자료구조 3주차 강의자료 이 노트에 붙여줘");
        assert_eq!(files["action"], "tls-files");
        assert_eq!(files["target"], "this");
        assert_eq!(files["query"], "자료구조 3주차");
        assert_eq!(route("TLS에서 운영체제 자료 가져와서 새 노트로 만들어줘")["target"], "new");
        assert_eq!(route("이번 주 과제 제출했는지 확인해줘")["action"], "assignments");
        assert_eq!(route("저장한 시험지 보여줘")["action"], "exams");
        assert_eq!(route("이 노트로 시험 만들어줘")["action"], "ai");
        assert_eq!(route("이 노트 핵심만 정리해줘")["action"], "ai");
    }

    #[test]
    fn tools_reach_tls_only_through_the_runner() {
        assert!(guard_tool("curl https://tls.kku.ac.kr/pluginfile.php/1/a.pdf").is_some());
        assert!(guard_tool("python3 scripts/sync_tls.py --resource-only --resource-id tls-resource-1 # tls.kku.ac.kr").is_none());
        assert!(guard_tool("ls ~/Documents").is_none());
    }
}
