//! The app's calendar: Turtleneck's assignments, and events the user or an AI adds (a notice's exam date, a meeting).
//! Kept in `calendar.json` in the data folder, readable only by this user. An assignment can be marked as handled
//! when TLS shows it wrongly (one teammate submits for the team, a submission TLS does not show).

use super::{now_ms, string, turtleneck};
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
    let event = json!({"id": id, "title": title, "date": date, "endDate": end_date, "time": time, "detail": detail, "source": source, "createdAt": now_ms()});
    data["events"].as_array_mut().map(|events| events.push(event.clone()));
    save(dir, &data)?;
    Ok(event)
}

pub fn remove(dir: &Path, id: &str) -> Result<Value> {
    let mut data = load(dir)?;
    let events = data["events"].as_array_mut().map(|e| { let before = e.len(); e.retain(|x| x["id"] != id); before - e.len() }).unwrap_or(0);
    if events == 0 {
        bail!("no event {id}");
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

#[cfg(test)]
mod tests {
    use super::*;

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
