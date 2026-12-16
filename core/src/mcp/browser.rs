//! The AI's hands in Lapal's own browser tabs. Each tool leaves a command in `notes/mcp-browser-commands`
//! for the running app (BrowserHub in Browser.swift) and waits for its answer, as control_recording does.
//! The app refuses TLS pages (Turtleneck is the way to TLS data) and password fields.

use super::now_ms;
use anyhow::{bail, Result};
use serde_json::{json, Value};
use std::{fs, path::Path};

pub(crate) fn tools() -> Vec<Value> {
    let tab = json!({"type": "string", "description": "tab id from browser_tabs or browser_open"});
    let rule = " Only the Lapal app's own browser tabs (the student sees every step). Not for TLS/Moodle data: use the Turtleneck tools.";
    vec![
        json!({"name": "browser_tabs", "description": format!("Lists the open browser tabs in Lapal: id, title, address.{rule}"),
            "inputSchema": {"type": "object", "properties": {}}}),
        json!({"name": "browser_open", "description": format!("Opens a web address (or search words) in a new Lapal browser tab, waits for it to load, and returns the resulting state.{rule}"),
            "inputSchema": {"type": "object", "properties": {"url": {"type": "string"}, "new_window": {"type": "boolean"}}, "required": ["url"]}}),
        json!({"name": "browser_read", "description": format!("Returns a tab's title, address and visible text (up to 30,000 characters).{rule}"),
            "inputSchema": {"type": "object", "properties": {"tab": tab}, "required": ["tab"]}}),
        json!({"name": "browser_click", "description": format!("Performs exactly one click after taking a current-state snapshot, waits for the page to settle, and returns before/after verification (title, address and visible text excerpt). Never to submit, pay, post or delete anything the student has not asked for.{rule}"),
            "inputSchema": {"type": "object", "properties": {"tab": tab, "text": {"type": "string"}}, "required": ["tab", "text"]}}),
        json!({"name": "browser_fill", "description": format!("Performs exactly one fill after taking a current-state snapshot, then returns before/after verification. Types a value into the field of a tab named by its label, placeholder or name. Password fields are refused.{rule}"),
            "inputSchema": {"type": "object", "properties": {"tab": tab, "field": {"type": "string"}, "value": {"type": "string"}}, "required": ["tab", "field", "value"]}}),
        json!({"name": "browser_back", "description": format!("Performs one back navigation and returns before/after verification after the page settles.{rule}"),
            "inputSchema": {"type": "object", "properties": {"tab": tab}, "required": ["tab"]}}),
        json!({"name": "browser_close", "description": format!("Closes a browser tab.{rule}"),
            "inputSchema": {"type": "object", "properties": {"tab": tab}, "required": ["tab"]}}),
    ]
}

pub(crate) fn call(dir: &Path, name: &str, args: &Value) -> Result<Value> {
    let action = name.strip_prefix("browser_").unwrap_or_default();
    let mut command = json!({"action": action, "created_ms": now_ms()});
    for key in ["url", "new_window", "tab", "text", "field", "value"] {
        if let Some(value) = args.get(key) {
            command[key] = value.clone();
        }
    }
    if command.get("value").and_then(Value::as_str).is_some_and(|v| v.len() > 10_000) {
        bail!("value is too long");
    }
    let folder = dir.join("notes").join("mcp-browser-commands");
    fs::create_dir_all(&folder)?;
    let id = super::more::fresh_uuid()?;
    let (partial, request, result) = (folder.join(format!("{id}.partial")), folder.join(format!("{id}.command")), folder.join(format!("{id}.result")));
    fs::write(&partial, command.to_string())?;
    fs::rename(&partial, &request)?;
    // A closed app does not act later: the command has a short expiry the app checks.
    for _ in 0..150 {
        if let Ok(bytes) = fs::read(&result) {
            let _ = fs::remove_file(&result);
            let mut reply: Value = serde_json::from_slice(&bytes)?;
            if reply["ok"] == false {
                bail!("{}", reply["error"].as_str().unwrap_or("browser command failed"));
            }
            reply.as_object_mut().map(|o| o.remove("ok"));
            return Ok(reply);
        }
        std::thread::sleep(std::time::Duration::from_millis(200));
    }
    let _ = fs::remove_file(&request);
    bail!("Lapal did not answer within 30 seconds; it must be open to use its browser")
}
