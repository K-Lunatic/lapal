//! Coordinate based writing exposed directly over MCP. Uses the app's InkDocument format.

use super::{int, log_edit, now_ms, shown_pages, swift_now, SWIFT_EPOCH};
use crate::notes::NoteStore;
use anyhow::{anyhow, bail, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Value};
use std::path::Path;

pub fn tools() -> Vec<Value> {
    let id = json!({"type":"integer"});
    let point = json!({"type":"object","properties":{"x":{"type":"number"},"y":{"type":"number"}},"required":["x","y"]});
    let stroke = json!({"type":"object","properties":{"points":{"type":"array","items":point,"minItems":1},"width":{"type":"number","description":"Page units, 0.1–100"},"color":{"type":"string","description":"#RRGGBB"},"style":{"type":"string","enum":["pen","pencil","highlighter"]}},"required":["points","width","color"]});
    json!([
        {"name":"read_page_ink","description":"Read a page's pen strokes and positioned text in 1024-wide page coordinates. Stroke and text indices are zero based. Includes erased strokes for recording replay.","inputSchema":{"type":"object","properties":{"note_id":id,"page_id":id},"required":["note_id","page_id"]}},
        {"name":"draw_strokes","description":"Draw any number of pen, pencil or highlighter paths on a page, without screen control. Calls may be split or run in parallel; each successful call returns its stroke indices. The app bundle measures PDF/image height on first write; height can override it.","inputSchema":{"type":"object","properties":{"note_id":id,"page_id":id,"height":{"type":"number"},"strokes":{"type":"array","items":stroke,"minItems":1}},"required":["note_id","page_id","strokes"]}},
        {"name":"erase_strokes","description":"Mark strokes erased while keeping recording replay history.","inputSchema":{"type":"object","properties":{"note_id":id,"page_id":id,"stroke_indices":{"type":"array","items":id,"minItems":1}},"required":["note_id","page_id","stroke_indices"]}},
        {"name":"add_page_text","description":"Type text at x,y on a page, including directly over a PDF or image. Uses the same positioned text format as the app.","inputSchema":{"type":"object","properties":{"note_id":id,"page_id":id,"height":{"type":"number"},"x":{"type":"number"},"y":{"type":"number"},"text":{"type":"string"}},"required":["note_id","page_id","x","y","text"]}},
        {"name":"update_page_text","description":"Replace positioned text at a zero based text index.","inputSchema":{"type":"object","properties":{"note_id":id,"page_id":id,"text_index":id,"text":{"type":"string"}},"required":["note_id","page_id","text_index","text"]}},
        {"name":"delete_page_text","description":"Remove positioned text at a zero based text index.","inputSchema":{"type":"object","properties":{"note_id":id,"page_id":id,"text_index":id},"required":["note_id","page_id","text_index"]}}
    ]).as_array().cloned().unwrap_or_default()
}

struct InkPage {
    note: i64,
    page: i64,
    row: Option<i64>,
    asset: bool,
    rotation: i64,
    mime_type: Option<String>,
    document: Value,
}

fn load(store: &NoteStore, args: &Value) -> Result<InkPage> {
    let (note, page) = (int(args, "note_id")?, int(args, "page_id")?);
    let info = shown_pages(store, note)?
        .into_iter()
        .find(|p| p.id == page)
        .ok_or_else(|| anyhow!("page {page} is not visible in note {note}"))?;
    let asset = info.storage_kind == "external"
        || info
            .mime_type
            .as_deref()
            .is_some_and(|mime| mime.starts_with("image/") || mime == "application/pdf");
    let mut row = None;
    let document = if asset {
        let mut found = None;
        for block in store.dump_blocks(page)? {
            if block.kind == "ink" {
                row = Some(block.id);
                found = Some(serde_json::from_slice::<Value>(
                    &STANDARD.decode(block.content)?,
                )?);
                break;
            }
        }
        found.unwrap_or(Value::Null)
    } else {
        serde_json::from_slice::<Value>(
            &store
                .read_page(note, page)?
                .ok_or_else(|| anyhow!("no page {page}"))?,
        )?
    };
    if !document.is_null()
        && (document.get("kind").and_then(Value::as_str) != Some("ink")
            || !document["strokes"].is_array())
    {
        bail!("page ink has an unsupported format");
    }
    Ok(InkPage {
        note,
        page,
        row,
        asset,
        rotation: info.rotation,
        mime_type: info.mime_type,
        document,
    })
}

fn number(value: &Value, key: &str) -> Result<f64> {
    let n = value
        .get(key)
        .and_then(Value::as_f64)
        .ok_or_else(|| anyhow!("{key} (number) is required"))?;
    if !n.is_finite() {
        bail!("{key} must be finite");
    }
    Ok(n)
}

fn prepare(notes: &Path, store: &NoteStore, ink: &mut InkPage, args: &Value) -> Result<()> {
    if ink.document.is_null() {
        let height = if args.get("height").is_some() {
            number(args, "height")?
        } else if ink.asset {
            measured_height(notes, store, ink)?
        } else {
            1365.0
        };
        if !(100.0..=20_000.0).contains(&height) {
            bail!("height must be 100–20000 page units");
        }
        ink.document = json!({"version":1,"kind":"ink","width":1024.0,"height":height,"strokes":[],"textEvents":[]});
    }
    if ink.document.get("textEvents").is_none() {
        ink.document["textEvents"] = json!([]);
    }
    Ok(())
}

fn measured_height(_notes: &Path, store: &NoteStore, ink: &InkPage) -> Result<f64> {
    let folder = tempfile::tempdir()?;
    let ext = if ink.mime_type.as_deref() == Some("application/pdf") {
        "pdf"
    } else {
        "png"
    };
    let path = folder.path().join(format!("page.{ext}"));
    store.copy_page(ink.note, ink.page, &path)?;
    let result = super::more::helper(&[
        "--page-ink-height",
        &path.to_string_lossy(),
        &ink.rotation.to_string(),
    ])?;
    let height: f64 = result
        .trim()
        .parse()
        .map_err(|_| anyhow!("app could not measure the page"))?;
    Ok(height)
}

fn save(notes: &Path, store: &mut NoteStore, ink: &InkPage) -> Result<()> {
    let bytes = serde_json::to_vec(&ink.document)?;
    if ink.asset {
        if let Some(row) = ink.row {
            store.update_block(ink.page, row, &bytes)?;
        } else {
            store.append_block(ink.page, "ink", &bytes)?;
        }
    } else {
        store.update_page(ink.note, ink.page, &bytes)?;
    }
    log_edit(notes, ink.note, ink.page)
}

pub fn call(notes: &Path, store: &mut NoteStore, name: &str, args: &Value) -> Result<Value> {
    let mut ink = load(store, args)?;
    if name == "read_page_ink" {
        return Ok(
            json!({"note_id":ink.note,"page_id":ink.page,"has_ink":!ink.document.is_null(),"document":ink.document}),
        );
    }
    prepare(notes, store, &mut ink, args)?;
    let result = match name {
        "draw_strokes" => {
            let strokes = args
                .get("strokes")
                .and_then(Value::as_array)
                .ok_or_else(|| anyhow!("strokes array is required"))?;
            if strokes.is_empty() {
                bail!("supply at least 1 stroke");
            }
            let width = number(&ink.document, "width")?;
            let height = number(&ink.document, "height")?;
            let list = ink.document["strokes"]
                .as_array_mut()
                .ok_or_else(|| anyhow!("invalid strokes"))?;
            let first = list.len();
            let time = now_ms() as f64 / 1000.0;
            for stroke in strokes {
                let points = stroke
                    .get("points")
                    .and_then(Value::as_array)
                    .ok_or_else(|| anyhow!("points array is required"))?;
                if points.is_empty() || points.len() > 10_000 {
                    bail!("each stroke needs 1–10000 points");
                }
                for point in points {
                    let (x, y) = (number(point, "x")?, number(point, "y")?);
                    if x < 0.0 || x > width || y < 0.0 || y > height {
                        bail!("point lies outside page");
                    }
                }
                let pen_width = number(stroke, "width")?;
                if !(0.1..=100.0).contains(&pen_width) {
                    bail!("stroke width must be 0.1–100");
                }
                let color = stroke
                    .get("color")
                    .and_then(Value::as_str)
                    .ok_or_else(|| anyhow!("color is required"))?;
                if color.len() != 7
                    || !color.starts_with('#')
                    || !color[1..].bytes().all(|c| c.is_ascii_hexdigit())
                {
                    bail!("color must be #RRGGBB");
                }
                let style = stroke.get("style").and_then(Value::as_str).unwrap_or("pen");
                if !["pen", "pencil", "highlighter"].contains(&style) {
                    bail!("unsupported pen style");
                }
                let mut item = json!({"points":points,"pointTimes":vec![time;points.len()],"width":pen_width,"color":color,"createdAt":time-SWIFT_EPOCH});
                if style != "pen" {
                    item["style"] = json!(style);
                }
                list.push(item);
            }
            json!({"stroke_indices":(first..list.len()).collect::<Vec<_>>()})
        }
        "erase_strokes" => {
            let indices = args
                .get("stroke_indices")
                .and_then(Value::as_array)
                .ok_or_else(|| anyhow!("stroke_indices array is required"))?;
            if indices.is_empty() {
                bail!("stroke_indices is empty");
            }
            let list = ink.document["strokes"]
                .as_array_mut()
                .ok_or_else(|| anyhow!("invalid strokes"))?;
            let mut positions = Vec::new();
            for index in indices {
                let at = index
                    .as_u64()
                    .ok_or_else(|| anyhow!("stroke index must be nonnegative"))?
                    as usize;
                if at >= list.len() {
                    bail!("no stroke at index {at}");
                }
                positions.push(at);
            }
            for at in positions {
                list[at]["erasedAt"] = json!(swift_now());
            }
            json!({"ok":true})
        }
        "add_page_text" | "update_page_text" | "delete_page_text" => {
            let width = number(&ink.document, "width")?;
            let height = number(&ink.document, "height")?;
            let list = ink.document["textEvents"]
                .as_array_mut()
                .ok_or_else(|| anyhow!("invalid textEvents"))?;
            if name == "add_page_text" {
                let (x, y) = (number(args, "x")?, number(args, "y")?);
                if x < 0.0 || x > width || y < 0.0 || y > height {
                    bail!("text position lies outside page");
                }
                let text = args
                    .get("text")
                    .and_then(Value::as_str)
                    .ok_or_else(|| anyhow!("text is required"))?;
                if text.is_empty() {
                    bail!("text is empty");
                }
                let index = list.len();
                list.push(json!({"text":text,"x":x,"y":y,"charTimes":vec![now_ms() as f64 / 1000.0;text.chars().count()]}));
                json!({"text_index":index})
            } else {
                let at = int(args, "text_index")?;
                if at < 0 || at as usize >= list.len() {
                    bail!("no text at index {at}");
                }
                if name == "delete_page_text" {
                    list.remove(at as usize);
                } else {
                    let text = args
                        .get("text")
                        .and_then(Value::as_str)
                        .ok_or_else(|| anyhow!("text is required"))?;
                    list[at as usize]["text"] = json!(text);
                    list[at as usize]["charTimes"] =
                        json!(vec![now_ms() as f64 / 1000.0; text.chars().count()]);
                }
                json!({"ok":true})
            }
        }
        _ => bail!("unknown ink tool {name}"),
    };
    save(notes, store, &ink)?;
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn draws_erases_and_types_on_blank_page() {
        let dir = tempfile::tempdir().unwrap();
        let made = super::super::call(dir.path(), "create_note", &json!({"title":"Ink"})).unwrap();
        let args = json!({"note_id":made["note_id"],"page_id":made["page_id"]});
        let drawn = call(&dir.path().join("notes"), &mut NoteStore::open(&dir.path().join("notes")).unwrap(), "draw_strokes", &json!({"note_id":made["note_id"],"page_id":made["page_id"],"strokes":[{"points":[{"x":10,"y":10},{"x":20,"y":30}],"width":2,"color":"#123456"}]})).unwrap();
        assert_eq!(drawn["stroke_indices"], json!([0]));
        let notes = dir.path().join("notes");
        let mut store = NoteStore::open(&notes).unwrap();
        call(&notes,&mut store,"add_page_text",&json!({"note_id":made["note_id"],"page_id":made["page_id"],"x":10,"y":20,"text":"hello"})).unwrap();
        call(
            &notes,
            &mut store,
            "erase_strokes",
            &json!({"note_id":made["note_id"],"page_id":made["page_id"],"stroke_indices":[0]}),
        )
        .unwrap();
        let read = call(&notes, &mut store, "read_page_ink", &args).unwrap();
        assert_eq!(read["document"]["textEvents"][0]["text"], "hello");
        assert!(read["document"]["strokes"][0]["erasedAt"].is_number());
        let source = dir.path().join("study.json");
        super::super::call(
            dir.path(),
            "export_study_source",
            &json!({"note_id":made["note_id"],"path":source}),
        )
        .unwrap();
        let exported: Value = serde_json::from_slice(&std::fs::read(&source).unwrap()).unwrap();
        assert_eq!(exported["sourceId"], "local_files");
        assert!(exported["sections"][0]["text"]
            .as_str()
            .unwrap()
            .contains("hello"));
        let raw = dir.path().join("page.json");
        super::super::call(
            dir.path(),
            "export_page_file",
            &json!({"note_id":made["note_id"],"page_id":made["page_id"],"path":raw}),
        )
        .unwrap();
        let page: Value = serde_json::from_slice(&std::fs::read(raw).unwrap()).unwrap();
        assert_eq!(page["textEvents"][0]["text"], "hello");
        assert!(call(&notes,&mut store,"draw_strokes",&json!({"note_id":made["note_id"],"page_id":made["page_id"],"strokes":[{"points":[{"x":9999,"y":1}],"width":2,"color":"#123456"}]})).is_err());
    }
}
