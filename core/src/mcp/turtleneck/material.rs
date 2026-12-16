//! The exams that drew on one note, so each material shows the exams made from it, with whether they were sat: those
//! made from the note itself, and those made from a note it sits in (a course repository) whose questions cite it.
//! A question's evidence names its note in the location ("자료구조 · 8주차 스택 기본 · 페이지 19").

use super::{data_dir, exam_rows, exams, paused_exams, run_study};
use crate::notes::NoteStore;
use anyhow::{anyhow, Result};
use rusqlite::{Connection, OpenFlags};
use serde_json::{json, Value};
use std::path::Path;

/// Whether an evidence location points into the note titled `title`: the part before the page or recording is the
/// title, or ends with it after " · " (titles may hold " · " themselves, like "9주차 · 예외처리B").
fn names(location: &str, title: &str) -> bool {
    let head = match location.rfind(" · 페이지 ").or_else(|| location.find(" · 녹음 ")) {
        Some(end) => &location[..end],
        None => return false,
    };
    head == title || head.ends_with(&format!(" · {title}"))
}

fn saved_state(db: &Connection, exam: &str) -> Value {
    let state: Option<String> = db.query_row("SELECT state FROM study_exams WHERE exam_id = ?1", [exam], |r| r.get(0)).ok();
    state.and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_default()
}

/// The evidence locations an exam's questions cite.
fn locations(state: &Value) -> Vec<String> {
    state["questions"].as_array().into_iter().flatten()
        .flat_map(|q| q["evidence"].as_array().cloned().unwrap_or_default())
        .filter_map(|e| e["location"].as_str().map(str::to_string)).collect()
}

/// The note a location names (the part before its page or recording), if it names one.
fn material(location: &str) -> Option<&str> {
    location.rfind(" · 페이지 ").or_else(|| location.find(" · 녹음 ")).map(|end| &location[..end])
}

/// What tells exams apart on a card: how many materials the questions cite (and which, when only one), the concepts
/// asked most, and the difficulty.
fn describe(exam: &mut Value, state: &Value) {
    let mut materials: Vec<&str> = Vec::new();
    let all = locations(state);
    for m in all.iter().filter_map(|l| material(l)) { if !materials.contains(&m) { materials.push(m); } }
    let mut topics: Vec<(String, usize)> = Vec::new();
    for concept in state["questions"].as_array().into_iter().flatten().filter_map(|q| q["concept"].as_str()) {
        match topics.iter_mut().find(|(t, _)| t == concept) { Some(t) => t.1 += 1, None => topics.push((concept.to_string(), 1)) }
    }
    topics.sort_by(|a, b| b.1.cmp(&a.1));
    exam["materials"] = materials.len().into();
    exam["material"] = if materials.len() == 1 { json!(materials[0]) } else { Value::Null };
    exam["topics"] = json!(topics.iter().take(3).map(|(t, _)| t).collect::<Vec<_>>());
    exam["difficulty"] = state["settings"]["difficulty"].clone();
}

/// The conversation a saved exam is sat again in: Turtleneck opens only a chat's newest exam for answering.
fn retake_chat(chat: &str, exam: &str) -> String { format!("{chat}-retake-{exam}") }

/// Sits a saved exam again, through Turtleneck's own shuffle (the exam page's 다시 풀기): in its own conversation,
/// reused while unfinished, shuffled anew once finished. Returns the exam to open.
pub fn retake(exam: &str) -> Result<Value> {
    let db = Connection::open_with_flags(data_dir().join("study-sessions.db"), OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let chat: String = db.query_row("SELECT conversation FROM study_exams WHERE exam_id = ?1", [exam], |r| r.get(0))
        .map_err(|_| anyhow!("Turtleneck has no saved exam {exam}"))?;
    let chat = retake_chat(&chat, exam);
    let live: Option<String> = db.query_row("SELECT json_extract(state, '$.phase') FROM study_sessions WHERE conversation = ?1", [&chat], |r| r.get(0)).ok();
    drop(db);
    if !matches!(live.as_deref(), Some("question" | "grading")) {
        run_study(&chat, &json!({"action": "shuffle_exam", "examId": exam}))?;
    }
    exam_rows(Some(&chat))?.into_iter().next().ok_or_else(|| anyhow!("Turtleneck did not make the exam again"))
}

/// Whether the student has begun the exam (its live session or saved copy has a start).
fn started(db: &Connection, exam: &str) -> bool {
    ["study_sessions", "study_exams"].iter().any(|table| {
        db.query_row(&format!("SELECT 1 FROM {table} WHERE json_extract(state, '$.examId') = ?1 AND json_extract(state, '$.startedAt') IS NOT NULL"),
            [exam], |_| Ok(())).is_ok()
    })
}

/// Newest first, each exam once, with `started` and `paused` added to the usual exam fields.
pub fn exams_for(dir: &Path, store: &NoteStore, note: i64) -> Result<Vec<Value>> {
    let path = data_dir().join("study-sessions.db");
    if !path.exists() { return Ok(Vec::new()); }
    let db = Connection::open_with_flags(&path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let notes = store.list_notes()?;
    let Some(title) = notes.iter().find(|n| n.id == note).map(|n| n.title.clone()) else { return Ok(Vec::new()) };
    let paused = paused_exams(dir);
    let mut found: Vec<Value> = Vec::new();
    let mut current = Some(note);
    while let Some(id) = current {
        for mut exam in exams(id)? {
            let exam_id = exam["examId"].as_str().unwrap_or("").to_string();
            if found.iter().any(|e| e["examId"] == exam_id.as_str()) { continue; }
            let state = saved_state(&db, &exam_id);
            if id != note && !locations(&state).iter().any(|l| names(l, &title)) { continue; }
            describe(&mut exam, &state);
            exam["started"] = started(&db, &exam_id).into();
            exam["paused"] = paused.contains(&exam_id).into();
            found.push(exam);
        }
        current = notes.iter().find(|n| n.id == id).and_then(|n| n.parent_id);
    }
    // A retake shows on its saved exam's card: its state, opening it to go on.
    let retakes: Vec<Value> = found.iter().filter(|e| e["open"][1].as_str().is_some_and(|c| c.contains("-retake-"))).cloned().collect();
    let mut folded: Vec<Value> = Vec::new();
    for retake in &retakes {
        let chat = retake["open"][1].as_str().unwrap_or("");
        if let Some(source) = found.iter_mut().find(|e| e["open"][1].as_str().is_some_and(|c| retake_chat(c, e["examId"].as_str().unwrap_or("")) == chat)) {
            source["sourceExamId"] = source["examId"].clone();
            for key in ["examId", "status", "score", "started", "paused", "open"] { source[key] = retake[key].clone(); }
            source["retaken"] = true.into();
            folded.push(retake["examId"].clone());
        }
    }
    // The retake's own row goes once its saved exam's card carries it.
    found.retain(|e| e["retaken"] == true || !folded.contains(&e["examId"]));
    found.sort_by(|a, b| b["createdAt"].as_str().cmp(&a["createdAt"].as_str()));
    Ok(found)
}

#[cfg(test)]
mod tests {
    use super::names;

    #[test]
    fn a_location_names_its_note_by_whole_title() {
        assert!(names("자료구조 · 8주차 스택 기본 · 페이지 19", "8주차 스택 기본"));
        assert!(names("자료구조 · 10주차 그래프 기초 · 녹음 7F57 · 58분", "10주차 그래프 기초"));
        assert!(names("Java프로그래밍2 · 9주차 · 예외처리B · 페이지 3", "9주차 · 예외처리B"));
        assert!(names("8주차 스택 기본 · 페이지 1", "8주차 스택 기본"));
        assert!(!names("자료구조 · 8주차 스택 기본 · 페이지 19", "기본"), "part of a title is not the note");
        assert!(!names("자료구조 · 8주차 스택 기본 · 페이지 19", "9주차 트리 기초"));
        assert!(!names("페이지 4", "8주차 스택 기본"), "a one-note exam names no note; it belongs to its own note");
    }
}
