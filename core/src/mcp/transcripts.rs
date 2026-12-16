//! A recording's transcript kept as its own note, so a lecture known only from its video (or a recording) becomes
//! material like any other: in the course repository's "강의 전사" folder (made when first needed), next to the notes
//! that preparation and exams read. Saving the same recording again returns the note made before.

use super::{blank_page, cards, log_edit, new_content, now_ms};
use crate::notes::NoteStore;
use anyhow::{anyhow, bail, Result};
use serde_json::{json, Value};
use std::{collections::HashSet, fs, path::Path};

pub const FOLDER: &str = "강의 전사";

pub(crate) fn tools() -> Vec<Value> {
    vec![json!({"name": "save_transcript_note", "description": "Saves a recording's transcript as its own note in the course repository's 강의 전사 folder (or inside the recording's note when it is not in a repository), with timestamps per minute, so it is material for preparation and exams. Returns the note; saving again returns the same note.",
        "inputSchema": {"type": "object", "properties": {"recording_id": {"type": "string", "description": "id from list_recordings"}}, "required": ["recording_id"]}})]
}

/// The repository the note belongs to (itself or an ancestor), if any.
fn repository_of(dir: &Path, store: &NoteStore, note: i64) -> Result<Option<i64>> {
    let repositories: HashSet<i64> = fs::read(dir.join("repositories.json")).ok()
        .and_then(|b| serde_json::from_slice::<serde_json::Map<String, Value>>(&b).ok())
        .map(|m| m.keys().filter_map(|k| k.parse().ok()).collect()).unwrap_or_default();
    let notes = store.list_notes()?;
    let mut current = Some(note);
    while let Some(id) = current {
        if repositories.contains(&id) { return Ok(Some(id)); }
        current = notes.iter().find(|n| n.id == id).and_then(|n| n.parent_id);
    }
    Ok(None)
}

fn child_titled(store: &NoteStore, parent: i64, title: &str) -> Result<Option<i64>> {
    Ok(store.list_notes()?.into_iter().find(|n| n.parent_id == Some(parent) && n.deleted_at.is_none() && n.title == title).map(|n| n.id))
}

fn new_note(notes: &Path, store: &mut NoteStore, title: &str, parent: i64) -> Result<(i64, i64)> {
    let note = store.create_child_note(title, Some(parent))?;
    let page = store.append_page(note, blank_page().as_bytes())?;
    store.mark_page_created(note, page, now_ms())?;
    log_edit(notes, note, page)?;
    Ok((note, page))
}

pub fn save(dir: &Path, store: &mut NoteStore, recording: &str) -> Result<Value> {
    if recording.is_empty() || recording.contains(['/', '.']) { bail!("recording id must be a plain id"); }
    let info: Value = serde_json::from_slice(&fs::read(dir.join("recordings").join(format!("{recording}.json")))
        .map_err(|_| anyhow!("no recording {recording}"))?)?;
    let lines = info["transcript"].as_array().filter(|l| !l.is_empty()).ok_or_else(|| anyhow!("this recording has no transcript yet"))?;
    let note = info["noteID"].as_i64().ok_or_else(|| anyhow!("this recording is not linked to a note"))?;
    let notes_dir = dir.join("notes");
    let source_title = store.list_notes()?.into_iter().find(|n| n.id == note).map(|n| n.title).unwrap_or_else(|| "녹음".into());
    // Recordings keep their start in Apple's reference time (seconds since 2001); the day is the lecture's, in Korea.
    let started = info["startedAt"].as_f64().unwrap_or(0.0) as i64 + 978_307_200;
    let day = super::deadlines::Day::from_unix(started, 9).iso();
    let title = format!("{source_title} · {day} 전사");
    let base = repository_of(dir, store, note)?.unwrap_or(note);
    let folder = match child_titled(store, base, FOLDER)? {
        Some(folder) => folder,
        None => new_note(&notes_dir, store, FOLDER, base)?.0,
    };
    if let Some(existing) = child_titled(store, folder, &title)? {
        return Ok(json!({"note_id": existing, "title": title, "existing": true}));
    }
    let (made, page) = new_note(&notes_dir, store, &title, folder)?;
    let minutes = info["duration"].as_f64().unwrap_or(0.0) / 60.0;
    store.append_block(page, "heading2", new_content("heading2", &title, None).as_bytes())?;
    store.append_block(page, "quote", new_content("quote", &format!("{source_title} 녹음 · {day} · 약 {}분 · 이 Mac에서 전사", minutes.round() as i64), None).as_bytes())?;
    let mut minute = -1i64;
    let mut paragraph = String::new();
    let flush = |store: &mut NoteStore, paragraph: &mut String| -> Result<()> {
        if !paragraph.trim().is_empty() { store.append_block(page, "paragraph", new_content("paragraph", paragraph.trim(), None).as_bytes())?; }
        paragraph.clear();
        Ok(())
    };
    for line in lines {
        let start = line["start"].as_f64().unwrap_or(0.0) as i64;
        let text = line["text"].as_str().unwrap_or("").trim();
        if text.is_empty() { continue; }
        if start / 60 != minute {
            flush(store, &mut paragraph)?;
            minute = start / 60;
            paragraph = format!("[{}:{:02}] ", minute / 60, minute % 60);
        }
        paragraph.push_str(text);
        paragraph.push(' ');
    }
    flush(store, &mut paragraph)?;
    log_edit(&notes_dir, made, page)?;
    cards::sync(&notes_dir, store)?;
    Ok(json!({"note_id": made, "title": title, "folder_id": folder}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_transcript_becomes_a_note_in_the_course_folder_once() {
        let dir = tempfile::tempdir().unwrap();
        let notes = dir.path().join("notes");
        let mut store = NoteStore::open(&notes).unwrap();
        let course = store.create_child_note("Java프로그래밍2", None).unwrap();
        let lecture = store.create_child_note("12주차", Some(course)).unwrap();
        fs::write(dir.path().join("repositories.json"), json!({course.to_string(): {"courseId": "c"}}).to_string()).unwrap();
        fs::create_dir_all(dir.path().join("recordings")).unwrap();
        fs::write(dir.path().join("recordings/r1.json"), json!({"noteID": lecture, "startedAt": 818054401.0, "duration": 125.0,
            "transcript": [{"start": 0, "text": "쓰레드를 시작합니다."}, {"start": 30, "text": "run 메소드를"}, {"start": 70, "text": "join으로 기다려요."}]}).to_string()).unwrap();
        let saved = save(dir.path(), &mut store, "r1").unwrap();
        let folder = saved["folder_id"].as_i64().unwrap();
        let all = store.list_notes().unwrap();
        assert_eq!(all.iter().find(|n| n.id == folder).unwrap().parent_id, Some(course), "the folder sits in the repository");
        assert_eq!(saved["title"], "12주차 · 2026-12-04 전사");
        let page = store.list_pages(saved["note_id"].as_i64().unwrap()).unwrap()[0].id;
        let texts: Vec<String> = store.list_blocks(page).unwrap().iter()
            .map(|b| serde_json::from_slice::<Value>(&store.read_block(page, b.id).unwrap().unwrap()).unwrap()["text"].as_str().unwrap().to_string()).collect();
        assert_eq!(texts[2], "[0:00] 쓰레드를 시작합니다. run 메소드를");
        assert_eq!(texts[3], "[0:01] join으로 기다려요.");
        assert_eq!(save(dir.path(), &mut store, "r1").unwrap()["existing"], true, "saving again finds the same note");
        assert!(save(dir.path(), &mut store, "../x").is_err());
    }
}
