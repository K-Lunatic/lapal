//! A Model Context Protocol server over stdio, so assistants (Claude, Codex) can read and edit notes.
//! Writes go through the same store as the app, and every page changed is logged to `notes/mcp-edits.jsonl`,
//! which the running app watches to reload those pages (otherwise its next save would undo the edit).

use crate::notes::{BlockWrite, NoteStore, PageInfo};
use anyhow::{anyhow, bail, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Map, Value};
mod more;
mod browser;
mod ink;
mod exam_quality;
pub mod turtleneck;
pub mod calendar;
pub mod deadlines;
pub mod cards;
pub mod transcripts;
pub mod repository;
pub mod concepts;

use std::{
    io::{BufRead, Write},
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

/// Kinds an assistant may write; `page`, `embed` and `table` blocks are made in the app.
pub(crate) const WRITABLE: [&str; 10] = ["paragraph", "heading1", "heading2", "heading3", "bullet", "numbered", "todo", "quote", "code", "divider"];
/// Per-character timing kept for replay; it no longer matches once an assistant rewrites the text.
const TIMING: [&str; 8] = ["charTimes", "charStarts", "ghosts", "timeBase", "prefixTimes", "typedPrefix", "previousKind", "session"];
/// Seconds from 1970 to 2001, where Swift's `Date` counts from.
pub(crate) const SWIFT_EPOCH: f64 = 978_307_200.0;

pub fn run(dir: &Path) -> Result<()> {
    let stdin = std::io::stdin();
    let mut out = std::io::stdout();
    for line in stdin.lock().lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let reply = match serde_json::from_str::<Value>(&line) {
            Ok(message) => handle(dir, &message),
            Err(error) => Some(json!({"jsonrpc": "2.0", "id": null, "error": {"code": -32700, "message": error.to_string()}})),
        };
        if let Some(reply) = reply {
            writeln!(out, "{reply}")?;
            out.flush()?;
        }
    }
    Ok(())
}

fn handle(dir: &Path, message: &Value) -> Option<Value> {
    let id = message.get("id")?.clone(); // notifications get no reply
    let params = message.get("params").cloned().unwrap_or(json!({}));
    let result = match message.get("method").and_then(Value::as_str).unwrap_or("") {
        "initialize" => Ok(json!({
            "protocolVersion": params.get("protocolVersion").and_then(Value::as_str).unwrap_or("2025-06-18"),
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "lapal", "version": env!("CARGO_PKG_VERSION")},
            "instructions": "Lapal: a note is a list of pages (blank paper, or a PDF/image page); each page holds text blocks. \
                Notes nest inside notes. Recordings belong to a note and carry an on-device transcript. \
                Find notes with list_notes or search, read them with read_note (it gives page and block ids), then edit. \
                Draw and type on pages with read_page_ink, draw_strokes and add_page_text. Control the running Mac recorder \
                with control_recording; analyze lectures with list_recordings, search_recordings and read_transcript. \
                Make Turtleneck exams from a note: import_to_turtleneck (with the user's consent), then turtleneck_study events; the student sits them from the note's Exams button and each new exam opens in the app by itself. \
                Prefer direct MCP operations over screen automation: read and edit notes, pages, blocks, ink, recordings, transcripts, repositories and Turtleneck through their MCP tools without requesting a screenshot or accessibility tree. Use the visible UI only when the user asks for visual confirmation or when no direct MCP operation exists. For visible UI work, follow the durable action protocol: reacquire the current state immediately before an action, perform exactly one mutation, then verify the resulting state before continuing; never reuse stale element indexes after a UI update, rebuild, reload or capture error. Batch independent read-only calls, but serialize mutations. If a state read or capture fails, reacquire state once and retry only after confirming the app is stable. The browser_* tools return a post-action snapshot so a second blind read is normally unnecessary. \
                Open, read and use web pages in the app's own browser tabs with browser_open, browser_read, browser_click and browser_fill (never TLS: use Turtleneck). Deleting a note or page puts it in \
                Recently Deleted (restorable); delete_recording and permanent note deletion cannot be undone. \
                Edits show in the open app within a second or two.",
        })),
        "ping" => Ok(json!({})),
        "tools/list" => Ok(json!({"tools": tools()})),
        "tools/call" => {
            let name = params.get("name").and_then(Value::as_str).unwrap_or("");
            let arguments = params.get("arguments").cloned().unwrap_or(json!({}));
            Ok(match call(dir, name, &arguments) {
                Ok(value) => json!({"content": [{"type": "text", "text": value.to_string()}]}),
                Err(error) => json!({"content": [{"type": "text", "text": format!("Error: {error:#}")}], "isError": true}),
            })
        }
        method => Err(json!({"code": -32601, "message": format!("unknown method {method}")})),
    };
    Some(match result {
        Ok(result) => json!({"jsonrpc": "2.0", "id": id, "result": result}),
        Err(error) => json!({"jsonrpc": "2.0", "id": id, "error": error}),
    })
}

fn tools() -> Value {
    let kinds = json!({"type": "string", "enum": WRITABLE, "description": "Block kind; default paragraph"});
    let new_block = json!({"type": "object", "properties": {
        "text": {"type": "string"}, "kind": kinds, "checked": {"type": "boolean", "description": "For todo blocks"}
    }, "required": ["text"]});
    json!([
        {"name": "list_notes", "description": "All notes: id, title, parent note id, page count. Notes in Recently Deleted only with include_deleted (they carry deleted: true).",
         "inputSchema": {"type": "object", "properties": {"include_deleted": {"type": "boolean"}}}},
        {"name": "search", "description": "Pages whose typed text or recognized text (PDF, images, handwriting) contains the query. Case is ignored for ASCII only.",
         "inputSchema": {"type": "object", "properties": {"query": {"type": "string"}}, "required": ["query"]}},
        {"name": "read_note", "description": "A note's pages in order, each with its blocks (id, kind, text) and, for PDF/image/handwritten pages, the recognized page text. Paged: use offset and limit for long notes.",
         "inputSchema": {"type": "object", "properties": {
            "note_id": {"type": "integer"},
            "offset": {"type": "integer", "description": "First page index (from 0); default 0"},
            "limit": {"type": "integer", "description": "Pages to return, 1–50; default 20"},
            "include_page_text": {"type": "boolean", "description": "Include recognized page text; default true"}
         }, "required": ["note_id"]}},
        {"name": "add_blocks", "description": "Adds text blocks to a page, at the end or after a given block. Without page_id, adds a new blank page at the end of the note and writes there.",
         "inputSchema": {"type": "object", "properties": {
            "note_id": {"type": "integer"},
            "page_id": {"type": "integer"},
            "after_block_id": {"type": "integer", "description": "Insert after this block; default: at the end"},
            "blocks": {"type": "array", "items": new_block, "minItems": 1}
         }, "required": ["note_id", "blocks"]}},
        {"name": "update_block", "description": "Changes a block's text, kind or checked state.",
         "inputSchema": {"type": "object", "properties": {
            "page_id": {"type": "integer"}, "block_id": {"type": "integer"},
            "text": {"type": "string"}, "kind": kinds, "checked": {"type": "boolean"}
         }, "required": ["page_id", "block_id"]}},
        {"name": "delete_block", "description": "Deletes a block. It stays in the note's history, so a recording replay still shows it until now.",
         "inputSchema": {"type": "object", "properties": {"page_id": {"type": "integer"}, "block_id": {"type": "integer"}}, "required": ["page_id", "block_id"]}},
        {"name": "create_note", "description": "Creates a note with one blank page, optionally inside another note. Returns its id and page id.",
         "inputSchema": {"type": "object", "properties": {"title": {"type": "string"}, "parent_id": {"type": "integer"}}, "required": ["title"]}},
        {"name": "rename_note", "description": "Renames a note.",
         "inputSchema": {"type": "object", "properties": {"note_id": {"type": "integer"}, "title": {"type": "string"}}, "required": ["note_id", "title"]}},
    ]).as_array().unwrap().iter().cloned().chain(more::tools()).chain(ink::tools()).chain(turtleneck::tools()).chain(calendar::tools()).chain(repository::tools()).chain(concepts::tools()).chain(browser::tools()).chain(transcripts::tools()).collect()
}

fn call(dir: &Path, name: &str, args: &Value) -> Result<Value> {
    let notes = &dir.join("notes");
    let mut store = NoteStore::open(notes)?;
    let deleted_too = flag(args, "include_deleted");
    let result = match name {
        "list_notes" => Ok(Value::Array(store.list_notes()?.into_iter().filter(|note| deleted_too || note.deleted_at.is_none())
            .map(|note| {
                let mut value = json!({"id": note.id, "title": note.title, "parent_id": note.parent_id, "pages": note.page_count});
                if note.deleted_at.is_some() { value["deleted"] = json!(true); }
                value
            })
            .collect())),
        "search" => {
            let query = string(args, "query")?;
            if query.trim().is_empty() {
                bail!("query is empty");
            }
            let titles = store.list_notes()?;
            let mut hits = Vec::new();
            let mut pages: Option<(i64, Vec<PageInfo>)> = None;
            for (note, page) in store.search_text(&query)?.into_iter().take(100) {
                if pages.as_ref().map(|(id, _)| *id) != Some(note) {
                    pages = Some((note, shown_pages(&store, note)?));
                }
                let index = pages.as_ref().and_then(|(_, list)| list.iter().position(|p| p.id == page));
                let title = titles.iter().find(|n| n.id == note).map(|n| n.title.clone());
                hits.push(json!({"note_id": note, "note_title": title, "page_id": page, "page_index": index}));
            }
            Ok(Value::Array(hits))
        }
        "read_note" => {
            let note = int(args, "note_id")?;
            let title = store.list_notes()?.into_iter().find(|n| n.id == note).ok_or_else(|| anyhow!("no note {note}"))?.title;
            let offset = args.get("offset").and_then(Value::as_u64).unwrap_or(0) as usize;
            let limit = args.get("limit").and_then(Value::as_u64).unwrap_or(20).clamp(1, 50) as usize;
            let with_text = args.get("include_page_text").and_then(Value::as_bool).unwrap_or(true);
            let all = shown_pages(&store, note)?;
            let mut pages = Vec::new();
            for (index, page) in all.iter().enumerate().skip(offset).take(limit) {
                pages.push(read_page(&store, note, index, page, with_text)?);
            }
            Ok(json!({"note_id": note, "title": title, "page_count": all.len(), "offset": offset, "pages": pages}))
        }
        "add_blocks" => {
            let note = int(args, "note_id")?;
            let page = match args.get("page_id").and_then(Value::as_i64) {
                Some(page) => {
                    if !shown_pages(&store, note)?.iter().any(|p| p.id == page) {
                        bail!("page {page} is not in note {note}");
                    }
                    page
                }
                None => {
                    let page = store.append_page(note, blank_page().as_bytes())?;
                    store.mark_page_created(note, page, now_ms())?;
                    page
                }
            };
            let after = args.get("after_block_id").and_then(Value::as_i64);
            let mut added = Vec::new();
            for block in args.get("blocks").and_then(Value::as_array).ok_or_else(|| anyhow!("blocks is required"))? {
                let kind = kind(block)?.unwrap_or("paragraph");
                added.push((kind.to_string(), new_content(kind, &string(block, "text")?, block.get("checked").and_then(Value::as_bool))));
            }
            let count = added.len();
            let ids = rewrite(&mut store, page, |rows| {
                let at = match after {
                    Some(after) => rows.iter().position(|row| row.id == Some(after)).map(|i| i + 1).ok_or_else(|| anyhow!("no block {after} on page {page}"))?,
                    None => rows.iter().rposition(|row| row.kind != "ink").map_or(0, |i| i + 1),
                };
                for (offset, (kind, content)) in added.into_iter().enumerate() {
                    rows.insert(at + offset, BlockWrite { id: None, kind, content });
                }
                Ok(at)
            })?;
            log_edit(notes, note, page)?;
            Ok(json!({"page_id": page, "block_ids": ids.1[ids.0..ids.0 + count]}))
        }
        "update_block" | "delete_block" => {
            let page = int(args, "page_id")?;
            let block = int(args, "block_id")?;
            let note = store.page_note(page)?.ok_or_else(|| anyhow!("no page {page}"))?;
            let new_kind = kind(args)?;
            rewrite(&mut store, page, |rows| {
                let row = rows.iter_mut().find(|row| row.id == Some(block)).ok_or_else(|| anyhow!("no block {block} on page {page}"))?;
                if !WRITABLE.contains(&row.kind.as_str()) {
                    bail!("{} blocks are edited in the app", row.kind);
                }
                let mut body = match serde_json::from_str::<Value>(&row.content) {
                    Ok(Value::Object(body)) => body,
                    _ => Map::from_iter([("text".to_string(), json!(row.content))]), // plain-text rows from before JSON
                };
                if name == "delete_block" {
                    body.insert("deletedAt".into(), json!(swift_now()));
                } else {
                    if let Some(text) = args.get("text").and_then(Value::as_str) {
                        body.insert("text".into(), json!(text));
                        for key in TIMING {
                            body.remove(key);
                        }
                    }
                    if let Some(kind) = new_kind {
                        if kind != row.kind {
                            body.insert("kindAt".into(), json!(swift_now()));
                            body.insert("previousKind".into(), json!(row.kind));
                            row.kind = kind.to_string();
                        }
                    }
                    if let Some(checked) = args.get("checked").and_then(Value::as_bool) {
                        body.insert("checked".into(), json!(checked));
                        if checked { body.insert("checkedAt".into(), json!(swift_now())); } else { body.remove("checkedAt"); }
                    }
                }
                row.content = Value::Object(body).to_string();
                Ok(0)
            })?;
            log_edit(notes, note, page)?;
            Ok(json!({"ok": true}))
        }
        "create_note" => {
            let title = string(args, "title")?;
            let note = store.create_child_note(&title, args.get("parent_id").and_then(Value::as_i64))?;
            let page = store.append_page(note, blank_page().as_bytes())?;
            store.mark_page_created(note, page, now_ms())?;
            log_edit(notes, note, page)?;
            Ok(json!({"note_id": note, "page_id": page}))
        }
        "rename_note" => {
            let note = int(args, "note_id")?;
            store.rename_note(note, &string(args, "title")?)?;
            log_edit(notes, note, 0)?;
            Ok(json!({"ok": true}))
        }
        "read_page_ink" | "draw_strokes" | "erase_strokes" | "add_page_text" | "update_page_text" | "delete_page_text" => ink::call(notes, &mut store, name, args),
        "import_to_turtleneck" | "turtleneck_study" | "list_note_exams" | "list_turtleneck_exams" | "list_tls_materials"
        | "import_tls_material" => turtleneck::call(dir, &mut store, name, args),
        "get_course_concepts" | "save_emphasized_concepts" | "set_concept_level" | "link_concepts" => concepts::call(dir, &mut store, name, args),
        "list_repositories" | "set_repository" => repository::call(dir, &mut store, name, args),
        "browser_tabs" | "browser_open" | "browser_read" | "browser_click" | "browser_fill" | "browser_back" | "browser_close" => browser::call(dir, name, args),
        "list_calendar" | "add_calendar_event" | "remove_calendar_event" | "mark_assignment_handled" => calendar::call(dir, name, args),
        "save_transcript_note" => transcripts::save(dir, &mut store, &string(args, "recording_id")?),
        _ => more::call(dir, &mut store, name, args),
    }?;
    // Notes inside notes show as cards in them, however they got there.
    if matches!(name, "create_note" | "move_note" | "delete_note" | "restore_note" | "import_tls_material" | "add_subpage_card") {
        cards::sync(notes, &mut store)?;
    }
    Ok(result)
}

/// Pages the app shows, in order.
pub(crate) fn shown_pages(store: &NoteStore, note: i64) -> Result<Vec<PageInfo>> {
    Ok(store.list_pages(note)?.into_iter().filter(|page| page.deleted_at.is_none()).collect())
}

pub(crate) fn read_page(store: &NoteStore, note: i64, index: usize, page: &PageInfo, with_text: bool) -> Result<Value> {
    let kind = match page.mime_type.as_deref() {
        Some("application/pdf") => "pdf",
        Some(mime) if mime.starts_with("image/") => "image",
        _ => "blank",
    };
    let mut blocks = Vec::new();
    let mut page_text = None;
    let mut handwriting = false;
    for row in store.dump_blocks(page.id)? {
        let bytes = STANDARD.decode(&row.content)?;
        let content = String::from_utf8_lossy(&bytes);
        match row.kind.as_str() {
            "pagetext" => page_text = Some(content.into_owned()),
            "ink" => handwriting = serde_json::from_str::<Value>(&content).ok().and_then(|doc| doc.get("strokes").and_then(Value::as_array)
                .map(|strokes| strokes.iter().any(|s| s.get("erasedAt").is_none_or(Value::is_null)))).unwrap_or(false),
            kind => {
                let body = serde_json::from_str::<Value>(&content).ok().filter(Value::is_object);
                if body.as_ref().is_some_and(|b| !b.get("deletedAt").unwrap_or(&Value::Null).is_null()) {
                    continue;
                }
                let mut block = json!({"id": row.id, "kind": kind});
                match &body {
                    Some(body) => {
                        block["text"] = body.get("text").cloned().unwrap_or(json!(""));
                        if kind == "embed" {
                            if let Some(asset) = body.get("text").and_then(Value::as_str).and_then(|s|s.strip_prefix("asset:")) {
                                block["media_asset"] = json!(asset);
                            }
                        }
                        if kind == "todo" { block["checked"] = body.get("checked").cloned().unwrap_or(json!(false)); }
                        if kind == "page" { block["opens_note_id"] = body.get("pageID").cloned().unwrap_or(Value::Null); }
                        if let Some(rows) = body.get("cells").and_then(Value::as_array) {
                            block["cells"] = rows.iter().map(|row| row.as_array().map(|cells| cells.iter()
                                .map(|cell| cell.get("text").cloned().unwrap_or(json!(""))).collect::<Vec<_>>()).unwrap_or_default()).collect();
                        }
                    }
                    None => block["text"] = json!(content),
                }
                blocks.push(block);
            }
        }
    }
    let mut value = json!({"index": index, "page_id": page.id, "kind": kind, "blocks": blocks});
    // A blank page keeps its handwriting as the page body; PDF and image pages in an `ink` block.
    if kind == "blank" {
        let body = store.read_page(note, page.id)?.unwrap_or_default();
        handwriting = serde_json::from_slice::<Value>(&body).ok().and_then(|doc| doc.get("strokes").and_then(Value::as_array)
            .map(|strokes| strokes.iter().any(|s| s.get("erasedAt").is_none_or(Value::is_null)))).unwrap_or(false);
    }
    if handwriting {
        value["has_handwriting"] = json!(true);
    }
    if with_text {
        if let Some(text) = page_text.filter(|text| !text.trim().is_empty()) {
            value["page_text"] = json!(text);
        }
    }
    Ok(value)
}

/// Lets `change` edit a page's blocks (recognized text left alone), then saves them in one go. Returns what
/// `change` returned and the block ids in order.
pub(crate) fn rewrite(store: &mut NoteStore, page: i64, change: impl FnOnce(&mut Vec<BlockWrite>) -> Result<usize>) -> Result<(usize, Vec<i64>)> {
    let mut rows = Vec::new();
    for row in store.dump_blocks(page)? {
        if row.kind == "pagetext" {
            continue;
        }
        let content = String::from_utf8(STANDARD.decode(&row.content)?).map_err(|_| anyhow!("block {} is not text", row.id))?;
        rows.push(BlockWrite { id: Some(row.id), kind: row.kind, content });
    }
    let result = change(&mut rows)?;
    Ok((result, store.sync_blocks(page, &rows)?))
}

/// Tells the app which page changed (`page` 0: the note itself, e.g. its title).
pub(crate) fn log_edit(notes: &Path, note: i64, page: i64) -> Result<()> {
    log_line(notes, json!({"note": note, "page": page}))
}

pub(crate) fn log_line(notes: &Path, line: Value) -> Result<()> {
    let mut file = std::fs::OpenOptions::new().create(true).append(true).open(edits_path(notes))?;
    writeln!(file, "{line}")?;
    Ok(())
}

pub(crate) fn flag(args: &Value, key: &str) -> bool {
    args.get(key).and_then(Value::as_bool).unwrap_or(false)
}

pub fn edits_path(notes: &Path) -> PathBuf {
    notes.join("mcp-edits.jsonl")
}

fn new_content(kind: &str, text: &str, checked: Option<bool>) -> String {
    let mut body = json!({"text": text, "createdAt": swift_now()});
    if kind == "todo" {
        body["checked"] = json!(checked.unwrap_or(false));
    }
    body.to_string()
}

pub(crate) fn blank_page() -> String {
    json!({"version": 1, "kind": "ink", "width": 1024.0, "height": 1365.0, "strokes": []}).to_string()
}

pub(crate) fn kind(args: &Value) -> Result<Option<&str>> {
    match args.get("kind").and_then(Value::as_str) {
        Some(kind) if !WRITABLE.contains(&kind) => bail!("kind must be one of {}", WRITABLE.join(", ")),
        kind => Ok(kind),
    }
}

pub(crate) fn int(args: &Value, key: &str) -> Result<i64> {
    args.get(key).and_then(Value::as_i64).ok_or_else(|| anyhow!("{key} (integer) is required"))
}

pub(crate) fn string(args: &Value, key: &str) -> Result<String> {
    args.get(key).and_then(Value::as_str).map(str::to_string).ok_or_else(|| anyhow!("{key} (string) is required"))
}

pub(crate) fn now_ms() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as i64)
}

pub(crate) fn swift_now() -> f64 {
    now_ms() as f64 / 1000.0 - SWIFT_EPOCH
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn edits_round_trip_and_are_logged() {
        let dir = tempfile::tempdir().unwrap();
        let notes = dir.path().join("notes");
        let made = call(dir.path(), "create_note", &json!({"title": "T"})).unwrap();
        let (note, page) = (made["note_id"].as_i64().unwrap(), made["page_id"].as_i64().unwrap());
        let added = call(dir.path(), "add_blocks", &json!({"note_id": note, "page_id": page,
            "blocks": [{"text": "a"}, {"text": "b", "kind": "todo"}]})).unwrap();
        let ids: Vec<i64> = added["block_ids"].as_array().unwrap().iter().map(|id| id.as_i64().unwrap()).collect();
        call(dir.path(), "add_blocks", &json!({"note_id": note, "page_id": page, "after_block_id": ids[0], "blocks": [{"text": "between"}]})).unwrap();
        call(dir.path(), "update_block", &json!({"page_id": page, "block_id": ids[1], "checked": true})).unwrap();
        call(dir.path(), "delete_block", &json!({"page_id": page, "block_id": ids[0]})).unwrap();
        assert!(call(dir.path(), "add_blocks", &json!({"note_id": note, "page_id": page, "blocks": [{"text": "x", "kind": "table"}]})).is_err());
        let read = call(dir.path(), "read_note", &json!({"note_id": note})).unwrap();
        let texts: Vec<&str> = read["pages"][0]["blocks"].as_array().unwrap().iter().map(|b| b["text"].as_str().unwrap()).collect();
        assert_eq!(texts, ["between", "b"]);
        assert_eq!(read["pages"][0]["blocks"][1]["checked"], json!(true));
        assert_eq!(std::fs::read_to_string(edits_path(&notes)).unwrap().lines().count(), 5);
    }

    #[test]
    fn media_is_an_element_and_subpage_is_linked() {
        let dir = tempfile::tempdir().unwrap();
        let made = call(dir.path(),"create_note",&json!({"title":"Lecture"})).unwrap();
        let (note,page) = (made["note_id"].as_i64().unwrap(),made["page_id"].as_i64().unwrap());
        let gif = dir.path().join("animation.gif");
        std::fs::write(&gif,hex::decode("47494638396101000100800000ffffff00000021f90401000000002c00000000010001000002024401003b").unwrap()).unwrap();
        let media = call(dir.path(),"add_media_block",&json!({"note_id":note,"page_id":page,"path":gif})).unwrap();
        let fake = dir.path().join("fake.png");
        std::fs::write(&fake,b"not really an image").unwrap();
        assert!(call(dir.path(),"add_media_block",&json!({"note_id":note,"page_id":page,"path":fake})).is_err());
        let second = call(dir.path(),"add_media_block",&json!({"note_id":note,"page_id":page,"path":gif})).unwrap();
        assert_eq!(media["asset"],second["asset"]);
        assert_eq!(std::fs::read_dir(dir.path().join("notes/assets")).unwrap().count(),1);
        let sub = call(dir.path(),"add_subpage_card",&json!({"note_id":note,"page_id":page,"title":"Explanation"})).unwrap();
        assert!(call(dir.path(),"add_web_embed",&json!({"note_id":note,"page_id":page,"url":"javascript:alert(1)"})).is_err());
        call(dir.path(),"add_web_embed",&json!({"note_id":note,"page_id":page,"url":"https://example.com/diagram"})).unwrap();
        let read = call(dir.path(),"read_note",&json!({"note_id":note})).unwrap();
        assert_eq!(read["pages"][0]["blocks"][0]["kind"],"embed");
        assert_eq!(read["pages"][0]["blocks"][2]["opens_note_id"],sub["child_note_id"]);
    }
}
