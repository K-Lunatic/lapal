//! Turtleneck's exams, on its own paths: a note goes into Turtleneck's source library, and its exams are made, sat and
//! graded by Turtleneck's runner in its study-sessions.db. Each note studies in its own Turtleneck conversation,
//! `peer-notes-note-<id>`, which is how the app finds a note's exams. (A stored key from before the Lapal name: it
//! lives in Turtleneck's database, so renaming it would detach every existing exam from its note.)

pub mod prep;
mod scope;
pub mod permission;
use super::exam_quality;
use crate::notes::NoteStore;
use anyhow::{anyhow, bail, Result};
use rusqlite::{Connection, OpenFlags};
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    env, fs,
    path::{Path, PathBuf},
    process::Command,
};

pub(crate) fn tools() -> Vec<Value> {
    let id = json!({"type": "integer"});
    vec![
        json!({"name": "import_to_turtleneck", "description": "Puts a note (typed text, page text, handwriting text, timed recording transcripts) into Turtleneck's source library, through Turtleneck's runner. Only with the user's consent to store and study it. For a repository's exam, give the repository as note_id and the notes in the exam's scope as note_ids: they become one document, studied in the repository's conversation (so its exams show on the repository), with the repository's course. Returns the documentId and the conversation; then make an exam with turtleneck_study on the same note_id. For the full prepared repository pass all active descendant ids. Reuse analysis by default (no rebuildAnalysis).",
            "inputSchema": {"type": "object", "properties": {"note_id": id, "note_ids": {"type": "array", "items": id, "description": "Repository exams: the notes inside it to cover"}, "consent": {"type": "boolean", "description": "True only when the user agreed to store this note in Turtleneck and study from it"}, "course_id": {"type": "string", "description": "A Turtleneck course ID verified in this profile, or omit"}}, "required": ["note_id", "consent"]}}),
        json!({"name": "turtleneck_study", "description": "Sends one Turtleneck study event (its study contract: request, extract_batch, generate, accept, grade_batch, status, shuffle_exam…) in the note's own Turtleneck conversation. Start with {\"action\":\"request\",\"selection\":{\"sourceDocumentId\":\"<from import_to_turtleneck>\"},\"settings\":{\"mode\":\"quiz\",\"count\":20}} and follow what it returns (hostOnly is for you, never shown to the user). The student sits the exam from the note's 시험 menu in Lapal.",
            "inputSchema": {"type": "object", "properties": {"note_id": id, "event": {"type": "object"}}, "required": ["note_id", "event"]}}),
        json!({"name": "list_note_exams", "description": "Lists Turtleneck exams made from a note: title, questions, status and score.",
            "inputSchema": {"type": "object", "properties": {"note_id": id}, "required": ["note_id"]}}),
        json!({"name": "list_turtleneck_exams", "description": "Lists every exam saved in Turtleneck (from any chat or note), newest first: title, questions, status, score, and the note it was made from if any.",
            "inputSchema": {"type": "object", "properties": {}}}),
        json!({"name": "list_tls_materials", "description": "Lists the TLS course files Turtleneck knows (PDF, slides, documents, images): id, course, title, and status. Files already downloaded have a localPath; others can still be imported, which downloads them through Turtleneck after its permission checks. PROHIBITED files cannot be downloaded.",
            "inputSchema": {"type": "object", "properties": {"query": {"type": "string", "description": "Part of a course name, title or file name"}}}}),
        json!({"name": "import_tls_material", "description": "Adds a TLS file's pages to a note: the end of note_id, or a new note titled after the file (inside parent_id if given). Downloads it through Turtleneck first if needed (one file, its permission checks; never for PROHIBITED files).",
            "inputSchema": {"type": "object", "properties": {"resource_id": {"type": "string", "description": "id from list_tls_materials, like tls-resource-123"}, "note_id": id, "parent_id": id}, "required": ["resource_id"]}}),
    ]
}

pub(crate) fn call(dir: &Path, store: &mut NoteStore, name: &str, args: &Value) -> Result<Value> {
    match name {
        "list_turtleneck_exams" => return Ok(json!({"exams": all_exams()?})),
        "list_tls_materials" => {
            let query = args.get("query").and_then(Value::as_str).unwrap_or("").to_lowercase();
            let found = materials()?.into_iter().filter(|m| {
                query.is_empty() || ["course", "title", "fileName"].iter().any(|k| m[k].as_str().unwrap_or("").to_lowercase().contains(&query))
            }).collect::<Vec<_>>();
            return Ok(json!({"materials": found}));
        }
        "import_tls_material" => {
            let resource = super::string(args, "resource_id")?;
            let (path, title) = fetch(&resource)?;
            let given = args.get("note_id").and_then(Value::as_i64);
            let note = match given {
                Some(note) => note,
                None => store.create_child_note(&title, args.get("parent_id").and_then(Value::as_i64))?,
            };
            match super::more::call(dir, store, "import_file", &json!({"note_id": note, "path": path})) {
                Ok(imported) => return Ok(json!({"note_id": note, "imported": imported})),
                Err(error) => {
                    // A note made just for this file goes again rather than staying empty.
                    if given.is_none() {
                        let _ = store.delete_note(note);
                    }
                    return Err(error);
                }
            }
        }
        _ => {}
    }
    let note = super::int(args, "note_id")?;
    if !store.list_notes()?.iter().any(|n| n.id == note && n.deleted_at.is_none()) {
        bail!("no active note {note}");
    }
    match name {
        "import_to_turtleneck" => {
            if args.get("consent") != Some(&json!(true)) {
                bail!("ask the user first: storing a note in Turtleneck needs their consent");
            }
            let path = dir.join("notes").join(format!("turtleneck-source-{note}-{}.json", super::now_ms()));
            let mut export = json!({"note_id": note, "path": path});
            if let Some(course) = args.get("course_id") {
                export["course_id"] = course.clone();
            }
            // A repository's exam: the chosen notes inside it, studied in the repository's own conversation.
            if let Some(ids) = args.get("note_ids").filter(|v| v.is_array()) {
                let inside = super::repository::descendants(store, note)?;
                if ids.as_array().unwrap().iter().any(|id| id.as_i64().is_none_or(|id| id != note && !inside.contains(&id))) {
                    bail!("note_ids must be notes inside repository {note}");
                }
                let mut scope = ids.as_array().unwrap().clone();
                scope.sort_by_key(Value::as_i64);
                scope.dedup();
                export["note_ids"] = json!(scope);
                if export.get("course_id").is_none() {
                    if let Some(course) = super::repository::course_of(dir, note)? { export["course_id"] = json!(course); }
                }
            }
            super::more::export_study_source(dir, store, &export)?;
            let result = runner(&["source-document", "import", "--input", &path.to_string_lossy(), "--consent"]);
            let _ = fs::remove_file(&path);
            let mut result = result?;
            result["conversation"] = json!(conversation(note));
            Ok(result)
        }
        "turtleneck_study" => {
            let mut event = args.get("event").filter(|e| e.is_object()).ok_or_else(|| anyhow!("event must be an object"))?.clone();
            let action = event["action"].as_str().unwrap_or_default().to_string();
            let action = action.as_str();
            let chat = study_conversation(dir, note, action)?;
            if matches!(action, "extract" | "extract_batch" | "generate") {
                exam_quality::shuffle_options(&mut event);
            }
            let event = &event;
            let issues = match action {
                "extract" | "extract_batch" | "generate" => exam_quality::review(exam_quality::submitted_questions(event)),
                "assemble" => review_assembly(&chat, event)?,
                _ => Vec::new(),
            };
            if !issues.is_empty() {
                return Ok(json!({
                    "status": "quality_review_required",
                    "hostOnly": {
                        "issues": issues,
                        "instruction": exam_quality::GUIDANCE,
                        "nextStep": if action == "assemble" {
                            "Replace rejected candidates before assembling. If there are too few sound candidates, explain the shortage."
                        } else {
                            "Revise these candidates and resubmit the same request. Omit any candidate you cannot substantiate and record the shortage."
                        }
                    }
                }));
            }
            let mut result = run_study(&chat, event)?;
            if let Some(exam) = result["examId"].as_str().filter(|_| action == "assemble") {
                ask_app_to_open(dir, exam);
                result["lapal"] = json!("Lapal opens this exam in its exam window by itself; tell the student it is open, or that it is under the note's 시험 menu if the app is closed.");
            }
            if let Some(host) = result.get_mut("hostOnly").and_then(Value::as_object_mut) {
                if let Some(questions) = host.get("reviewQuestions").and_then(Value::as_array) {
                    let issues = exam_quality::review(questions);
                    if !issues.is_empty() {
                        host.insert("lapalExcluded".into(), json!({"issues":issues,
                            "instruction":"Skip flagged questionIds in the proposed plan. Review alternatives from the catalog. Do not pad a short exam."}));
                    }
                }
                if matches!(action, "request" | "select" | "generate" | "extract" | "extract_batch" | "catalog" | "status") {
                    host.insert("lapalExamQuality".into(), json!(exam_quality::GUIDANCE));
                }
            }
            Ok(result)
        }
        _ => Ok(json!({"exams": exams(note)?})),
    }
}

fn run_study(chat: &str, event: &Value) -> Result<Value> {
    let mut file = tempfile::Builder::new().suffix(".json").tempfile()?;
    serde_json::to_writer(file.as_file_mut(), event)?;
    let path = file.path().to_string_lossy();
    runner(&["study", "--conversation", chat, "--event-file", &path])
}

/// The runner owns the candidate bank. Read the chosen candidates through its review
/// action, including cached ones, before allowing it to create the exam.
fn review_assembly(chat: &str, event: &Value) -> Result<Vec<Value>> {
    let Some(ids) = event["candidateIds"].as_array() else { return Ok(Vec::new()); };
    Ok(exam_quality::review(&read_candidates(chat, ids)?))
}

fn read_candidates(chat: &str, ids: &[Value]) -> Result<Vec<Value>> {
    let mut candidates = Vec::new();
    for batch in ids.chunks(5) {
        let result = run_study(chat, &json!({"action": "candidate", "candidateIds": batch}))?;
        let questions = result["hostOnly"]["questions"].as_array()
            .filter(|questions| questions.len() == batch.len() && questions.iter().zip(batch).all(|(q, id)| q["id"] == *id))
            .ok_or_else(|| anyhow!("Turtleneck did not return all candidates for exam review"))?;
        candidates.extend(questions.iter().cloned());
    }
    Ok(candidates)
}

pub fn conversation(note: i64) -> String {
    format!("peer-notes-note-{note}")
}

/// Each exam gets its own conversation, `peer-notes-note-<n>-<ms>`: Turtleneck keeps only a conversation's newest
/// exam live, so a new exam in the note's one conversation used to turn the one being sat into a read-only review.
/// A `request` starts a fresh one; the events after it go to the note's latest.
fn study_conversation(dir: &Path, note: i64, action: &str) -> Result<String> {
    let path = dir.join("turtleneck-conversations.json");
    let mut chats: serde_json::Map<String, Value> = fs::read(&path).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
    if action == "request" {
        let chat = format!("{}-{}", conversation(note), super::now_ms());
        chats.insert(note.to_string(), json!(chat));
        fs::write(&path, serde_json::to_vec(&chats)?)?;
        return Ok(chat);
    }
    Ok(chats.get(&note.to_string()).and_then(Value::as_str).map(str::to_string).unwrap_or_else(|| conversation(note)))
}

/// The note an exam conversation belongs to: `peer-notes-note-9` and `peer-notes-note-9-<anything>` are note 9's.
fn note_of(chat: &str) -> Option<i64> {
    chat.strip_prefix("peer-notes-note-")?.split('-').next()?.parse().ok()
}

/// Leaves a request for the running app to show a new exam (see ExamServer.followNewExams); it ignores stale ones.
fn ask_app_to_open(dir: &Path, exam: &str) {
    let folder = dir.join("notes").join("mcp-exam-opens");
    if fs::create_dir_all(&folder).is_ok() {
        let partial = folder.join(format!("{exam}.partial"));
        if fs::write(&partial, json!({"examId": exam, "created_ms": super::now_ms()}).to_string()).is_ok() {
            let _ = fs::rename(&partial, folder.join(format!("{exam}.open")));
        }
    }
}

/// The note's exams, newest first, each with the arguments that open it in Turtleneck's exam window: the
/// conversation for its live exam (answer, submit, retry), the exam id for older ones (read-only review).
pub fn exams(note: i64) -> Result<Vec<Value>> {
    exam_rows(Some(&conversation(note)))
}

/// Every exam Turtleneck has saved, from any chat or note, opened the same way.
pub fn all_exams() -> Result<Vec<Value>> {
    exam_rows(None)
}

fn exam_rows(only: Option<&str>) -> Result<Vec<Value>> {
    let path = data_dir().join("study-sessions.db");
    if !path.exists() {
        return Ok(Vec::new());
    }
    let db = Connection::open_with_flags(&path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let mut statement = db.prepare(
        "SELECT exam_id, created_at, title, question_count, phase, score, conversation FROM study_exams
         WHERE ?1 IS NULL OR conversation = ?1 OR conversation LIKE ?1 || '-%' ORDER BY created_at DESC, exam_id",
    )?;
    let rows = statement.query_map([only], |row| {
        Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?, row.get::<_, String>(2)?,
            row.get::<_, Option<i64>>(3)?, row.get::<_, String>(4)?, row.get::<_, Option<f64>>(5)?, row.get::<_, String>(6)?))
    })?.collect::<rusqlite::Result<Vec<_>>>()?;
    let mut seen = HashSet::new();
    Ok(rows.into_iter().map(|(id, created, title, count, phase, score, chat)| {
        let mut open = vec!["--conversation".to_string(), chat.clone()];
        // Only a chat's newest exam is live there; the rest open by id, read-only.
        if !seen.insert(chat.clone()) || phase == "finished" {
            open.extend(["--exam-id".to_string(), id.clone()]);
        }
        let note = note_of(&chat);
        json!({"examId": id, "createdAt": created, "title": title, "questionCount": count, "status": phase, "score": score, "open": open, "noteId": note})
    }).collect())
}

/// How each finished exam of a note went, per question: its concept, whether it was right, and whether a hint was
/// used or the student marked it as confusing. Read from Turtleneck's saved exam state; oldest exam first.
pub fn exam_outcomes(note: i64) -> Result<Vec<(String, Vec<Value>)>> {
    let path = data_dir().join("study-sessions.db");
    if !path.exists() {
        return Ok(Vec::new());
    }
    let db = Connection::open_with_flags(&path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let mut statement = db.prepare(
        "SELECT exam_id, state FROM study_exams WHERE (conversation = ?1 OR conversation LIKE ?1 || '-%') AND phase = 'finished' ORDER BY created_at, exam_id",
    )?;
    let rows = statement.query_map([conversation(note)], |row| Ok((row.get::<_, String>(0)?, row.get::<_, Option<String>>(1)?)))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows.into_iter().filter_map(|(id, state)| {
        let state: Value = serde_json::from_str(&state?).ok()?;
        let confused: HashSet<&str> = state["confusedIds"].as_array().into_iter().flatten().filter_map(Value::as_str).collect();
        let answers = state["history"].as_array()?.iter().filter_map(|h| {
            Some(json!({
                "concept": h["concept"].as_str()?,
                "correct": h["outcome"] == "correct",
                "hint": h["hintUsed"].as_bool().unwrap_or(false),
                "confused": h["questionId"].as_str().is_some_and(|q| confused.contains(q)),
            }))
        }).collect();
        Some((id, answers))
    }).collect())
}

/// What the student got wrong in one exam (finished or not): each question's text, their answer and the right one.
pub fn exam_mistakes(exam: &str) -> Result<Value> {
    let db = Connection::open_with_flags(data_dir().join("study-sessions.db"), OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let (title, chat, state): (String, String, String) = db.query_row(
        "SELECT title, conversation, state FROM study_exams WHERE exam_id = ?1", [exam], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
    let state: Value = serde_json::from_str(&state)?;
    let questions = state["questions"].as_array().cloned().unwrap_or_default();
    let mistakes: Vec<Value> = state["history"].as_array().into_iter().flatten().filter(|h| h["outcome"] != "correct").map(|h| {
        let question = questions.iter().find(|q| q["id"] == h["questionId"]).cloned().unwrap_or(Value::Null);
        // Answers can be numbers or lists for some question types; the app shows them as text.
        let text = |v: &Value| match v { Value::String(s) => json!(s), Value::Null => Value::Null, other => json!(other.to_string()) };
        json!({"concept": text(&h["concept"]), "question": text(&question["question"]), "submitted": text(&h["submitted"]),
               "answer": text(&question["answer"]), "explanation": text(&question["explanation"])})
    }).collect();
    Ok(json!({"examId": exam, "title": title, "noteId": note_of(&chat), "answered": state["history"].as_array().map_or(0, Vec::len), "mistakes": mistakes}))
}

/// Turtleneck has no way to delete an exam, so its rows go to Lapal's own `deleted-exams` folder (restorable)
/// and leave Turtleneck's database in one transaction.
pub fn delete_exam(dir: &Path, exam: &str) -> Result<()> {
    let mut db = Connection::open(data_dir().join("study-sessions.db"))?;
    let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    let (user, chat, created, title, count, phase, score, state): (String, String, String, String, Option<i64>, String, Option<f64>, String) = tx.query_row(
        "SELECT user, conversation, created_at, title, question_count, phase, score, state FROM study_exams WHERE exam_id = ?1", [exam],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?, r.get(7)?)))?;
    let pipeline: Option<String> = tx.query_row("SELECT state FROM study_pipelines WHERE user = ?1 AND exam_id = ?2", [&user, exam], |r| r.get(0)).ok();
    // The conversation's live session goes too when it is this exam, so it does not reappear as live.
    let session: Option<String> = tx.query_row("SELECT state FROM study_sessions WHERE user = ?1 AND conversation = ?2", [&user, &chat], |r| r.get::<_, String>(0)).ok()
        .filter(|s| serde_json::from_str::<Value>(s).is_ok_and(|v| v["examId"] == exam));
    let saved = json!({"deletedAt": super::now_ms(), "user": user, "examId": exam, "conversation": chat, "createdAt": created, "title": title,
                       "questionCount": count, "phase": phase, "score": score, "state": state, "pipeline": pipeline, "session": session});
    let folder = dir.join("deleted-exams");
    fs::create_dir_all(&folder)?;
    #[cfg(unix)]
    fs::set_permissions(&folder, <fs::Permissions as std::os::unix::fs::PermissionsExt>::from_mode(0o700))?;
    let path = folder.join(format!("{exam}.json"));
    fs::write(&path, saved.to_string())?;
    #[cfg(unix)]
    fs::set_permissions(&path, <fs::Permissions as std::os::unix::fs::PermissionsExt>::from_mode(0o600))?;
    tx.execute("DELETE FROM study_exams WHERE user = ?1 AND exam_id = ?2", [&saved["user"].as_str().unwrap(), exam])?;
    tx.execute("DELETE FROM study_pipelines WHERE user = ?1 AND exam_id = ?2", [&saved["user"].as_str().unwrap(), exam])?;
    if saved["session"].is_string() {
        tx.execute("DELETE FROM study_sessions WHERE user = ?1 AND conversation = ?2", [saved["user"].as_str().unwrap(), &chat])?;
    }
    tx.commit()?;
    Ok(())
}

/// Exams deleted from Lapal, newest first.
pub fn deleted_exams(dir: &Path) -> Result<Vec<Value>> {
    let mut found: Vec<Value> = fs::read_dir(dir.join("deleted-exams")).into_iter().flatten().flatten()
        .filter_map(|e| serde_json::from_slice::<Value>(&fs::read(e.path()).ok()?).ok())
        .map(|v| json!({"examId": v["examId"], "title": v["title"], "questionCount": v["questionCount"], "deletedAt": v["deletedAt"], "noteId": v["conversation"].as_str().and_then(note_of)}))
        .collect();
    found.sort_by_key(|v| -v["deletedAt"].as_i64().unwrap_or(0));
    Ok(found)
}

/// Puts a deleted exam back. Its live session returns only if the conversation has none since.
pub fn restore_exam(dir: &Path, exam: &str) -> Result<()> {
    if exam.contains(['/', '.']) { bail!("bad exam id"); }
    let path = dir.join("deleted-exams").join(format!("{exam}.json"));
    let saved: Value = serde_json::from_slice(&fs::read(&path)?)?;
    let text = |k: &str| saved[k].as_str().map(str::to_string);
    let mut db = Connection::open(data_dir().join("study-sessions.db"))?;
    let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    tx.execute("INSERT INTO study_exams (user, exam_id, conversation, created_at, title, question_count, phase, score, state) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)",
        rusqlite::params![text("user"), exam, text("conversation"), text("createdAt"), text("title"), saved["questionCount"].as_i64(), text("phase"), saved["score"].as_f64(), text("state")])?;
    if let Some(pipeline) = text("pipeline") {
        tx.execute("INSERT OR IGNORE INTO study_pipelines (user, exam_id, state) VALUES (?1,?2,?3)", rusqlite::params![text("user"), exam, pipeline])?;
    }
    if let Some(session) = text("session") {
        tx.execute("INSERT OR IGNORE INTO study_sessions (user, conversation, state) VALUES (?1,?2,?3)", rusqlite::params![text("user"), text("conversation"), session])?;
    }
    tx.commit()?;
    fs::remove_file(&path)?;
    Ok(())
}

/// The contract with Turtleneck: everything Lapal calls in it. Lapal always runs the newest Turtleneck
/// installed (see `skill_dir`), so a Turtleneck release is picked up as soon as Turtleneck updates itself, as long as
/// it still keeps this contract; `status` says what is missing when it does not. Raise `CONTRACT` when Lapal
/// starts relying on more, and `TESTED_WITH` with each Lapal release checked against a newer Turtleneck.
pub const CONTRACT: u32 = 1;
pub const TESTED_WITH: &str = "0.6.8";
const RUNNER_COMMANDS: [&str; 5] = ["resources", "context", "source-document", "study", "exam-history"];
const SCRIPTS: [&str; 4] = ["scripts/run_agent.py", "scripts/sync_tls.py", "scripts/exam_web.py", "scripts/update_turtleneck.py"];
const EXAM_COLUMNS: [&str; 8] = ["exam_id", "created_at", "title", "question_count", "phase", "score", "conversation", "state"];

/// Which Turtleneck is in use, whether it keeps the contract, and the newer release Turtleneck's own update check
/// last saw (its `update_turtleneck.py --auto`; applying one is the user's choice).
pub fn status() -> Value {
    let Ok(skill) = skill_dir() else {
        return json!({"installed": false, "contract": CONTRACT, "testedWith": TESTED_WITH, "ok": false, "missing": ["Turtleneck"]});
    };
    // A plugin cache folder is named for its version; the copy bundled in Lapal says it in VERSION.
    let version = fs::read_to_string(skill.join("../../VERSION")).map(|v| v.trim().to_string()).ok()
        .or_else(|| skill.parent().and_then(Path::parent).and_then(Path::file_name).map(|v| v.to_string_lossy().to_string()))
        .unwrap_or_default();
    let mut missing: Vec<String> = SCRIPTS.iter().filter(|s| !skill.join(s).is_file()).map(|s| s.to_string()).collect();
    let help = Command::new(python()).arg(skill.join("scripts/run_agent.py")).arg("--help").current_dir(&skill).output()
        .map(|o| String::from_utf8_lossy(&o.stdout).to_string()).unwrap_or_default();
    missing.extend(RUNNER_COMMANDS.iter().filter(|c| !help.contains(*c)).map(|c| format!("run_agent.py {c}")));
    let db = data_dir().join("study-sessions.db");
    if db.exists() {
        let columns: Vec<String> = Connection::open_with_flags(&db, OpenFlags::SQLITE_OPEN_READ_ONLY).ok()
            .and_then(|c| c.prepare("SELECT name FROM pragma_table_info('study_exams')").ok()
                .and_then(|mut q| q.query_map([], |r| r.get(0)).ok().map(|rows| rows.flatten().collect())))
            .unwrap_or_default();
        missing.extend(EXAM_COLUMNS.iter().filter(|c| !columns.iter().any(|x| x == *c)).map(|c| format!("study_exams.{c}")));
    }
    let remote = fs::read(data_dir().join("update-check.json")).ok()
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .and_then(|v| v["remoteVersion"].as_str().map(str::to_string));
    let newer = |a: &str, b: &str| {
        let parts = |v: &str| v.split('.').map(|p| p.parse::<u64>().unwrap_or(0)).collect::<Vec<_>>();
        parts(a) > parts(b)
    };
    json!({"installed": true, "bundled": bundled_skill().is_some_and(|b| b == skill), "version": version, "contract": CONTRACT, "testedWith": TESTED_WITH,
        "ok": missing.is_empty(), "missing": missing, "newerThanTested": newer(&version, TESTED_WITH),
        "remoteVersion": remote, "updateAvailable": remote.as_deref().is_some_and(|r| newer(r, &version))})
}

/// Runs Turtleneck's own updater: `check` looks for a new release, `apply` installs it (only on the user's request).
pub fn update(apply: bool) -> Result<Value> {
    let skill = skill_dir()?;
    if apply && bundled_skill().is_some_and(|bundled| bundled == skill) {
        bail!("This Turtleneck came with Lapal and updates with Lapal; install Turtleneck separately to update it on its own.");
    }
    let output = Command::new(python()).arg(skill.join("scripts/update_turtleneck.py"))
        .arg(if apply { "--apply" } else { "--force" }).current_dir(&skill).output()?;
    let said = String::from_utf8_lossy(&output.stdout).trim().chars().take(500).collect::<String>();
    if !output.status.success() {
        bail!("Turtleneck update failed: {said}{}", String::from_utf8_lossy(&output.stderr).trim().chars().take(300).collect::<String>());
    }
    let mut result = status();
    result["message"] = json!(said);
    Ok(result)
}

/// Assignments Turtleneck has saved, with course names and due times, as its runner reports them (no school request;
/// `check_assignments` refreshes them first).
pub fn assignments() -> Result<Vec<Value>> {
    let list = account_runner(&["assignments"])?;
    let context = account_runner(&["context"])?;
    let courses: HashMap<&str, &str> = context["data"]["activeCourses"].as_array().into_iter().flatten()
        .filter_map(|c| Some((c["id"].as_str()?, c["name"].as_str()?))).collect();
    Ok(list["data"].as_array().into_iter().flatten().map(|a| {
        let course = a["courseId"].as_str().unwrap_or("");
        json!({"id": a["id"], "course": courses.get(course).copied().unwrap_or(course), "title": a["title"],
            "dueAt": a["dueAt"], "status": a["submissionStatus"], "submittedAt": a["submittedAt"]})
    }).collect())
}

/// Turtleneck's fresh assignment check (`academic_watch.py --daily-report`): it asks TLS for current submission and
/// lecture status through its own sync, with its two-minute limit, and returns its report. A failed check is reported
/// as such, never estimated from older records.
pub fn check_assignments() -> Result<String> {
    let skill = skill_dir()?;
    let output = Command::new(python()).arg(skill.join("scripts/academic_watch.py")).arg("--daily-report")
        .current_dir(&skill).output()?;
    let report = String::from_utf8_lossy(&output.stdout).trim().to_string();
    if !output.status.success() {
        bail!("{}", if report.is_empty() { "Turtleneck's assignment check failed".to_string() } else { report });
    }
    Ok(report)
}

/// Everything Turtleneck keeps for this term in one listing: notices, course files, lecture videos and assignments,
/// each with its course id, from its stored records (no school request; "Check TLS" refreshes them).
pub fn feed() -> Result<Value> {
    let context = account_runner(&["context"])?;
    let courses: Vec<Value> = context["data"]["activeCourses"].as_array().into_iter().flatten()
        .filter_map(|c| Some(json!({"id": c["id"].as_str()?, "name": c["name"].as_str()?}))).collect();
    let notices = account_runner(&["notices"])?["data"].clone();
    let lectures = account_runner(&["lectures"])?["data"].clone();
    let files = materials()?;
    let tasks = assignments()?;
    Ok(json!({"courses": courses, "notices": notices, "lectures": lectures, "files": files, "assignments": tasks}))
}

/// One watched lecture's audio, through Turtleneck's lecture_audio.py (its completion, permission and format checks,
/// one lecture at a time). Returns its result: status SAVED with localPath, or SKIPPED/FAILED with the reason.
pub fn lecture_audio(id: &str) -> Result<Value> {
    if !id.strip_prefix("tls-lecture-").is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit())) {
        bail!("lecture id must look like tls-lecture-123");
    }
    let skill = skill_dir()?;
    let output = Command::new(python()).arg(skill.join("scripts/lecture_audio.py")).args(["--lecture-id", id])
        .env("PYTHONPATH", &skill).current_dir(&skill).output()?;
    let stdout = String::from_utf8_lossy(&output.stdout);
    // Progress lines come first; the result is the last line, JSON with secrets already redacted.
    let result: Value = stdout.lines().rev().find_map(|line| serde_json::from_str(line).ok())
        .ok_or_else(|| anyhow!("Turtleneck's lecture audio did not finish: {}", stdout.lines().last().unwrap_or("").trim()))?;
    result["data"].as_array().and_then(|d| d.first()).cloned()
        .ok_or_else(|| anyhow!("{}", result["answer"].as_str().unwrap_or("Turtleneck found no such watched lecture")))
}

/// What Turtleneck has learned about a course, from its study records (where its exams live): concepts with
/// importance, weakness, explanation and quotes; the analyses it saved per file; and the class notes it keeps
/// (exam format, what the professor said). Read only.
pub fn learning(course_id: &str, course_name: &str) -> Result<Value> {
    let name = course_name.split(" (").next().unwrap_or(course_name);
    let concepts = runner(&["study-insights", "--course", name, "--limit", "50"])?["data"]["concepts"].clone();
    let mut analyses = Vec::new();
    let mut offset = 0;
    // shortcut: reads at most 10 pages (200 records) of history; enough for one term's course.
    for _ in 0..10 {
        let page = runner(&["analysis-history", "--offset", &offset.to_string(), "--limit", "20"])?;
        let records = page["data"]["records"].as_array().cloned().unwrap_or_default();
        analyses.extend(records.into_iter().filter(|r| r["courseId"] == course_id)
            .map(|r| json!({"id": r["recordId"], "title": r["title"], "kind": r["kind"], "analyzedAt": r["analyzedAt"], "status": r["status"], "resourceId": r["resourceId"]})));
        match page["data"]["nextOffset"].as_str().and_then(|n| n.parse::<usize>().ok()) {
            Some(next) if next > offset => offset = next,
            _ => break,
        }
    }
    let notes = runner(&["study-notes", "--course", name])?["notes"].clone();
    Ok(json!({"concepts": concepts, "analyses": analyses, "notes": notes}))
}

/// The courses of this term, as Turtleneck lists them (id, name), to bind a repository to one.
pub fn courses() -> Result<Vec<Value>> {
    let context = account_runner(&["context"])?;
    Ok(context["data"]["activeCourses"].as_array().into_iter().flatten()
        .filter_map(|c| Some(json!({"id": c["id"].as_str()?, "name": c["name"].as_str()?}))).collect())
}

/// Files the app can turn into pages.
const IMPORTABLE: [&str; 11] = ["pdf", "png", "jpg", "jpeg", "pptx", "docx", "xlsx", "ppt", "doc", "odp", "hwpx"];

/// TLS course files Turtleneck has listed, with course names, as its runner reports them (no school request).
pub fn materials() -> Result<Vec<Value>> {
    let resources = account_runner(&["resources"])?;
    let context = account_runner(&["context"])?;
    let courses: HashMap<&str, &str> = context["data"]["activeCourses"].as_array().into_iter().flatten()
        .filter_map(|c| Some((c["id"].as_str()?, c["name"].as_str()?))).collect();
    Ok(resources["data"].as_array().into_iter().flatten().filter_map(|r| {
        let extension = r["extension"].as_str().unwrap_or("unknown").to_lowercase();
        if !IMPORTABLE.contains(&extension.as_str()) && !matches!(extension.as_str(), "mp4" | "webm") && r["downloadStatus"] != "PROHIBITED" {
            return None;
        }
        let course = r["courseId"].as_str().unwrap_or("");
        let local = r["localPath"].as_str().filter(|p| r["downloadStatus"] != "PROHIBITED" && Path::new(p).is_file());
        Some(json!({"id": r["id"], "courseId": course, "course": courses.get(course).copied().unwrap_or(course),
            "title": r["title"], "fileName": r["fileName"], "extension": extension, "status": if r["restrictionStatus"]=="PROHIBITED" && local.is_some() { json!("APPROVED_COPY") } else if r["restrictionStatus"]=="PROHIBITED" { json!("PROHIBITED") } else { r["downloadStatus"].clone() }, "localPath": local}))
    }).collect())
}

/// The file of TLS resource `id` and its title, downloaded by Turtleneck's sync (its permission checks, one file) if
/// it is not on this Mac yet.
pub fn fetch(id: &str) -> Result<(PathBuf, String)> {
    let valid = id.strip_prefix("tls-resource-").is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()));
    if !valid {
        bail!("{id} is not a TLS resource id (tls-resource-<number>)");
    }
    let find = || -> Result<Value> {
        materials()?.into_iter().find(|m| m["id"] == id).ok_or_else(|| anyhow!("Turtleneck has no importable TLS file {id}"))
    };
    let mut item = find()?;
    if item["status"] == "PROHIBITED" {
        bail!("this TLS file may not be downloaded");
    }
    if item["localPath"].is_null() {
        let skill = skill_dir()?;
        let output = Command::new(python()).arg(skill.join("scripts/sync_tls.py"))
            .args(["--resource-only", "--resource-id", id]).current_dir(&skill).output()?;
        item = find()?;
        if item["status"] == "PROHIBITED" || !output.status.success() || item["localPath"].is_null() {
            let said = String::from_utf8_lossy(if output.stderr.is_empty() { &output.stdout } else { &output.stderr }).to_string();
            let last = said.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("").chars().take(300).collect::<String>();
            bail!("Turtleneck could not download it ({}){}", item["status"].as_str().unwrap_or("unknown"),
                  if last.is_empty() { String::new() } else { format!(": {last}") });
        }
    }
    let title = item["title"].as_str().or(item["fileName"].as_str()).unwrap_or("TLS").to_string();
    Ok((PathBuf::from(item["localPath"].as_str().unwrap_or_default()), title))
}

/// Turtleneck's own TLS refresh (`sync_tls.py --ensure --metadata-only`): courses, notices, lectures and the file list,
/// without downloading files. `force` re-reads every course's activity list, which Turtleneck otherwise re-reads only
/// when a course looks changed (a course once read empty stays empty until then). Returns its last line.
pub fn sync(force: bool) -> Result<String> {
    let skill = skill_dir()?;
    let mut args = vec!["--ensure", "--metadata-only"];
    if force { args.push("--force"); }
    let output = Command::new(python()).arg(skill.join("scripts/sync_tls.py")).args(&args).current_dir(&skill).output()?;
    let said = String::from_utf8_lossy(if output.status.success() || output.stderr.is_empty() { &output.stdout } else { &output.stderr }).to_string();
    let last = said.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("").chars().take(300).collect::<String>();
    if !output.status.success() {
        bail!("{}", if last.is_empty() { "Turtleneck's TLS refresh failed".to_string() } else { last });
    }
    Ok(last)
}

/// Turtleneck's account connection (`sync_tls.py --connect`): it opens its one-use local login form in the browser,
/// where the student types the password; nothing secret passes through here. Started, not connected.
pub fn connect() -> Result<()> {
    let skill = skill_dir()?;
    Command::new(python()).arg(skill.join("scripts/sync_tls.py")).arg("--connect").current_dir(&skill)
        .stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null()).spawn()?;
    Ok(())
}

/// What the app runs to open an exam: Python and Turtleneck's scripts folder.
pub fn launcher() -> Result<Value> {
    // exam_web.py imports Turtleneck's features package without adding the skill folder to sys.path itself.
    let skill = skill_dir()?;
    Ok(json!({"python": python(), "script": skill.join("scripts/exam_web.py"), "pythonPath": skill}))
}

/// The runner on the school account Turtleneck has active. Without `--site` the runner reads its original database,
/// which its own sync (`academic_watch.py`, `sync_tls.py`) stops updating once an account profile exists; that is
/// how the calendar showed submitted work as not submitted. With several profiles the runner lists them and marks the
/// active one, which is then named. shortcut: TLS (tls.kku.ac.kr) only; take the site from Turtleneck if it adds others.
fn account_runner(args: &[&str]) -> Result<Value> {
    // Each runner start costs seconds of Python; while Turtleneck's databases and account file are unchanged the last
    // answer is still right, so it is kept beside Lapal's data and reused.
    let signature = turtleneck_signature();
    let cache = CACHE_DIR.get().map(|dir| dir.join("turtleneck-cache").join(format!("{}.json", args.join("_"))));
    if let Some(path) = &cache {
        if let Ok(saved) = fs::read(path).map_err(anyhow::Error::from).and_then(|b| Ok(serde_json::from_slice::<Value>(&b)?)) {
            if saved["signature"] == json!(signature) {
                return Ok(saved["result"].clone());
            }
        }
    }
    let result = account_runner_uncached(args)?;
    if let Some(path) = cache {
        let folder = path.parent().unwrap();
        if fs::create_dir_all(folder).is_ok() {
            #[cfg(unix)]
            let _ = fs::set_permissions(folder, <fs::Permissions as std::os::unix::fs::PermissionsExt>::from_mode(0o700));
            let _ = fs::write(&path, json!({"signature": signature, "result": result}).to_string());
            #[cfg(unix)]
            let _ = fs::set_permissions(&path, <fs::Permissions as std::os::unix::fs::PermissionsExt>::from_mode(0o600));
        }
    }
    Ok(result)
}

/// Lapal's data folder, for the Turtleneck answer cache; set once at start.
pub static CACHE_DIR: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();

/// Size and change time of Turtleneck's databases and account file: any sync or account switch changes it.
fn turtleneck_signature() -> String {
    let root = data_dir();
    let mut files = vec![root.join("university.db"), root.join("tls-account.json")];
    if let Ok(sites) = fs::read_dir(root.join("profiles")) {
        for site in sites.flatten() {
            for alias in fs::read_dir(site.path()).into_iter().flatten().flatten() {
                files.push(alias.path().join("university.db"));
            }
        }
    }
    files.sort();
    files.iter().map(|f| match fs::metadata(f) {
        Ok(m) => format!("{}:{}:{:?}", f.display(), m.len(), m.modified().ok()),
        Err(_) => format!("{}:-", f.display()),
    }).collect::<Vec<_>>().join("|")
}

fn account_runner_uncached(args: &[&str]) -> Result<Value> {
    const SITE: &str = "tls.kku.ac.kr";
    // The account found once serves the rest of this process: each runner start costs a few seconds.
    static ALIAS: std::sync::Mutex<Option<String>> = std::sync::Mutex::new(None);
    if let Some(alias) = ALIAS.lock().unwrap().clone() {
        return runner(&[&["--site", SITE, "--account-alias", alias.as_str()], args].concat());
    }
    let first = runner(&[&["--site", SITE], args].concat());
    let Ok(result) = first else { return runner(args) }; // no profile yet: the original database is the one in use
    if result.get("needsInput").is_none() {
        return Ok(result);
    }
    let active = result["data"]["profiles"].as_array().into_iter().flatten()
        .find(|p| p["active"] == true && p["site"] == SITE)
        .and_then(|p| p["alias"].as_str().map(str::to_string));
    match active {
        Some(alias) => {
            *ALIAS.lock().unwrap() = Some(alias.clone());
            runner(&[&["--site", SITE, "--account-alias", alias.as_str()], args].concat())
        }
        None => bail!("Turtleneck has several school accounts and none is active; choose one in Turtleneck"),
    }
}

fn runner(args: &[&str]) -> Result<Value> {
    let skill = skill_dir()?;
    let output = Command::new(python()).arg(skill.join("scripts/run_agent.py")).args(args).current_dir(&skill).output()?;
    // The runner prints JSON with secrets already redacted, failures included.
    match serde_json::from_slice::<Value>(&output.stdout) {
        Ok(result) if result.get("error").is_none() => Ok(result),
        Ok(result) => bail!("Turtleneck: {result}"),
        Err(_) => bail!("Turtleneck runner failed: {}{}", String::from_utf8_lossy(&output.stdout).trim(), String::from_utf8_lossy(&output.stderr).trim()),
    }
}

/// Turtleneck's data folder, as its runner resolves it.
fn data_dir() -> PathBuf {
    match env::var_os("UNIVERSITY_AGENT_DB") {
        Some(db) => PathBuf::from(db).parent().map(Path::to_path_buf).unwrap_or_default(),
        None => home().join(".university-agent"),
    }
}

/// The installed Turtleneck skill: `LAPAL_TURTLENECK`, else the newest version in the Codex or Claude plugin cache.
fn skill_dir() -> Result<PathBuf> {
    if let Some(dir) = env::var_os("LAPAL_TURTLENECK") {
        return Ok(PathBuf::from(dir));
    }
    let home = home();
    let roots = [home.join(".codex/plugins/cache/turtleneck/university-agent"), home.join(".claude/plugins/cache/kku-university-agent-local/university-agent")];
    let mut found: Vec<(Vec<u64>, PathBuf)> = Vec::new();
    // The copy that ships inside Lapal comes first, so an installed Turtleneck of the same or a newer version (which
    // its own updater keeps current) wins over it.
    if let Some(skill) = bundled_skill() {
        let version = fs::read_to_string(skill.join("../../VERSION")).unwrap_or_default();
        if let Ok(version) = version.trim().split('.').map(str::parse).collect::<Result<Vec<u64>, _>>() {
            found.push((version, skill));
        }
    }
    for root in roots {
        for entry in fs::read_dir(&root).into_iter().flatten().flatten() {
            let name = entry.file_name().to_string_lossy().to_string();
            let Ok(version) = name.split('.').map(str::parse).collect::<Result<Vec<u64>, _>>() else { continue };
            let skill = entry.path().join("skills/university-agent");
            if skill.join("scripts/run_agent.py").is_file() {
                found.push((version, skill));
            }
        }
    }
    found.into_iter().max_by(|a, b| a.0.cmp(&b.0)).map(|(_, skill)| skill)
        .ok_or_else(|| anyhow!("Turtleneck is not installed (set LAPAL_TURTLENECK to its skill folder)"))
}

/// Turtleneck bundled in the app: `Resources/Turtleneck/skills/university-agent`, beside this core executable.
fn bundled_skill() -> Option<PathBuf> {
    let skill = env::current_exe().ok()?.parent()?.join("Turtleneck/skills/university-agent");
    skill.join("scripts/run_agent.py").is_file().then_some(skill)
}

fn python() -> PathBuf {
    if let Some(path) = env::var_os("LAPAL_PYTHON") {
        return PathBuf::from(path);
    }
    // Apps do not get the shell's PATH; Turtleneck wants a current Python, which /usr/bin's 3.9 may not be.
    ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"].iter().map(PathBuf::from)
        .find(|p| p.is_file()).unwrap_or_else(|| PathBuf::from("/usr/bin/python3"))
}

fn home() -> PathBuf {
    env::var_os("HOME").map(PathBuf::from).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_turtleneck_missing_a_contracted_script_is_reported() {
        let dir = tempfile::tempdir().unwrap();
        let skill = dir.path().join("9.9.9/skills/university-agent");
        fs::create_dir_all(skill.join("scripts")).unwrap();
        fs::write(skill.join("scripts/run_agent.py"), "print('resources context source-document study exam-history')").unwrap();
        env::set_var("LAPAL_TURTLENECK", &skill);
        let status = status();
        env::remove_var("LAPAL_TURTLENECK");
        assert_eq!(status["version"], "9.9.9");
        assert_eq!(status["ok"], false);
        assert!(status["missing"].as_array().unwrap().iter().any(|m| m == "scripts/sync_tls.py"));
        assert_eq!(status["newerThanTested"], true);
    }

    #[test]
    fn a_notes_live_exam_opens_by_conversation_and_older_ones_by_id() {
        let dir = tempfile::tempdir().unwrap();
        let db = Connection::open(dir.path().join("study-sessions.db")).unwrap();
        db.execute_batch("CREATE TABLE study_exams (user TEXT, exam_id TEXT, conversation TEXT, created_at TEXT, title TEXT, question_count INTEGER, phase TEXT, score REAL, state TEXT);
            INSERT INTO study_exams VALUES ('u','old','peer-notes-note-7','2026-12-01','1회',10,'finished',80,'{}');
            INSERT INTO study_exams VALUES ('u','new','peer-notes-note-7','2026-12-02','2회',20,'question',NULL,'{}');
            INSERT INTO study_exams VALUES ('u','x','peer-notes-note-70','2026-12-03','other',5,'question',NULL,'{}');").unwrap();
        // shortcut: sets the process environment, so this is the only test that may touch UNIVERSITY_AGENT_DB.
        unsafe { env::set_var("UNIVERSITY_AGENT_DB", dir.path().join("university.db")) };
        let exams = exams(7).unwrap();
        assert_eq!(exams.len(), 2);
        assert_eq!(exams[0]["open"], json!(["--conversation", "peer-notes-note-7"]));
        assert_eq!(exams[1]["open"], json!(["--conversation", "peer-notes-note-7", "--exam-id", "old"]));
    }
}
