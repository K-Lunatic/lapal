//! Repositories: a note that gathers a course's notes (자료구조 → its 8 lecture notes), bound to a TLS course, so an
//! exam covers the notes in its scope together and Turtleneck can weigh the professor's emphasis across them.
//! Which notes are repositories is kept in `repositories.json` in the data folder.

use crate::notes::NoteStore;
use anyhow::{anyhow, bail, Result};
use serde_json::{json, Value};
use std::{fs, path::Path};

pub(crate) fn tools() -> Vec<Value> {
    vec![
        json!({"name": "list_repositories", "description": "Repositories: notes that gather a course's notes, with their TLS course, and the notes inside each (id, title, pages), to choose an exam's scope.",
            "inputSchema": {"type": "object", "properties": {}}}),
        json!({"name": "set_repository", "description": "Makes a note a repository for a course (or, with repository: false, an ordinary note again). course_id is a Turtleneck course id from its context.",
            "inputSchema": {"type": "object", "properties": {
                "note_id": {"type": "integer"}, "repository": {"type": "boolean"},
                "course_id": {"type": "string"}, "course_name": {"type": "string"}
            }, "required": ["note_id", "repository"]}}),
    ]
}

pub(crate) fn call(dir: &Path, store: &mut NoteStore, name: &str, args: &Value) -> Result<Value> {
    match name {
        "list_repositories" => list(dir, store),
        "set_repository" => {
            let note = super::int(args, "note_id")?;
            let on = args.get("repository").and_then(Value::as_bool).unwrap_or(true);
            let course = args.get("course_id").and_then(Value::as_str).unwrap_or("");
            let course_name = args.get("course_name").and_then(Value::as_str).unwrap_or("");
            set(dir, store, note, on, course, course_name)
        }
        _ => bail!("unknown tool {name}"),
    }
}

pub(super) fn load(dir: &Path) -> Result<Value> {
    match fs::read(dir.join("repositories.json")) {
        Ok(bytes) => Ok(serde_json::from_slice(&bytes)?),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(json!({})),
        Err(error) => Err(error.into()),
    }
}

pub fn set(dir: &Path, store: &NoteStore, note: i64, on: bool, course: &str, course_name: &str) -> Result<Value> {
    if !store.list_notes()?.iter().any(|n| n.id == note && n.deleted_at.is_none()) {
        bail!("no active note {note}");
    }
    if course.len() > 200 || course_name.len() > 300 {
        bail!("course id or name too long");
    }
    let mut data = load(dir)?;
    let map = data.as_object_mut().ok_or_else(|| anyhow!("repositories.json is not an object"))?;
    if on {
        map.insert(note.to_string(), json!({"courseId": course, "courseName": course_name}));
    } else {
        map.remove(&note.to_string());
    }
    let temporary = dir.join(format!("repositories.json.{}", std::process::id()));
    fs::write(&temporary, serde_json::to_vec_pretty(&data)?)?;
    #[cfg(unix)]
    fs::set_permissions(&temporary, <fs::Permissions as std::os::unix::fs::PermissionsExt>::from_mode(0o600))?;
    fs::rename(temporary, dir.join("repositories.json"))?;
    Ok(json!({"ok": true}))
}

pub fn course_of(dir: &Path, note: i64) -> Result<Option<String>> {
    Ok(load(dir)?[note.to_string()]["courseId"].as_str().filter(|c| !c.is_empty()).map(str::to_string))
}

/// Every active note below `note`, depth first.
pub fn descendants(store: &NoteStore, note: i64) -> Result<Vec<i64>> {
    let notes = store.list_notes()?;
    let mut found = Vec::new();
    let mut stack = vec![note];
    while let Some(parent) = stack.pop() {
        for child in notes.iter().filter(|n| n.parent_id == Some(parent) && n.deleted_at.is_none()) {
            found.push(child.id);
            stack.push(child.id);
        }
    }
    Ok(found)
}

/// Repositories that still exist, each with the notes inside.
pub fn list(dir: &Path, store: &NoteStore) -> Result<Value> {
    let data = load(dir)?;
    let notes = store.list_notes()?;
    let mut result = Vec::new();
    for (key, info) in data.as_object().into_iter().flatten() {
        let Ok(id) = key.parse::<i64>() else { continue };
        let Some(note) = notes.iter().find(|n| n.id == id && n.deleted_at.is_none()) else { continue };
        let inside: Vec<Value> = descendants(store, id)?.into_iter().filter_map(|child| {
            notes.iter().find(|n| n.id == child).map(|n| json!({"id": n.id, "title": n.title, "pages": n.page_count, "parentId": n.parent_id}))
        }).collect();
        result.push(json!({"id": id, "title": note.title, "courseId": info["courseId"], "courseName": info["courseName"], "notes": inside}));
    }
    Ok(json!({"repositories": result}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_repository_lists_its_notes_and_course() {
        let dir = std::env::temp_dir().join(format!("pn-repository-{}", std::process::id()));
        fs::create_dir_all(dir.join("notes")).unwrap();
        let store = NoteStore::open(&dir.join("notes")).unwrap();
        let repo = store.create_child_note("자료구조", None).unwrap();
        let week = store.create_child_note("1주차", Some(repo)).unwrap();
        let deeper = store.create_child_note("1주차 보충", Some(week)).unwrap();
        store.create_child_note("다른 과목", None).unwrap();
        set(&dir, &store, repo, true, "course-1", "자료구조 (8229)").unwrap();
        let listed = list(&dir, &store).unwrap();
        let ids: Vec<i64> = listed["repositories"][0]["notes"].as_array().unwrap().iter().map(|n| n["id"].as_i64().unwrap()).collect();
        assert_eq!(listed["repositories"][0]["courseId"], "course-1");
        assert!(ids.contains(&week) && ids.contains(&deeper) && ids.len() == 2);
        assert_eq!(course_of(&dir, repo).unwrap().as_deref(), Some("course-1"));
        set(&dir, &store, repo, false, "", "").unwrap();
        assert!(list(&dir, &store).unwrap()["repositories"].as_array().unwrap().is_empty());
        fs::remove_dir_all(dir).unwrap();
    }
}
