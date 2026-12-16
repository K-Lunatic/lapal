//! Every note inside another shows as a card in it, and a card only ever stands for a note inside that one. Kept so
//! whenever notes are made, moved, deleted or restored, and checked once when the app starts.

use super::{blank_page, log_edit, now_ms, shown_pages, swift_now};
use crate::notes::NoteStore;
use anyhow::Result;
use serde_json::{json, Map, Value};
use std::path::Path;

/// Removes cards for notes that are not this note's live children (and second cards for the same child), and adds a
/// card at the end of the first page for each child without one. Removed cards keep their place in history (marked
/// deleted), like any deleted block. Returns what changed.
pub fn sync(notes: &Path, store: &mut NoteStore) -> Result<Value> {
    let all = store.list_notes()?;
    let mut removed = 0;
    let mut added = 0;
    for note in all.iter().filter(|n| n.deleted_at.is_none()) {
        let mut children: Vec<i64> = all.iter().filter(|c| c.parent_id == Some(note.id) && c.deleted_at.is_none()).map(|c| c.id).collect();
        children.sort_unstable();
        let pages = shown_pages(store, note.id)?;
        let mut shown: Vec<i64> = Vec::new();
        for page in &pages {
            for block in store.list_blocks(page.id)?.into_iter().filter(|b| b.kind == "page") {
                let Some(raw) = store.read_block(page.id, block.id)? else { continue };
                let Ok(Value::Object(mut body)) = serde_json::from_slice::<Value>(&raw) else { continue };
                if body.contains_key("deletedAt") { continue; }
                let target = body.get("pageID").and_then(Value::as_i64);
                if target.is_some_and(|t| children.contains(&t) && !shown.contains(&t)) {
                    shown.push(target.unwrap());
                    continue;
                }
                body.insert("deletedAt".into(), json!(swift_now()));
                store.update_block(page.id, block.id, Value::Object(body).to_string().as_bytes())?;
                log_edit(notes, note.id, page.id)?;
                removed += 1;
            }
        }
        let missing: Vec<i64> = children.iter().copied().filter(|c| !shown.contains(c)).collect();
        if missing.is_empty() { continue; }
        let page = match pages.first() {
            Some(page) => page.id,
            None => {
                let page = store.append_page(note.id, blank_page().as_bytes())?;
                store.mark_page_created(note.id, page, now_ms())?;
                page
            }
        };
        for child in missing {
            let card = Map::from_iter([("text".to_string(), json!("")), ("pageID".to_string(), json!(child)), ("createdAt".to_string(), json!(swift_now()))]);
            store.append_block(page, "page", Value::Object(card).to_string().as_bytes())?;
            added += 1;
        }
        log_edit(notes, note.id, page)?;
    }
    Ok(json!({"removed": removed, "added": added}))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cards(store: &NoteStore, note: i64) -> Vec<i64> {
        let mut out = Vec::new();
        for page in shown_pages(store, note).unwrap() {
            for block in store.list_blocks(page.id).unwrap().into_iter().filter(|b| b.kind == "page") {
                let body: Value = serde_json::from_slice(&store.read_block(page.id, block.id).unwrap().unwrap()).unwrap();
                if body.get("deletedAt").is_none() { out.push(body["pageID"].as_i64().unwrap()); }
            }
        }
        out
    }

    #[test]
    fn children_get_cards_and_strangers_lose_theirs() {
        let dir = tempfile::tempdir().unwrap();
        let notes = dir.path().join("notes");
        let mut store = NoteStore::open(&notes).unwrap();
        let course = store.create_child_note("자료구조", None).unwrap();
        let other = store.create_child_note("클라우드컴퓨팅", None).unwrap();
        let first = store.append_page(course, blank_page().as_bytes()).unwrap();
        let child = store.create_child_note("모음", Some(course)).unwrap();
        let card = |target: i64| json!({"text": "", "pageID": target}).to_string();
        store.append_block(first, "page", card(other).as_bytes()).unwrap();
        store.append_block(first, "page", card(child).as_bytes()).unwrap();
        store.append_block(first, "page", card(child).as_bytes()).unwrap();
        let changed = sync(&notes, &mut store).unwrap();
        assert_eq!(changed, json!({"removed": 2, "added": 0}), "the stranger and the second card go");
        assert_eq!(cards(&store, course), vec![child]);
        // A new child and a note without pages.
        let second = store.create_child_note("기말", Some(course)).unwrap();
        let inner = store.create_child_note("속", Some(other)).unwrap();
        sync(&notes, &mut store).unwrap();
        assert_eq!(cards(&store, course), vec![child, second]);
        assert_eq!(cards(&store, other), vec![inner]);
        // Moving a child out takes its card along.
        store.move_note(second, Some(other)).unwrap();
        sync(&notes, &mut store).unwrap();
        assert_eq!(cards(&store, course), vec![child]);
        assert_eq!(cards(&store, other), vec![inner, second]);
        assert_eq!(sync(&notes, &mut store).unwrap(), json!({"removed": 0, "added": 0}), "nothing to do the second time");
    }
}
