//! MCP tools beyond reading and writing blocks: organising notes and pages, importing and exporting files, and
//! recordings with their transcripts.

use super::{blank_page, flag, int, log_edit, log_line, now_ms, read_page, rewrite, shown_pages, string, swift_now, SWIFT_EPOCH};
use crate::notes::NoteStore;
use anyhow::{anyhow, bail, Result};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde_json::{json, Map, Value};
use std::{
    fs,
    io::Read,
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

pub fn tools() -> Vec<Value> {
    let id = json!({"type": "integer"});
    let recording = json!({"type": "string", "description": "Recording id (a UUID) from list_recordings"});
    let tools = json!([
        {"name": "move_note", "description": "Puts a note inside another note, or at the top level when parent_id is left out.",
         "inputSchema": {"type": "object", "properties": {"note_id": id, "parent_id": id}, "required": ["note_id"]}},
        {"name": "delete_note", "description": "Moves a note and the notes inside it to Recently Deleted (restore_note brings them back). With permanent: true, deletes a note that is already in Recently Deleted for good, with its pages and files.",
         "inputSchema": {"type": "object", "properties": {"note_id": id, "permanent": {"type": "boolean"}}, "required": ["note_id"]}},
        {"name": "restore_note", "description": "Brings a note back from Recently Deleted.",
         "inputSchema": {"type": "object", "properties": {"note_id": id}, "required": ["note_id"]}},
        {"name": "add_page", "description": "Adds a blank page at the end of a note. Returns its page id.",
         "inputSchema": {"type": "object", "properties": {"note_id": id}, "required": ["note_id"]}},
        {"name":"list_pages","description":"Full page metadata, including rotation, storage kind, MIME type and shared PDF page index. Deleted pages are included only with include_deleted.",
         "inputSchema":{"type":"object","properties":{"note_id":id,"include_deleted":{"type":"boolean"}},"required":["note_id"]}},
        {"name":"export_page_file","description":"Copy a page's original backing bytes to a new local path. Shared PDF pages export their common PDF file; inspect pdf_page from list_pages. Never overwrites an existing file.",
         "inputSchema":{"type":"object","properties":{"note_id":id,"page_id":id,"path":{"type":"string"}},"required":["note_id","page_id","path"]}},
        {"name":"add_media_block","description":"Store a local generated image, animation GIF, or MP4/WebM video by hash and insert it as an element on an existing page, not a new page. API clients can pass their downloaded result file. Max 100 MiB for images or 2 GiB for videos.",
         "inputSchema":{"type":"object","properties":{"note_id":id,"page_id":id,"path":{"type":"string","description":"Absolute local media path"}},"required":["note_id","page_id","path"]}},
        {"name":"add_web_embed","description":"Insert an HTTPS animation or web page as an embed element. It needs network access to display and is linked, not bundled, by HTML export.",
         "inputSchema":{"type":"object","properties":{"note_id":id,"page_id":id,"url":{"type":"string"}},"required":["note_id","page_id","url"]}},
        {"name":"add_subpage_card","description":"Insert a rounded subpage card on an existing page. Give title to create a child note, or child_note_id to link an existing direct child.",
         "inputSchema":{"type":"object","properties":{"note_id":id,"page_id":id,"title":{"type":"string"},"child_note_id":id},"required":["note_id","page_id"]}},
        {"name": "delete_page", "description": "Deletes a page (kept for replays and restore_page).",
         "inputSchema": {"type": "object", "properties": {"note_id": id, "page_id": id}, "required": ["note_id", "page_id"]}},
        {"name": "restore_page", "description": "Brings back a deleted page.",
         "inputSchema": {"type": "object", "properties": {"note_id": id, "page_id": id}, "required": ["note_id", "page_id"]}},
        {"name": "move_page", "description": "Moves a page to a zero-based position in this or another note.",
         "inputSchema": {"type": "object", "properties": {"note_id": id, "page_id": id, "to_note_id": id, "position": id}, "required": ["note_id", "page_id", "to_note_id", "position"]}},
        {"name": "rotate_page", "description": "Rotates a PDF or image page 90 degrees right. Refuses pages with active handwriting.",
         "inputSchema": {"type": "object", "properties": {"note_id": id, "page_id": id}, "required": ["note_id", "page_id"]}},
        {"name": "import_file", "description": "Adds PDF, image, Office or HWPX files from this Mac to a note. Office files need LibreOffice.",
         "inputSchema": {"type": "object", "properties": {"note_id": id, "path": {"type": "string", "description": "Absolute path"}}, "required": ["note_id", "path"]}},
        {"name": "export_note_pdf", "description": "Writes a note as one PDF (pages, typed text and handwriting) to a path on this Mac.",
         "inputSchema": {"type": "object", "properties": {"note_id": id, "path": {"type": "string", "description": "Absolute path ending in .pdf"}}, "required": ["note_id", "path"]}},
        {"name":"export_note_html","description":"Export a note and its subpages as HTML with a sibling .assets folder. Local images, GIF animations, MP4/WebM video, PDF backgrounds, text and handwriting are included. Never overwrites existing output.",
         "inputSchema":{"type":"object","properties":{"note_id":id,"path":{"type":"string","description":"Absolute new path ending in .html"}},"required":["note_id","path"]}},
        {"name":"export_study_source","description":"Write a Turtleneck source-document v1 JSON from note text, page OCR, and timed recording transcripts. Uses sourceId local_files; importing it into Turtleneck still requires that tool's consent.",
         "inputSchema":{"type":"object","properties":{"note_id":id,"path":{"type":"string","description":"Absolute path ending in .json"},"course_id":{"type":"string","description":"Verified Turtleneck course ID, or omit"}},"required":["note_id","path"]}},
        {"name": "move_blocks", "description": "Moves blocks, in the order given, to after a block on a page (or its end): another page, or the same page to reorder. Moved off a page, a block stays in that page's history for replays.",
         "inputSchema": {"type": "object", "properties": {
            "page_id": id, "block_ids": {"type": "array", "items": id, "minItems": 1},
            "to_page_id": id, "after_block_id": {"type": "integer", "description": "Default: the end of the page"}
         }, "required": ["page_id", "block_ids", "to_page_id"]}},
        {"name": "list_recordings", "description": "Recordings, newest first: id, note it belongs to, start time (local), length, transcript line count and audio file paths.",
         "inputSchema": {"type": "object", "properties": {"note_id": {"type": "integer", "description": "Only this note's recordings"}}}},
        {"name": "read_transcript", "description": "A recording's transcript lines with their times (seconds from the start, and the clock time). Optionally only from..to seconds.",
         "inputSchema": {"type": "object", "properties": {"recording_id": recording, "from": {"type": "number"}, "to": {"type": "number"}}, "required": ["recording_id"]}},
        {"name": "read_recording", "description": "Full recording metadata, including segments, transcript, and emphasis markers. Does not load audio bytes.",
         "inputSchema": {"type":"object","properties":{"recording_id":recording},"required":["recording_id"]}},
        {"name":"control_recording","description":"Start, stop, or mark a recording through the running Mac app's recorder without UI control. Requires the app to be open; waits for acknowledgement. A start command can specify note_id.",
         "inputSchema":{"type":"object","properties":{"action":{"type":"string","enum":["start","stop","mark"]},"note_id":id,"note":{"type":"string"}},"required":["action"]}},
        {"name": "add_recording_marker", "description": "Mark an emphasized moment in a finished recording at seconds from its start.",
         "inputSchema":{"type":"object","properties":{"recording_id":recording,"seconds":{"type":"number"},"note":{"type":"string"}},"required":["recording_id","seconds","note"]}},
        {"name": "add_transcript_lines", "description": "Append locally supplied timed transcript lines to a finished recording; does not perform recognition.",
         "inputSchema":{"type":"object","properties":{"recording_id":recording,"lines":{"type":"array","items":{"type":"object","properties":{"start":{"type":"number"},"end":{"type":"number"},"text":{"type":"string"}},"required":["start","end","text"]},"minItems":1}},"required":["recording_id","lines"]}},
        {"name": "correct_transcript", "description": "Correct existing transcript lines after checking the audio/context. Keeps timestamps, records a revision, and streams the edit into the app.",
         "inputSchema":{"type":"object","properties":{"recording_id":recording,"lines":{"type":"array","items":{"type":"object","properties":{"index":{"type":"integer"},"text":{"type":"string"}},"required":["index","text"]},"minItems":1}},"required":["recording_id","lines"]}},
        {"name": "search_recordings", "description": "Transcript lines across all recordings that contain the query (case ignored).",
         "inputSchema": {"type": "object", "properties": {"query": {"type": "string"}}, "required": ["query"]}},
        {"name": "move_recording", "description": "Attaches a recording to another note (its pages replay with it), or to none when note_id is left out.",
         "inputSchema": {"type": "object", "properties": {"recording_id": recording, "note_id": id}, "required": ["recording_id"]}},
        {"name": "delete_recording", "description": "Deletes a recording's audio and transcript for good. What was written during it stays in the note.",
         "inputSchema": {"type": "object", "properties": {"recording_id": recording}, "required": ["recording_id"]}},
    ]);
    tools.as_array().cloned().unwrap_or_default()
}

pub fn call(dir: &Path, store: &mut NoteStore, name: &str, args: &Value) -> Result<Value> {
    let notes = &dir.join("notes");
    let ok = json!({"ok": true});
    match name {
        "move_note" => {
            let note = int(args, "note_id")?;
            store.move_note(note, args.get("parent_id").and_then(Value::as_i64))?;
            log_edit(notes, note, 0)?;
            Ok(ok)
        }
        "delete_note" | "restore_note" => {
            let note = int(args, "note_id")?;
            if name == "restore_note" {
                store.mark_note_deleted(note, None)?;
            } else if flag(args, "permanent") {
                let found = store.list_notes()?.into_iter().find(|n| n.id == note).ok_or_else(|| anyhow!("no note {note}"))?;
                if found.deleted_at.is_none() {
                    bail!("note {note} is not in Recently Deleted: delete it without permanent first");
                }
                store.delete_note(note)?;
            } else {
                store.mark_note_deleted(note, Some(now_ms()))?;
            }
            log_edit(notes, note, 0)?;
            Ok(ok)
        }
        "add_page" => {
            let note = int(args, "note_id")?;
            let page = store.append_page(note, blank_page().as_bytes())?;
            store.mark_page_created(note, page, now_ms())?;
            log_edit(notes, note, page)?;
            Ok(json!({"page_id": page}))
        }
        "list_pages" => {
            let note = int(args,"note_id")?;
            if !store.list_notes()?.iter().any(|n|n.id==note) { bail!("no note {note}"); }
            let pages = store.list_pages(note)?.into_iter().filter(|p|flag(args,"include_deleted") || p.deleted_at.is_none()).collect::<Vec<_>>();
            Ok(serde_json::to_value(pages)?)
        }
        "export_page_file" => {
            let (note,page) = (int(args,"note_id")?,int(args,"page_id")?);
            if !shown_pages(store,note)?.iter().any(|p|p.id==page) { bail!("page {page} is not visible in note {note}"); }
            let path = PathBuf::from(string(args,"path")?);
            if !path.is_absolute() || path.exists() { bail!("path must be absolute and not already exist"); }
            store.copy_page(note,page,&path)?;
            Ok(json!({"path":path,"bytes":fs::metadata(&path)?.len()}))
        }
        "add_media_block" => {
            let (note,page) = (int(args,"note_id")?,int(args,"page_id")?);
            if !shown_pages(store,note)?.iter().any(|p|p.id==page) { bail!("page {page} is not visible in note {note}"); }
            let path = PathBuf::from(string(args,"path")?);
            if !path.is_absolute() { bail!("path must be absolute"); }
            let asset = store.import_media(&path)?;
            let block = store.append_block(page,"embed",json!({"text":format!("asset:{asset}"),"createdAt":swift_now()}).to_string().as_bytes())?;
            log_edit(notes,note,page)?;
            Ok(json!({"block_id":block,"asset":asset}))
        }
        "add_web_embed" => {
            let (note,page) = (int(args,"note_id")?,int(args,"page_id")?);
            if !shown_pages(store,note)?.iter().any(|p|p.id==page) { bail!("page {page} is not visible in note {note}"); }
            let url = string(args,"url")?;
            let host = url.strip_prefix("https://").and_then(|rest|rest.split(['/', '?', '#']).next()).unwrap_or("");
            if url.len() > 2048 || url.chars().any(|c|c.is_control() || c.is_whitespace() || c == '\\') || !host.contains('.') || host.contains('@') { bail!("url must be a valid HTTPS web address"); }
            let block = store.append_block(page,"embed",json!({"text":url,"createdAt":swift_now()}).to_string().as_bytes())?;
            log_edit(notes,note,page)?;
            Ok(json!({"block_id":block}))
        }
        "add_subpage_card" => {
            let (note,page) = (int(args,"note_id")?,int(args,"page_id")?);
            if !shown_pages(store,note)?.iter().any(|p|p.id==page) { bail!("page {page} is not visible in note {note}"); }
            let child = if let Some(child) = args.get("child_note_id").and_then(Value::as_i64) {
                if !store.list_notes()?.iter().any(|n|n.id==child && n.parent_id==Some(note) && n.deleted_at.is_none()) { bail!("note {child} is not an active direct child of {note}"); }
                child
            } else {
                let title = string(args,"title")?;
                let child = store.create_child_note(&title,Some(note))?;
                let first = store.append_page(child,blank_page().as_bytes())?;
                store.mark_page_created(child,first,now_ms())?;
                log_edit(notes,child,first)?;
                child
            };
            let block = store.append_block(page,"page",json!({"text":"","pageID":child,"createdAt":swift_now()}).to_string().as_bytes())?;
            log_edit(notes,note,page)?;
            Ok(json!({"child_note_id":child,"block_id":block}))
        }
        "delete_page" | "restore_page" => {
            let (note, page) = (int(args, "note_id")?, int(args, "page_id")?);
            store.mark_page_deleted(note, page, (name == "delete_page").then(now_ms))?;
            log_edit(notes, note, page)?;
            Ok(ok)
        }
        "move_page" => {
            let (note, page, target, position) = (int(args, "note_id")?, int(args, "page_id")?, int(args, "to_note_id")?, int(args, "position")?);
            store.move_page(note, page, target, position)?;
            log_edit(notes, note, page)?;
            if target != note { log_edit(notes, target, page)?; }
            Ok(ok)
        }
        "rotate_page" => {
            let (note, page) = (int(args, "note_id")?, int(args, "page_id")?);
            let rotation = store.rotate_page(note, page)?;
            log_edit(notes, note, page)?;
            Ok(json!({"rotation": rotation}))
        }
        "import_file" => {
            let note = int(args, "note_id")?;
            let path = PathBuf::from(string(args, "path")?);
            if !path.is_file() {
                bail!("no file at {}", path.display());
            }
            let extension = path.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
            let converted = if matches!(extension.as_str(), "pptx" | "docx" | "xlsx" | "ppt" | "doc" | "odp") {
                Some(convert_office(&path)?)
            } else { None };
            let source = converted.as_ref().map(|(_, pdf)| pdf.as_path()).unwrap_or(&path);
            let pages = match extension.as_str() {
                "pptx" | "docx" | "xlsx" | "ppt" | "doc" | "odp" | "pdf" => {
                    let count: i64 = helper(&["--pdf-pages", &source.to_string_lossy()])?.trim().parse()
                        .map_err(|_| anyhow!("the PDF could not be opened"))?;
                    store.append_pdf(note, source, 0, count)?
                }
                "png" => vec![store.append_file(note, &path, Some("image/png"))?],
                "jpg" | "jpeg" => vec![store.append_file(note, &path, Some("image/jpeg"))?],
                "hwpx" => {
                    import_hwpx(store, note, &path)?
                }
                _ => bail!("unsupported file type"),
            };
            for page in &pages {
                store.mark_page_created(note, *page, now_ms())?;
                log_edit(notes, note, *page)?;
            }
            Ok(json!({"page_ids": pages}))
        }
        "export_note_pdf" => {
            let note = int(args, "note_id")?;
            let path = string(args, "path")?;
            if !Path::new(&path).is_absolute() {
                bail!("path must be absolute");
            }
            let status = helper_data(dir,&["--export-pdf", &note.to_string(), &path])?;
            Ok(json!({"path": path, "status": status.trim()}))
        }
        "export_note_html" => {
            let note = int(args,"note_id")?;
            if !store.list_notes()?.iter().any(|n|n.id==note && n.deleted_at.is_none()) { bail!("no active note {note}"); }
            let path = string(args,"path")?;
            if !Path::new(&path).is_absolute() || !path.to_ascii_lowercase().ends_with(".html") { bail!("path must be an absolute .html file"); }
            let status = helper_data(dir,&["--export-html",&note.to_string(),&path])?;
            Ok(json!({"path":path,"status":status.trim()}))
        }
        "export_study_source" => export_study_source(dir,store,args),
        "move_blocks" => move_blocks(notes, store, args),
        "list_recordings" => {
            let only = args.get("note_id").and_then(Value::as_i64);
            let offset = local_offset();
            let mut list: Vec<Value> = recordings(dir)?.into_iter()
                .filter(|(_, info)| only.is_none() || info.get("noteID").and_then(Value::as_i64) == only)
                .map(|(_, info)| summary(dir, &info, offset)).collect();
            list.sort_by(|a, b| b["started"].as_f64().partial_cmp(&a["started"].as_f64()).unwrap_or(std::cmp::Ordering::Equal));
            for item in &mut list {
                item.as_object_mut().map(|o| o.remove("started"));
            }
            Ok(Value::Array(list))
        }
        "read_transcript" => {
            let (_, info) = recording(dir, &string(args, "recording_id")?)?;
            let from = args.get("from").and_then(Value::as_f64).unwrap_or(f64::MIN);
            let to = args.get("to").and_then(Value::as_f64).unwrap_or(f64::MAX);
            let offset = local_offset();
            let started = info.get("startedAt").and_then(Value::as_f64).unwrap_or(0.0) + SWIFT_EPOCH;
            let lines: Vec<Value> = info.get("transcript").and_then(Value::as_array).into_iter().flatten()
                .enumerate()
                .filter_map(|(index, line)| {
                    let start = line.get("start").and_then(Value::as_f64)?;
                    let end = line.get("end").and_then(Value::as_f64).unwrap_or(start);
                    let text = line.get("text").and_then(Value::as_str)?;
                    (end >= from && start <= to).then(|| json!({"index": index, "start": start, "end": end,
                        "clock": clock(started + start, offset), "text": text, "revision": line.get("revision").and_then(Value::as_i64).unwrap_or(1)}))
                }).collect();
            let mut value = summary(dir, &info, offset);
            value.as_object_mut().map(|o| o.remove("started"));
            value["lines"] = Value::Array(lines);
            Ok(value)
        }
        "read_recording" => {
            let (_, info) = recording(dir, &string(args,"recording_id")?)?;
            Ok(info)
        }
        "control_recording" => control_recording(dir,store,args),
        "add_recording_marker" | "add_transcript_lines" | "correct_transcript" => {
            let id = string(args,"recording_id")?.to_ascii_uppercase();
            let (path, mut info) = recording(dir,&id)?;
            if info.get("state").and_then(Value::as_str) == Some("recording") { bail!("recording {id} is still in progress"); }
            let duration = info.get("duration").and_then(Value::as_f64).unwrap_or(0.0);
            if name == "add_recording_marker" {
                let seconds = args.get("seconds").and_then(Value::as_f64).ok_or_else(||anyhow!("seconds is required"))?;
                let note = string(args,"note")?;
                if !seconds.is_finite() || seconds < 0.0 || seconds > duration || note.trim().is_empty() || note.chars().count() > 200 { bail!("marker must have a 1–200 character note and time within the recording"); }
                let markers = info.get_mut("markers").and_then(Value::as_array_mut).ok_or_else(||anyhow!("invalid recording markers"))?;
                markers.push(json!({"seconds":seconds,"note":note}));
                markers.sort_by(|a,b|a["seconds"].as_f64().partial_cmp(&b["seconds"].as_f64()).unwrap_or(std::cmp::Ordering::Equal));
            } else if name == "correct_transcript" {
                let lines = args.get("lines").and_then(Value::as_array).ok_or_else(||anyhow!("lines array is required"))?;
                if lines.is_empty() { bail!("supply at least 1 transcript correction"); }
                let transcript = info.get_mut("transcript").and_then(Value::as_array_mut).ok_or_else(||anyhow!("invalid recording transcript"))?;
                let mut changed = 0;
                for line in lines {
                    let index = line.get("index").and_then(Value::as_i64).ok_or_else(||anyhow!("index is required"))?;
                    let text = line.get("text").and_then(Value::as_str).ok_or_else(||anyhow!("text is required"))?;
                    if index < 0 || index as usize >= transcript.len() || text.trim().is_empty() || text.len() > 10_000 {
                        bail!("transcript correction index or text is invalid");
                    }
                    let item = transcript[index as usize].as_object_mut().ok_or_else(||anyhow!("invalid transcript line"))?;
                    item.insert("text".into(), json!(text));
                    let revision = item.get("revision").and_then(Value::as_i64).unwrap_or(1) + 1;
                    item.insert("revision".into(), json!(revision));
                    item.insert("engine".into(), json!("llm-corrected"));
                    changed += 1;
                }
                info["transcribed"] = json!(true);
                let partial = path.with_extension("json.partial");
                fs::write(&partial,serde_json::to_vec(&info)?)?;
                fs::rename(&partial,&path)?;
                log_line(notes,json!({"recording":id}))?;
                return Ok(json!({"ok":true,"corrected":changed}));
            } else {
                let lines = args.get("lines").and_then(Value::as_array).ok_or_else(||anyhow!("lines array is required"))?;
                if lines.is_empty() || lines.len() > 1000 { bail!("supply 1–1000 transcript lines"); }
                let mut added = Vec::new();
                for line in lines {
                    let (start,end) = (line.get("start").and_then(Value::as_f64).ok_or_else(||anyhow!("start is required"))?,line.get("end").and_then(Value::as_f64).ok_or_else(||anyhow!("end is required"))?);
                    let text = line.get("text").and_then(Value::as_str).ok_or_else(||anyhow!("text is required"))?;
                    if !start.is_finite() || !end.is_finite() || start < 0.0 || end < start || end > duration + 1.0 || text.trim().is_empty() || text.len() > 10_000 { bail!("transcript line time or text is invalid"); }
                    added.push(json!({"id":fresh_uuid()?,"start":start,"end":end,"text":text,"engine":"mcp","revision":1}));
                }
                let transcript = info.get_mut("transcript").and_then(Value::as_array_mut).ok_or_else(||anyhow!("invalid recording transcript"))?;
                transcript.extend(added);
                transcript.sort_by(|a,b|a["start"].as_f64().partial_cmp(&b["start"].as_f64()).unwrap_or(std::cmp::Ordering::Equal));
                info["transcribed"] = json!(true);
            }
            let partial = path.with_extension("json.partial");
            fs::write(&partial,serde_json::to_vec(&info)?)?;
            fs::rename(&partial,&path)?;
            log_line(notes,json!({"recording":id}))?;
            Ok(json!({"ok":true}))
        }
        "search_recordings" => {
            let query = string(args, "query")?.to_lowercase();
            if query.trim().is_empty() {
                bail!("query is empty");
            }
            let offset = local_offset();
            let mut hits = Vec::new();
            for (_, info) in recordings(dir)? {
                let started = info.get("startedAt").and_then(Value::as_f64).unwrap_or(0.0) + SWIFT_EPOCH;
                for (start, _, text) in transcript(&info) {
                    if text.to_lowercase().contains(&query) {
                        hits.push(json!({"recording_id": info["id"], "note_id": info.get("noteID"), "start": start,
                                         "clock": clock(started + start, offset), "text": text}));
                    }
                }
            }
            hits.truncate(200);
            Ok(Value::Array(hits))
        }
        "move_recording" | "delete_recording" => {
            let id = string(args, "recording_id")?.to_ascii_uppercase();
            let (path, mut info) = recording(dir, &id)?;
            if info.get("state").and_then(Value::as_str) == Some("recording") {
                bail!("recording {id} is still being recorded");
            }
            if name == "delete_recording" {
                let folder = dir.join("recordings");
                for audio in [folder.join(&id), folder.join(format!("{id}.m4a"))] {
                    if audio.is_dir() { fs::remove_dir_all(&audio)?; } else if audio.exists() { fs::remove_file(&audio)?; }
                }
                fs::remove_file(&path)?; // last, so a failure above leaves it listed rather than orphaning audio
            } else {
                let object = info.as_object_mut().ok_or_else(|| anyhow!("recording {id} is not readable"))?;
                match args.get("note_id").and_then(Value::as_i64) {
                    Some(note) => {
                        if !store.list_notes()?.iter().any(|n| n.id == note) {
                            bail!("no note {note}");
                        }
                        object.insert("noteID".into(), json!(note));
                    }
                    None => { object.remove("noteID"); }
                }
                let partial = path.with_extension("json.partial");
                fs::write(&partial, serde_json::to_vec(&info)?)?;
                fs::rename(&partial, &path)?;
            }
            log_line(notes, json!({"recording": id}))?;
            Ok(ok)
        }
        _ => bail!("unknown tool {name}"),
    }
}

fn convert_office(path: &Path) -> Result<(tempfile::TempDir, PathBuf)> {
    let folder = tempfile::tempdir()?;
    let soffice = Path::new("/Applications/LibreOffice.app/Contents/MacOS/soffice");
    if !soffice.is_file() { bail!("LibreOffice is required to import this file"); }
    let profile = format!("-env:UserInstallation=file://{}", folder.path().join("profile").to_string_lossy());
    let output = Command::new(soffice).arg(profile).args(["--headless", "--convert-to", "pdf", "--outdir"])
        .arg(folder.path()).arg(path).output()?;
    let pdf = folder.path().join(path.file_stem().ok_or_else(|| anyhow!("file name is missing"))?).with_extension("pdf");
    if !output.status.success() || !pdf.is_file() {
        bail!("LibreOffice conversion failed: {}", String::from_utf8_lossy(&output.stderr).trim());
    }
    Ok((folder, pdf))
}

fn import_hwpx(store: &mut NoteStore, note: i64, path: &Path) -> Result<Vec<i64>> {
    if fs::metadata(path)?.len() > 100_000_000 { bail!("HWPX file is too large"); }
    let rows: Vec<crate::notes::BlockWrite> = serde_json::from_str(&helper(&["--hwpx-json", &path.to_string_lossy()])?)?;
    let listing = Command::new("/usr/bin/unzip").args(["-Z1", &path.to_string_lossy()]).output()?;
    if !listing.status.success() { bail!("HWPX archive could not be read"); }
    let names = String::from_utf8(listing.stdout)?;
    let images: Vec<&str> = names.lines().filter(|name| name.starts_with("BinData/") &&
        ["png", "jpg", "jpeg"].contains(&Path::new(name).extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase().as_str())).collect();
    let staging = tempfile::tempdir()?;
    let mut added = Vec::new();
    let result = (|| -> Result<()> {
        let page = store.append_page(note, blank_page().as_bytes())?;
        added.push(page);
        store.sync_blocks(page, &rows)?;
        for (index, name) in images.iter().enumerate() {
            let data = unzip_image(path, name)?;
            let ext = Path::new(name).extension().and_then(|e| e.to_str()).unwrap_or("png");
            let file = staging.path().join(format!("image-{index}.{ext}"));
            fs::write(&file, data)?;
            let mime = if ext.eq_ignore_ascii_case("png") { "image/png" } else { "image/jpeg" };
            added.push(store.append_file(note, &file, Some(mime))?);
        }
        Ok(())
    })();
    if let Err(error) = result {
        for page in added.into_iter().rev() { let _ = store.delete_page(note, page); }
        return Err(error);
    }
    Ok(added)
}

fn unzip_image(path: &Path, name: &str) -> Result<Vec<u8>> {
    let mut child = Command::new("/usr/bin/unzip").arg("-p").arg(path).arg(name)
        .stdout(Stdio::piped()).stderr(Stdio::null()).spawn()?;
    let mut data = Vec::new();
    child.stdout.take().ok_or_else(|| anyhow!("unzip output is unavailable"))?
        .take(50_000_001).read_to_end(&mut data)?;
    if data.len() > 50_000_000 {
        let _ = child.kill();
        let _ = child.wait();
        bail!("HWPX image is too large");
    }
    if !child.wait()?.success() { bail!("HWPX image could not be read"); }
    Ok(data)
}

/// Moves blocks to another page (copied there, marked deleted where they were, so replays still show them there
/// until now) or within a page.
fn move_blocks(notes: &Path, store: &mut NoteStore, args: &Value) -> Result<Value> {
    let (from, to) = (int(args, "page_id")?, int(args, "to_page_id")?);
    let ids: Vec<i64> = args.get("block_ids").and_then(Value::as_array).ok_or_else(|| anyhow!("block_ids is required"))?
        .iter().filter_map(Value::as_i64).collect();
    let after = args.get("after_block_id").and_then(Value::as_i64);
    if after.is_some_and(|after| ids.contains(&after)) {
        bail!("after_block_id is one of the blocks being moved");
    }
    let from_note = store.page_note(from)?.ok_or_else(|| anyhow!("no page {from}"))?;
    let to_note = store.page_note(to)?.ok_or_else(|| anyhow!("no page {to}"))?;
    let place = |rows: &Vec<crate::notes::BlockWrite>| -> Result<usize> {
        match after {
            Some(after) => rows.iter().position(|r| r.id == Some(after)).map(|i| i + 1).ok_or_else(|| anyhow!("no block {after} on page {to}")),
            None => Ok(rows.iter().rposition(|r| r.kind != "ink").map_or(0, |i| i + 1)),
        }
    };
    let mut moved = Vec::new();
    let check = |row: &crate::notes::BlockWrite| -> Result<()> {
        if row.kind == "ink" { bail!("handwriting is not a block that moves") }
        Ok(())
    };
    if from == to {
        rewrite(store, from, |rows| {
            for id in &ids {
                let index = rows.iter().position(|r| r.id == Some(*id)).ok_or_else(|| anyhow!("no block {id} on page {from}"))?;
                check(&rows[index])?;
                moved.push(rows.remove(index));
            }
            let at = place(rows)?;
            for (offset, row) in moved.drain(..).enumerate() {
                rows.insert(at + offset, row);
            }
            Ok(0)
        })?;
        log_edit(notes, from_note, from)?;
        return Ok(json!({"ok": true}));
    }
    let mut copies = Vec::new();
    rewrite(store, from, |rows| {
        for id in &ids {
            let row = rows.iter_mut().find(|r| r.id == Some(*id)).ok_or_else(|| anyhow!("no block {id} on page {from}"))?;
            check(row)?;
            let mut body = match serde_json::from_str::<Value>(&row.content) {
                Ok(Value::Object(body)) => body,
                _ => Map::from_iter([("text".to_string(), json!(row.content))]),
            };
            body.remove("deletedAt");
            copies.push(crate::notes::BlockWrite { id: None, kind: row.kind.clone(), content: Value::Object(body.clone()).to_string() });
            body.insert("deletedAt".into(), json!(swift_now()));
            row.content = Value::Object(body).to_string();
        }
        Ok(0)
    })?;
    let count = copies.len();
    let (at, new_ids) = rewrite(store, to, |rows| {
        let at = place(rows)?;
        for (offset, row) in copies.into_iter().enumerate() {
            rows.insert(at + offset, row);
        }
        Ok(at)
    })?;
    log_edit(notes, from_note, from)?;
    log_edit(notes, to_note, to)?;
    Ok(json!({"block_ids": new_ids[at..at + count]}))
}

/// Runs the app's own executable for what needs macOS frameworks (PDFKit, drawing). The core ships inside the
/// app at Contents/Resources, next to Contents/MacOS.
pub(super) fn helper(args: &[&str]) -> Result<String> { helper_at(None,args) }

fn helper_data(dir: &Path, args: &[&str]) -> Result<String> { helper_at(Some(dir),args) }

fn helper_at(dir: Option<&Path>, args: &[&str]) -> Result<String> {
    let exe = std::env::current_exe()?;
    let app = exe.parent().and_then(Path::parent).map(|contents| contents.join("MacOS/Lapal"))
        .filter(|path| path.is_file())
        .ok_or_else(|| anyhow!("this needs the Lapal app: run the core from inside Lapal.app"))?;
    let mut command = Command::new(app);
    command.args(args);
    if let Some(dir) = dir { command.env("LAPAL_DATA_DIR",dir); }
    let output = command.output()?;
    let text = String::from_utf8_lossy(&output.stdout).into_owned();
    if !output.status.success() {
        bail!("{} {}", text.trim(), String::from_utf8_lossy(&output.stderr).trim());
    }
    Ok(text)
}

pub(super) fn recordings(dir: &Path) -> Result<Vec<(PathBuf, Value)>> {
    let folder = dir.join("recordings");
    let mut found = Vec::new();
    if !folder.is_dir() {
        return Ok(found);
    }
    for entry in fs::read_dir(folder)? {
        let path = entry?.path();
        if path.extension().and_then(|e| e.to_str()) != Some("json") {
            continue;
        }
        if let Ok(info) = serde_json::from_slice::<Value>(&fs::read(&path)?) {
            if info.get("id").is_some() {
                found.push((path, info));
            }
        }
    }
    found.sort_by(|a, b| a.0.cmp(&b.0));
    Ok(found)
}

fn recording(dir: &Path, id: &str) -> Result<(PathBuf, Value)> {
    // A UUID: never a path.
    if id.len() != 36 || !id.chars().all(|c| c.is_ascii_hexdigit() || c == '-') {
        bail!("recording_id must be a recording's UUID");
    }
    let path = dir.join("recordings").join(format!("{}.json", id.to_ascii_uppercase()));
    let info = serde_json::from_slice(&fs::read(&path).map_err(|_| anyhow!("no recording {id}"))?)?;
    Ok((path, info))
}

pub(super) fn fresh_uuid() -> Result<String> {
    let mut bytes = [0u8;16];
    fs::File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let hex = hex::encode_upper(bytes);
    Ok(format!("{}-{}-{}-{}-{}",&hex[0..8],&hex[8..12],&hex[12..16],&hex[16..20],&hex[20..32]))
}

/// A note's text for Turtleneck, page by page and recording minute by minute; `prefix` names the note in each
/// location when several notes go into one document.
pub(super) fn note_sections(dir: &Path, store: &mut NoteStore, note: i64, prefix: &str) -> Result<Vec<Value>> {
    let mut sections = Vec::new();
    for (index,page) in shown_pages(store,note)?.iter().enumerate() {
        let content = read_page(store,note,index,page,true)?;
        let mut parts = Vec::new();
        let mut images: Vec<Value> = Vec::new();
        // Read embed rows directly as a fallback for older page readers whose
        // normalized block payload omits media_asset.
        for row in store.dump_blocks(page.id)? {
            if row.kind != "embed" { continue; }
            if let Ok(body) = serde_json::from_str::<Value>(&String::from_utf8_lossy(&STANDARD.decode(&row.content)?)) {
                if let Some(asset) = body.get("text").and_then(Value::as_str).and_then(|s| s.strip_prefix("asset:")) {
                    let path = dir.join("notes").join("assets").join(asset);
                    let reference = format!("image:lapal:{asset}");
                    if !images.iter().any(|image| image.get("ref").and_then(Value::as_str) == Some(reference.as_str())) {
                        images.push(json!({"ref":format!("image:lapal:{asset}"),"alt":"수업 자료 이미지","path":path}));
                    }
                }
            }
        }
        if let Some(text) = content.get("page_text").and_then(Value::as_str) {
            if !text.trim().is_empty() { parts.push(format!("[OCR]\n{text}")); }
        }
        if let Some(blocks) = content.get("blocks").and_then(Value::as_array) {
            for (position,block) in blocks.iter().enumerate() {
                if let Some(text) = block.get("text").and_then(Value::as_str) {
                    if block["kind"] == "embed" {
                        if let Some(asset) = block.get("media_asset").and_then(Value::as_str)
                            .or_else(|| text.strip_prefix("asset:")) {
                            let path = dir.join("notes").join("assets").join(asset);
                            // Keep the source reference even if the asset was moved; the
                            // study runner will reject an unreadable path rather than silently
                            // turning a visual source into text-only material.
                            images.push(json!({
                                "ref": format!("image:lapal:{asset}"),
                                "alt": "수업 자료 이미지",
                                "path": path,
                            }));
                        }
                    } else if !text.trim().is_empty() {
                        parts.push(format!("[블록 {}]\n{text}",position+1));
                    }
                }
            }
        }
        let ink = super::ink::call(&dir.join("notes"),store,"read_page_ink",&json!({"note_id":note,"page_id":page.id})).ok();
        if let Some(events) = ink.as_ref().and_then(|ink|ink["document"]["textEvents"].as_array()) {
            for (position,event) in events.iter().enumerate() {
                if let Some(text) = event.get("text").and_then(Value::as_str) {
                    if !text.trim().is_empty() { parts.push(format!("[위치 글씨 {}]\n{text}",position+1)); }
                }
            }
        }
        if !parts.is_empty() || !images.is_empty() {
            sections.push(json!({
                "location":format!("{prefix}페이지 {}",index+1),
                "text":parts.join("\n\n"),
                "images":images,
            }));
        }
    }
    for (_,recording) in recordings(dir)?.into_iter().filter(|(_,r)|r.get("noteID").and_then(Value::as_i64)==Some(note)) {
        let id = recording.get("id").and_then(Value::as_str).unwrap_or("");
        let mut minutes = std::collections::BTreeMap::<i64,Vec<String>>::new();
        for (start,_,text) in transcript(&recording) {
            if !text.trim().is_empty() && start.is_finite() && start >= 0.0 {
                minutes.entry((start / 60.0) as i64).or_default().push(format!("[{start:.1}초] {text}"));
            }
        }
        for (minute,lines) in minutes {
            sections.push(json!({"location":format!("{prefix}녹음 {id} · {}분",minute),"text":lines.join("\n")}));
        }
    }
    Ok(sections)
}

#[derive(Debug)]
pub(super) struct EmptyStudySource;
impl std::fmt::Display for EmptyStudySource {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Turtleneck source requires at least one section of text")
    }
}
impl std::error::Error for EmptyStudySource {}

/// One Turtleneck source document from a note, or from several notes of a repository (`note_ids`, the exam's scope),
/// each section's location naming its note.
pub(super) fn export_study_source(dir: &Path, store: &mut NoteStore, args: &Value) -> Result<Value> {
    let path = PathBuf::from(string(args,"path")?);
    if !path.is_absolute() || path.extension().and_then(|s|s.to_str()) != Some("json") { bail!("path must be an absolute .json file"); }
    if path.exists() { bail!("destination already exists"); }
    let source = study_source(dir, store, args)?;
    let partial = path.with_extension("json.partial");
    fs::write(&partial,serde_json::to_vec_pretty(&source)?)?;
    fs::rename(&partial,&path)?;
    Ok(json!({"path":path,"section_count":source["sections"].as_array().map_or(0,Vec::len)}))
}

pub(super) fn study_source(dir: &Path, store: &mut NoteStore, args: &Value) -> Result<Value> {
    let note = int(args,"note_id")?;
    let notes = store.list_notes()?;
    let title_of = |id: i64| notes.iter().find(|n| n.id == id && n.deleted_at.is_none()).map(|n| n.title.clone());
    let title = title_of(note).ok_or_else(||anyhow!("no active note {note}"))?;
    let scope: Vec<i64> = match args.get("note_ids").and_then(Value::as_array) {
        Some(ids) => ids.iter().map(|v| v.as_i64().ok_or_else(|| anyhow!("note_ids must be integers"))).collect::<Result<_>>()?,
        None => vec![note],
    };
    let mut sections = Vec::new();
    for id in &scope {
        let name = title_of(*id).ok_or_else(|| anyhow!("no active note {id}"))?;
        let prefix = if scope.len() > 1 { format!("{name} · ") } else { String::new() };
        sections.extend(note_sections(dir, store, *id, &prefix)?);
    }
    let course_id = args.get("course_id").and_then(Value::as_str).unwrap_or("");
    if course_id.len() > 200 { bail!("course_id exceeds Turtleneck's 200 character limit"); }
    if sections.is_empty() { bail!(EmptyStudySource); }
    if sections.len() > 5000 || sections.iter().map(|s|s["text"].as_str().unwrap_or("").chars().count()).sum::<usize>() > 1_000_000 {
        bail!("Turtleneck source requires 1–5000 sections and at most 1 million characters; choose fewer notes");
    }
    let has_images = sections.iter().any(|section| section.get("images").and_then(Value::as_array).is_some_and(|images| !images.is_empty()));
    let (mut reference, title) = if scope.len() > 1 {
        let names: Vec<String> = scope.iter().filter_map(|id| title_of(*id)).collect();
        (format!("peer-notes:repository:{note}:{}", scope.iter().map(i64::to_string).collect::<Vec<_>>().join(",")),
         format!("{title} · {}", names.join(", ")).chars().take(300).collect::<String>())
    } else {
        // Stored key from before the Lapal name: Turtleneck matches documents by it, so it keeps its saved analysis.
        (format!("peer-notes:note:{note}"), title)
    };
    // A repository source with embedded page media must not reuse an older text-only
    // document with the same note key; the media refs are part of the source identity.
    if has_images { reference.push_str(":media-v1"); }
    let source = json!({"schemaVersion":1,"sourceId":"local_files","sourceRef":reference,"title":title,"courseId":course_id,"sections":sections});
    Ok(source)
}

fn control_recording(dir: &Path, store: &NoteStore, args: &Value) -> Result<Value> {
    let action = string(args,"action")?;
    if !["start","stop","mark"].contains(&action.as_str()) { bail!("action must be start, stop, or mark"); }
    let note_id = args.get("note_id").and_then(Value::as_i64);
    if action == "start" {
        if let Some(note) = note_id {
            if !store.list_notes()?.iter().any(|n|n.id == note && n.deleted_at.is_none()) { bail!("no active note {note}"); }
        }
    }
    let marker = if action == "mark" {
        let marker = string(args,"note")?;
        if marker.trim().is_empty() || marker.chars().count() > 200 { bail!("marker note must be 1–200 characters"); }
        Some(marker)
    } else { None };
    let folder = dir.join("notes").join("mcp-recording-commands");
    fs::create_dir_all(&folder)?;
    let id = fresh_uuid()?;
    let command = folder.join(format!("{id}.command"));
    let result = folder.join(format!("{id}.result"));
    let partial = folder.join(format!("{id}.partial"));
    fs::write(&partial,serde_json::to_vec(&json!({"action":action,"note_id":note_id,"note":marker,"created_ms":now_ms()}))?)?;
    fs::rename(&partial,&command)?;
    // An app that is closed does not act later: the command has a short expiry checked by the app.
    for _ in 0..150 {
        if let Ok(bytes) = fs::read(&result) {
            let _ = fs::remove_file(&result);
            let reply: Value = serde_json::from_slice(&bytes)?;
            if reply["ok"] == false { bail!("{}",reply["error"].as_str().unwrap_or("recording command failed")); }
            return Ok(reply);
        }
        std::thread::sleep(std::time::Duration::from_millis(200));
    }
    let _ = fs::remove_file(&command);
    bail!("Mac app did not acknowledge recording command within 30 seconds")
}

fn transcript(info: &Value) -> Vec<(f64, f64, String)> {
    info.get("transcript").and_then(Value::as_array).map(|lines| lines.iter().filter_map(|line| Some((
        line.get("start")?.as_f64()?, line.get("end")?.as_f64()?, line.get("text")?.as_str()?.to_string(),
    ))).collect()).unwrap_or_default()
}

fn summary(dir: &Path, info: &Value, offset: i64) -> Value {
    let id = info.get("id").and_then(Value::as_str).unwrap_or("");
    let started = info.get("startedAt").and_then(Value::as_f64).unwrap_or(0.0) + SWIFT_EPOCH;
    let folder = dir.join("recordings");
    let mut audio: Vec<String> = fs::read_dir(folder.join(id)).map(|entries| entries.filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("m4a")).map(|p| p.to_string_lossy().into_owned()).collect())
        .unwrap_or_default();
    audio.sort();
    let legacy = folder.join(format!("{id}.m4a"));
    if legacy.is_file() {
        audio.insert(0, legacy.to_string_lossy().into_owned());
    }
    json!({
        "id": id, "note_id": info.get("noteID"), "started_at": clock(started, offset), "started": started,
        "duration_seconds": info.get("duration").and_then(Value::as_f64).map(f64::round),
        "state": info.get("state"), "transcript_lines": transcript(info).len(), "audio_files": audio,
    })
}

/// The Mac's offset from UTC in seconds now (Korea has no daylight saving, and elsewhere an hour off is tolerable).
fn local_offset() -> i64 {
    Command::new("date").arg("+%z").output().ok()
        .and_then(|out| {
            let text = String::from_utf8_lossy(&out.stdout).trim().to_string();
            let sign = if text.starts_with('-') { -1 } else { 1 };
            let digits = text.trim_start_matches(['+', '-']);
            let hours: i64 = digits.get(..2)?.parse().ok()?;
            let minutes: i64 = digits.get(2..4)?.parse().ok()?;
            Some(sign * (hours * 3600 + minutes * 60))
        })
        .unwrap_or(0)
}

/// "2026-12-07 14:03:21" in local time.
fn clock(unix: f64, offset: i64) -> String {
    let seconds = unix.floor() as i64 + offset;
    let (days, rest) = (seconds.div_euclid(86_400), seconds.rem_euclid(86_400));
    // Days to civil date (Howard Hinnant's algorithm).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!("{year:04}-{month:02}-{day:02} {:02}:{:02}:{:02}", rest / 3600, rest % 3600 / 60, rest % 60)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clock_reads_dates() {
        assert_eq!(clock(0.0, 0), "1970-01-01 00:00:00");
        assert_eq!(clock(1_796_606_400.0, 0), "2026-12-07 01:20:00");
        assert_eq!(clock(1_796_637_600.0, 9 * 3600), "2026-12-07 19:00:00");
    }

    #[test]
    fn recordings_move_search_and_delete() {
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().join("recordings");
        fs::create_dir_all(folder.join("0A0A0A0A-0000-0000-0000-000000000001")).unwrap();
        let id = "0A0A0A0A-0000-0000-0000-000000000001";
        fs::write(folder.join(format!("{id}.json")), json!({"id": id, "startedAt": 0.0, "duration": 60.0, "state": "finished",
            "noteID": 1, "markers":[], "transcript": [{"start": 1.0, "end": 2.0, "text": "스택은 LIFO"}]}).to_string()).unwrap();
        let mut store = NoteStore::open(&dir.path().join("notes")).unwrap();
        let note = store.create_child_note("N", None).unwrap();
        let hits = call(dir.path(), &mut store, "search_recordings", &json!({"query": "lifo"})).unwrap();
        assert_eq!(hits[0]["text"], "스택은 LIFO");
        call(dir.path(), &mut store, "move_recording", &json!({"recording_id": id, "note_id": note})).unwrap();
        let listed = call(dir.path(), &mut store, "list_recordings", &json!({"note_id": note})).unwrap();
        assert_eq!(listed.as_array().unwrap().len(), 1);
        assert!(call(dir.path(), &mut store, "read_transcript", &json!({"recording_id": "../x"})).is_err());
        call(dir.path(), &mut store, "add_recording_marker", &json!({"recording_id":id,"seconds":2.5,"note":"시험 강조"})).unwrap();
        call(dir.path(), &mut store, "add_transcript_lines", &json!({"recording_id":id,"lines":[{"start":3.0,"end":4.0,"text":"두 번째"}]})).unwrap();
        let full = call(dir.path(),&mut store,"read_recording",&json!({"recording_id":id})).unwrap();
        assert_eq!(full["markers"][0]["note"],"시험 강조");
        assert_eq!(full["transcript"][1]["text"],"두 번째");
        call(dir.path(), &mut store, "delete_recording", &json!({"recording_id": id})).unwrap();
        assert!(fs::read_dir(&folder).unwrap().next().is_none());
    }

    #[test]
    fn blocks_move_between_pages_and_notes_go_to_trash_first() {
        let dir = tempfile::tempdir().unwrap();
        let made = super::super::call(dir.path(), "create_note", &json!({"title": "T"})).unwrap();
        let (note, first) = (made["note_id"].as_i64().unwrap(), made["page_id"].as_i64().unwrap());
        let ids = super::super::call(dir.path(), "add_blocks", &json!({"note_id": note, "page_id": first,
            "blocks": [{"text": "a"}, {"text": "b"}]})).unwrap()["block_ids"].clone();
        let mut store = NoteStore::open(&dir.path().join("notes")).unwrap();
        let second = call(dir.path(), &mut store, "add_page", &json!({"note_id": note})).unwrap()["page_id"].as_i64().unwrap();
        call(dir.path(), &mut store, "move_blocks", &json!({"page_id": first, "block_ids": [ids[0]], "to_page_id": second})).unwrap();
        let read = super::super::call(dir.path(), "read_note", &json!({"note_id": note})).unwrap();
        assert_eq!(read["pages"][0]["blocks"][0]["text"], "b");
        assert_eq!(read["pages"][1]["blocks"][0]["text"], "a");
        assert!(call(dir.path(), &mut store, "delete_note", &json!({"note_id": note, "permanent": true})).is_err());
        call(dir.path(), &mut store, "delete_note", &json!({"note_id": note})).unwrap();
        call(dir.path(), &mut store, "delete_note", &json!({"note_id": note, "permanent": true})).unwrap();
        assert!(store.list_notes().unwrap().is_empty());
    }
}
