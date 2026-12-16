//! The app's calendar: Turtleneck's assignments, and events the user or an AI adds (a notice's exam date, a meeting).
//! Kept in `calendar.json` in the data folder, readable only by this user. An assignment can be marked as handled
//! when TLS shows it wrongly (one teammate submits for the team, a submission TLS does not show).

use super::{deadlines::{self, Day}, now_ms, string, turtleneck};
use anyhow::{bail, Result};
use serde_json::{json, Map, Value};
use std::{fs, path::Path};

pub(crate) fn tools() -> Vec<Value> {
    vec![
        json!({"name": "list_calendar", "description": "The user's calendar: Turtleneck's TLS assignments (with submission status, and handled: true when the user marked one done) and events added by the user or an AI, sorted by date.",
            "inputSchema": {"type": "object", "properties": {}}}),
        json!({"name": "add_calendar_event", "description": "Adds an event to the user's calendar, such as an exam date, a deadline or a meeting found in a TLS notice or a note. Say where it came from in detail.",
            "inputSchema": {"type": "object", "properties": {
                "title": {"type": "string"},
                "date": {"type": "string", "description": "YYYY-MM-DD, the first day"},
                "end_date": {"type": "string", "description": "YYYY-MM-DD, the last day of an event spanning several days (an exam period); omit for one day"},
                "time": {"type": "string", "description": "HH:MM (24h), or omit for all day"},
                "detail": {"type": "string", "description": "What it is and where it came from"}
            }, "required": ["title", "date"]}}),
        json!({"name": "remove_calendar_event", "description": "Removes an event added with add_calendar_event (not a TLS assignment).",
            "inputSchema": {"type": "object", "properties": {"id": {"type": "string"}}, "required": ["id"]}}),
        json!({"name": "mark_assignment_handled", "description": "Marks a TLS assignment as handled, only when the user says so (a teammate submitted, TLS shows it wrongly), or clears the mark.",
            "inputSchema": {"type": "object", "properties": {
                "id": {"type": "string", "description": "Assignment id from list_calendar"},
                "handled": {"type": "boolean"},
                "reason": {"type": "string"}
            }, "required": ["id", "handled"]}}),
    ]
}

pub(crate) fn call(dir: &Path, name: &str, args: &Value) -> Result<Value> {
    match name {
        "list_calendar" => list(dir),
        "add_calendar_event" => {
            let time = args.get("time").and_then(Value::as_str);
            let detail = args.get("detail").and_then(Value::as_str).unwrap_or("");
            let end = args.get("end_date").and_then(Value::as_str);
            add(dir, &string(args, "title")?, &string(args, "date")?, end, time, detail, "ai")
        }
        "remove_calendar_event" => remove(dir, &string(args, "id")?),
        "mark_assignment_handled" => {
            let handled = args.get("handled").and_then(Value::as_bool).unwrap_or(true);
            mark(dir, &string(args, "id")?, handled, args.get("reason").and_then(Value::as_str).unwrap_or(""))
        }
        _ => bail!("unknown tool {name}"),
    }
}

fn load(dir: &Path) -> Result<Value> {
    match fs::read(dir.join("calendar.json")) {
        Ok(bytes) => Ok(serde_json::from_slice(&bytes)?),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(json!({"events": [], "handled": {}})),
        Err(error) => Err(error.into()),
    }
}

fn save(dir: &Path, data: &Value) -> Result<()> {
    let path = dir.join("calendar.json");
    let temporary = dir.join(format!("calendar.json.{}", std::process::id()));
    fs::write(&temporary, serde_json::to_vec_pretty(data)?)?;
    #[cfg(unix)]
    fs::set_permissions(&temporary, <fs::Permissions as std::os::unix::fs::PermissionsExt>::from_mode(0o600))?;
    fs::rename(temporary, path)?;
    Ok(())
}

fn valid_date(date: &str) -> bool {
    let b = date.as_bytes();
    b.len() == 10 && b[4] == b'-' && b[7] == b'-' && b.iter().enumerate().all(|(i, c)| i == 4 || i == 7 || c.is_ascii_digit())
        && (1..=12).contains(&date[5..7].parse::<u32>().unwrap_or(0)) && (1..=31).contains(&date[8..10].parse::<u32>().unwrap_or(0))
}

fn valid_time(time: &str) -> bool {
    let b = time.as_bytes();
    b.len() == 5 && b[2] == b':' && time[..2].parse::<u32>().is_ok_and(|h| h < 24) && time[3..].parse::<u32>().is_ok_and(|m| m < 60)
}

/// `end_date`, when given, makes the event span from `date` through that day (an exam period, a trip).
pub fn add(dir: &Path, title: &str, date: &str, end_date: Option<&str>, time: Option<&str>, detail: &str, source: &str) -> Result<Value> {
    add_from(dir, title, date, end_date, time, detail, source, None)
}

/// `origin` names where a found event came from (`notice:<id>:<date>:<what>`), so it is added once and, once removed,
/// not again.
#[allow(clippy::too_many_arguments)]
fn add_from(dir: &Path, title: &str, date: &str, end_date: Option<&str>, time: Option<&str>, detail: &str, source: &str,
            origin: Option<&str>) -> Result<Value> {
    let title = title.trim();
    if title.is_empty() {
        bail!("title is required");
    }
    if !valid_date(date) {
        bail!("date must be YYYY-MM-DD");
    }
    let end_date = end_date.filter(|d| !d.is_empty() && *d != date);
    if let Some(end) = end_date {
        // ISO dates compare as text; a year is the longest span that makes sense on a study calendar.
        if !valid_date(end) || end < date || end[..4].parse::<u32>()? > date[..4].parse::<u32>()? + 1 {
            bail!("end_date must be YYYY-MM-DD, on or after date, within a year");
        }
    }
    let time = time.filter(|t| !t.is_empty());
    if time.is_some_and(|t| !valid_time(t)) {
        bail!("time must be HH:MM");
    }
    let mut data = load(dir)?;
    // The time alone repeats when two events are added in the same millisecond.
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let id = format!("event-{}-{}", now_ms(), NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed));
    let mut event = json!({"id": id, "title": title, "date": date, "endDate": end_date, "time": time, "detail": detail, "source": source, "createdAt": now_ms()});
    if let Some(origin) = origin { event["origin"] = json!(origin); }
    data["events"].as_array_mut().map(|events| events.push(event.clone()));
    save(dir, &data)?;
    Ok(event)
}

pub fn remove(dir: &Path, id: &str) -> Result<Value> {
    let mut data = load(dir)?;
    let origin = data["events"].as_array().and_then(|e| e.iter().find(|x| x["id"] == id)).and_then(|x| x["origin"].as_str()).map(str::to_string);
    let events = data["events"].as_array_mut().map(|e| { let before = e.len(); e.retain(|x| x["id"] != id); before - e.len() }).unwrap_or(0);
    if events == 0 {
        bail!("no event {id}");
    }
    // A found event the student removed stays removed: the next scan skips where it came from.
    if let Some(origin) = origin {
        if !data["dismissed"].is_array() { data["dismissed"] = json!([]); }
        data["dismissed"].as_array_mut().unwrap().push(json!(origin));
    }
    save(dir, &data)?;
    Ok(json!({"ok": true}))
}

pub fn mark(dir: &Path, id: &str, handled: bool, reason: &str) -> Result<Value> {
    let mut data = load(dir)?;
    if !data["handled"].is_object() {
        data["handled"] = json!({});
    }
    let marks: &mut Map<String, Value> = data["handled"].as_object_mut().unwrap();
    if handled {
        marks.insert(id.to_string(), json!({"reason": reason, "at": now_ms()}));
    } else {
        marks.remove(id);
    }
    save(dir, &data)?;
    Ok(json!({"ok": true}))
}

/// Everything on the calendar. Turtleneck not answering leaves the user's own events, with the reason.
pub fn list(dir: &Path) -> Result<Value> {
    let data = load(dir)?;
    let (assignments, problem) = match turtleneck::assignments() {
        Ok(list) => (list, None),
        Err(error) => (vec![], Some(format!("{error:#}"))),
    };
    let assignments: Vec<Value> = assignments.into_iter().map(|mut a| {
        let mark = a["id"].as_str().and_then(|id| data["handled"].get(id)).cloned();
        a["handled"] = json!(mark.is_some());
        a["handledReason"] = mark.map(|m| m["reason"].clone()).unwrap_or(Value::Null);
        a
    }).collect();
    Ok(json!({"assignments": assignments, "events": data["events"], "turtleneckProblem": problem}))
}

/// The morning report: what needs the student today, most urgent first, from what is already on this Mac (no AI, no
/// school request; Turtleneck refreshes its own records in the morning). Kinds: overdue (past due in the last week, not
/// submitted), today, soon (within three days), event (today or tomorrow), lecture (viewing ends within two days).
pub fn report_items(listing: &Value, lectures: &[Value], today: Day) -> Vec<Value> {
    let date_of = |text: &str| -> Option<Day> {
        (text.len() >= 10).then(|| Some(Day { year: text[..4].parse().ok()?, month: text[5..7].parse().ok()?, day: text[8..10].parse().ok()? })).flatten()
    };
    let time_of = |text: &str| text.get(11..16).map(str::to_string);
    let mut items: Vec<(u8, String, Value)> = Vec::new();
    for a in listing["assignments"].as_array().into_iter().flatten() {
        if a["status"] != "NOT_SUBMITTED" || a["handled"] == true { continue; }
        let Some(due) = a["dueAt"].as_str().and_then(date_of) else { continue };
        let (rank, kind) = if due < today && due >= today.plus(-7) { (0, "overdue") } else if due == today { (1, "today") }
            else if due > today && due <= today.plus(3) { (2, "soon") } else { continue };
        items.push((rank, due.iso(), json!({"kind": kind, "title": a["title"], "course": course_short(a["course"].as_str().unwrap_or("")),
            "date": due.iso(), "time": a["dueAt"].as_str().and_then(time_of)})));
    }
    for e in listing["events"].as_array().into_iter().flatten() {
        let Some(day) = e["date"].as_str().and_then(date_of) else { continue };
        if day != today && day != today.plus(1) { continue; }
        items.push((if day == today { 1 } else { 3 }, day.iso(), json!({"kind": "event", "title": e["title"], "course": "", "date": day.iso(), "time": e["time"]})));
    }
    for l in lectures {
        if l["completed"] == true { continue; }
        let Some(until) = l["availableUntil"].as_str().and_then(date_of) else { continue };
        if until < today || until > today.plus(2) { continue; }
        items.push((4, until.iso(), json!({"kind": "lecture", "title": l["title"], "course": l["courseName"], "date": until.iso(), "time": l["availableUntil"].as_str().and_then(time_of)})));
    }
    items.sort_by(|a, b| (a.0, &a.1).cmp(&(b.0, &b.1)));
    items.into_iter().map(|(_, _, item)| item).collect()
}

/// The report for today, from the calendar and Turtleneck's saved lectures.
pub fn report(dir: &Path) -> Result<Value> {
    let listing = list(dir)?;
    let feed = turtleneck::feed().unwrap_or_else(|_| json!({}));
    let names: Map<String, Value> = feed["courses"].as_array().into_iter().flatten()
        .filter_map(|c| Some((c["id"].as_str()?.to_string(), json!(course_short(c["name"].as_str()?))))).collect();
    let lectures: Vec<Value> = feed["lectures"].as_array().into_iter().flatten().map(|l| {
        let mut l = l.clone();
        l["courseName"] = l["courseId"].as_str().and_then(|c| names.get(c)).cloned().unwrap_or(json!(""));
        l
    }).collect();
    let today = Day::from_unix(now_ms() as i64 / 1000, 9);
    Ok(json!({"date": today.iso(), "items": report_items(&listing, &lectures, today)}))
}

/// One event found in a notice or a lecture recording, not yet on the calendar.
#[derive(Debug, Clone, PartialEq)]
pub struct Proposal {
    pub title: String,
    pub date: String,
    pub time: Option<String>,
    pub detail: String,
    pub origin: String,
}

/// "자료구조 (8229)" → "자료구조".
fn course_short(name: &str) -> &str {
    name.split(" (").next().unwrap_or(name).trim()
}

/// A notice title as an event name: without "[과목]", "(~11/17)" and a trailing "안내"/"공지"; empty when it only says
/// which week or section it is (then the found label names the event).
fn notice_name(title: &str) -> String {
    let mut t = title.trim().to_string();
    if t.starts_with('[') { if let Some(end) = t.find(']') { t = t[end + 1..].trim().to_string(); } }
    if let Some(open) = t.find("(~") { t.truncate(open); }
    let t = t.trim().trim_end_matches("안내").trim_end_matches("공지").trim().to_string();
    if t.is_empty() || t.ends_with("개요") || t == "강의" { String::new() } else { t }
}

/// What to add: deadlines and exams from TLS notices and from what was said in class, from today on, minus what the
/// calendar already shows (the same course's TLS assignment due that day, an event with the same day and name) and
/// what the student removed before.
pub fn proposals(notices: &[Value], courses: &Map<String, Value>, assignments: &[Value], recordings: &[(String, Day, String, String)],
                 data: &Value, today: Day) -> Vec<Proposal> {
    let taken: Vec<String> = data["events"].as_array().into_iter().flatten().filter_map(|e| e["origin"].as_str().map(str::to_string))
        .chain(data["dismissed"].as_array().into_iter().flatten().filter_map(|o| o.as_str().map(str::to_string))).collect();
    let same_named: Vec<(String, String)> = data["events"].as_array().into_iter().flatten()
        .map(|e| (e["date"].as_str().unwrap_or("").to_string(), e["title"].as_str().unwrap_or("").to_string())).collect();
    let due = |course: &str, date: &str| assignments.iter().any(|a| {
        a["dueAt"].as_str().is_some_and(|d| d.starts_with(date)) && a["course"].as_str().is_some_and(|c| course_short(c) == course)
    });
    let horizon = today.plus(400);
    let mut out: Vec<Proposal> = Vec::new();
    let mut push = |p: Proposal, course: &str| {
        if taken.contains(&p.origin) || same_named.iter().any(|(d, t)| *d == p.date && *t == p.title)
            || out.iter().any(|o| o.date == p.date && o.title == p.title) || (!course.is_empty() && due(course, &p.date)) {
            return;
        }
        out.push(p);
    };
    for notice in notices {
        let (Some(id), Some(title)) = (notice["id"].as_str(), notice["title"].as_str()) else { continue };
        let content = notice["content"].as_str().unwrap_or("");
        let course = notice["courseId"].as_str().and_then(|c| courses.get(c)).and_then(Value::as_str).map(course_short).unwrap_or("");
        // Course overview sections carry no real date (1970); their dates are read around today.
        let published = notice["publishedAt"].as_str().filter(|p| p.len() >= 10 && !p.starts_with("1970"))
            .and_then(|p| Some(Day { year: p[..4].parse().ok()?, month: p[5..7].parse().ok()?, day: p[8..10].parse().ok()? }));
        let name = notice_name(title);
        for found in deadlines::find(content, title, published.unwrap_or(today)) {
            if found.day < today || found.day > horizon { continue; }
            let what = if name.is_empty() || matches!(found.label, "기말고사" | "중간고사") && !name.contains(found.label) {
                found.label.to_string()
            } else if SPECIFIC.contains(&found.label) && !name.contains(found.label.split(' ').next().unwrap_or("")) {
                // A notice listing several steps ("기말 프로젝트 제출 안내"): name the step this date is for.
                format!("{} {}", name.trim_end_matches("제출").trim(), found.label)
            } else {
                name.clone()
            };
            let title = if course.is_empty() { what } else { format!("{course} · {what}") };
            push(Proposal { title, date: found.day.iso(), time: found.time.clone(),
                detail: format!("TLS 공지 「{}」에서 찾았어요: “{}”", title_clip(notice["title"].as_str().unwrap_or("")), found.quote),
                origin: format!("notice:{id}:{}:{}", found.day.iso(), found.label) }, course);
        }
    }
    for (id, day, note, transcript) in recordings {
        for found in deadlines::find(transcript, "", *day) {
            // Said in class means soon; a far date is more likely a misheard word than a real deadline.
            if found.day < today || found.day < *day || found.day > day.plus(60) { continue; }
            push(Proposal { title: format!("{note} · {} (수업 중 언급)", found.label), date: found.day.iso(), time: found.time.clone(),
                detail: format!("{} 수업 녹음에서 들었어요: “{}”", day.iso(), found.quote),
                origin: format!("recording:{id}:{}:{}", found.day.iso(), found.label) }, "");
        }
    }
    out
}

/// Labels that name one step of a larger piece of work.
const SPECIFIC: [&str; 6] = ["계획서 제출", "결과보고서 제출", "보고서 제출", "발표 자료 제출", "레포트 제출", "증빙 업로드"];

fn title_clip(title: &str) -> String {
    title.chars().take(40).collect()
}

/// Adds what notices and lecture recordings say is due, as events from "auto"; returns what was added.
pub fn scan(dir: &Path) -> Result<Value> {
    let feed = turtleneck::feed().unwrap_or_else(|_| json!({}));
    let courses: Map<String, Value> = feed["courses"].as_array().into_iter().flatten()
        .filter_map(|c| Some((c["id"].as_str()?.to_string(), c["name"].clone()))).collect();
    let notices = feed["notices"].as_array().cloned().unwrap_or_default();
    let assignments = feed["assignments"].as_array().cloned().unwrap_or_default();
    let titles: std::collections::HashMap<i64, String> = crate::notes::NoteStore::open(&dir.join("notes"))
        .and_then(|store| store.list_notes()).map(|notes| notes.into_iter().map(|n| (n.id, n.title)).collect()).unwrap_or_default();
    let mut recordings = Vec::new();
    for entry in fs::read_dir(dir.join("recordings")).into_iter().flatten().flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("json") { continue; }
        let Ok(info) = serde_json::from_slice::<Value>(&fs::read(&path).unwrap_or_default()) else { continue };
        let Some(lines) = info["transcript"].as_array().filter(|l| !l.is_empty()) else { continue };
        let text = lines.iter().filter_map(|l| l["text"].as_str()).collect::<Vec<_>>().join(" ");
        // Recordings keep their start in Apple's reference time (seconds since 2001).
        // shortcut: Korean time for the day a lecture was given; read the Mac's time zone if Lapal goes abroad.
        let started = info["startedAt"].as_f64().unwrap_or(0.0) as i64 + 978_307_200;
        let note = info["noteID"].as_i64().and_then(|n| titles.get(&n).cloned()).unwrap_or_else(|| "수업".to_string());
        recordings.push((info["id"].as_str().unwrap_or("").to_string(), Day::from_unix(started, 9), note, text));
    }
    let today = Day::from_unix(now_ms() as i64 / 1000, 9);
    let data = load(dir)?;
    let mut added = Vec::new();
    for p in proposals(&notices, &courses, &assignments, &recordings, &data, today) {
        added.push(add_from(dir, &p.title, &p.date, None, p.time.as_deref(), &p.detail, "auto", Some(&p.origin))?);
    }
    Ok(json!({"added": added}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn notices_and_lectures_become_events_once_without_repeating_tls() {
        let today = Day { year: 2026, month: 12, day: 12 };
        let courses: Map<String, Value> = [("c1".to_string(), json!("고급웹프로그래밍 (8237)")), ("c2".to_string(), json!("Java프로그래밍2 (8233)"))].into_iter().collect();
        let notices = vec![
            json!({"id": "n1", "courseId": "c1", "publishedAt": "2026-12-06 15:17:00+09:00", "title": "출결 및 과제 제출 현황 확인 및 정정 요청 안내",
                   "content": "■ 정정 요청 안내 요청 기한: 2026. 12. 15.(화)까지 요청 방법: TLS 강의실 메시지"}),
            json!({"id": "n2", "courseId": "c2", "publishedAt": "1970-01-01T00:00:00+09:00", "title": "16주차 개요",
                   "content": "기말고사 (대면 시험)일시: 12월 17일 (목) 12:10~12:50 장소: 자연과학관 502호"}),
            json!({"id": "n3", "courseId": "c1", "publishedAt": "2026-11-09 17:58:00+09:00", "title": "기말 프로젝트 계획서 제출 안내(~11/17)",
                   "content": "- 제출 기한 : 11월 17일까지"}),
            json!({"id": "n4", "courseId": "c2", "publishedAt": "2026-12-10 10:00:00+09:00", "title": "과제 안내", "content": "Ex15 과제는 12월 16일까지 제출"}),
            json!({"id": "n5", "courseId": "c1", "publishedAt": "2026-11-03 13:10:00+09:00", "title": "기말 프로젝트 제출 안내", "content": "최종 결과보고서 제출(~12/13(일)) : [파일 업로드]"}),
        ];
        let assignments = vec![json!({"course": "Java프로그래밍2 (8233)", "dueAt": "2026-12-16 23:59:00+09:00", "title": "Ex15"})];
        let recordings = vec![("r1".to_string(), Day { year: 2026, month: 12, day: 11 }, "클라우드컴퓨팅".to_string(), "다음 주 금요일까지 레포트 제출하세요".to_string()),
                              ("r2".to_string(), Day { year: 2026, month: 10, day: 27 }, "자료구조".to_string(), "보고서 제출 1월 8일까지".to_string())];
        let data = json!({"events": [], "dismissed": []});
        let found = proposals(&notices, &courses, &assignments, &recordings, &data, today);
        let titles: Vec<(&str, &str)> = found.iter().map(|p| (p.date.as_str(), p.title.as_str())).collect();
        assert_eq!(titles, vec![
            ("2026-12-15", "고급웹프로그래밍 · 출결 및 과제 제출 현황 확인 및 정정 요청"),
            ("2026-12-17", "Java프로그래밍2 · 기말고사"),
            ("2026-12-13", "고급웹프로그래밍 · 기말 프로젝트 결과보고서 제출"),
            ("2026-12-18", "클라우드컴퓨팅 · 레포트 제출 (수업 중 언급)"),
        ], "past dates and the TLS assignment already on the calendar are left out");
        assert_eq!(found[1].time.as_deref(), Some("12:10"));
        // Once added, or once removed, an event is not proposed again.
        let data = json!({"events": [{"date": "2026-12-15", "title": "x", "origin": found[0].origin}], "dismissed": [found[1].origin]});
        assert_eq!(proposals(&notices, &courses, &assignments, &recordings, &data, today).len(), 2);
    }

    #[test]
    fn the_morning_report_puts_the_urgent_first_and_leaves_out_the_done() {
        let today = Day { year: 2026, month: 12, day: 12 };
        let listing = json!({"assignments": [
            {"title": "A", "course": "자료구조 (8229)", "dueAt": "2026-12-14 23:59:00+09:00", "status": "NOT_SUBMITTED", "handled": false},
            {"title": "B", "course": "자료구조 (8229)", "dueAt": "2026-12-10 23:59:00+09:00", "status": "NOT_SUBMITTED", "handled": false},
            {"title": "C", "course": "자료구조 (8229)", "dueAt": "2026-12-12 18:00:00+09:00", "status": "SUBMITTED", "handled": false},
            {"title": "D", "course": "자료구조 (8229)", "dueAt": "2026-12-12 18:00:00+09:00", "status": "NOT_SUBMITTED", "handled": true},
            {"title": "E", "course": "자료구조 (8229)", "dueAt": "2026-12-30 18:00:00+09:00", "status": "NOT_SUBMITTED", "handled": false}],
            "events": [{"title": "기말고사", "date": "2026-12-13", "time": "10:30"}, {"title": "먼 일정", "date": "2026-12-20"}]});
        let lectures = vec![json!({"title": "15주차", "courseName": "클라우드컴퓨팅", "completed": false, "availableUntil": "2026-12-13T23:59:59+09:00"}),
                            json!({"title": "본 강의", "completed": true, "availableUntil": "2026-12-13T23:59:59+09:00"})];
        let items = report_items(&listing, &lectures, today);
        let kinds: Vec<(&str, &str)> = items.iter().map(|i| (i["kind"].as_str().unwrap(), i["title"].as_str().unwrap())).collect();
        assert_eq!(kinds, vec![("overdue", "B"), ("soon", "A"), ("event", "기말고사"), ("lecture", "15주차")]);
        assert_eq!(items[1]["course"], "자료구조");
        assert_eq!(items[1]["time"], "23:59");
    }

    #[test]
    fn a_removed_found_event_is_remembered() {
        let dir = std::env::temp_dir().join(format!("lapal-calendar-dismiss-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let event = add_from(&dir, "x", "2026-12-20", None, None, "", "auto", Some("notice:n:2026-12-20:과제")).unwrap();
        remove(&dir, event["id"].as_str().unwrap()).unwrap();
        assert_eq!(load(&dir).unwrap()["dismissed"], json!(["notice:n:2026-12-20:과제"]));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn calendar_events_and_marks_round_trip_and_bad_dates_are_refused() {
        let dir = std::env::temp_dir().join(format!("pn-calendar-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        assert!(add(&dir, "x", "2026-13-01", None, None, "", "user").is_err());
        assert!(add(&dir, "x", "2026-12-01", None, Some("25:00"), "", "user").is_err());
        assert!(add(&dir, "x", "2026-12-10", Some("2026-12-01"), None, "", "user").is_err());
        let period = add(&dir, "시험기간", "2026-12-14", Some("2026-12-19"), None, "", "user").unwrap();
        assert_eq!(period["endDate"], "2026-12-19");
        let event = add(&dir, "기말고사", "2026-12-18", None, Some("10:00"), "공지", "ai").unwrap();
        mark(&dir, "tls-assignment-1", true, "팀원이 제출").unwrap();
        let data = load(&dir).unwrap();
        assert_eq!(data["events"][1]["title"], "기말고사");
        assert_ne!(data["events"][0]["id"], data["events"][1]["id"]);
        assert_eq!(data["handled"]["tls-assignment-1"]["reason"], "팀원이 제출");
        remove(&dir, event["id"].as_str().unwrap()).unwrap();
        mark(&dir, "tls-assignment-1", false, "").unwrap();
        let data = load(&dir).unwrap();
        assert_eq!(data["events"].as_array().unwrap().len(), 1);
        assert!(data["handled"].as_object().unwrap().is_empty());
        fs::remove_dir_all(dir).unwrap();
    }
}
