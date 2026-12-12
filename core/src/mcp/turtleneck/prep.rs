//! The runner caches a file after extraction, before assembly. Never use a live exam's
//! conversation, and never let the background model choose a runner action.
use super::{exam_quality, run_study, runner};
use crate::{
    mcp::{more, repository},
    notes::NoteStore,
};
use anyhow::{bail, ensure, Result};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{fs, path::Path};

// Some adapters spell single-choice as multiple_choice. Use the runner's
// canonical name only for questions with one explicit answer.
fn normalize_choice(data: &mut Value) {
    let alias = |q: &Value| q["type"] == "multiple_choice";
    let default_alias = alias(&data["questionDefaults"]);
    let Some(questions) = data.get("questions").and_then(Value::as_array) else {
        return;
    };
    if !questions.iter().any(|q| alias(q) || default_alias)
        || questions.iter().any(|q| {
            (alias(q) || (default_alias && q["type"].is_null()))
                && (!q["answerIndex"].is_u64() || !q["options"].is_array())
        })
    {
        return;
    }
    if default_alias {
        data["questionDefaults"]["type"] = json!("mcq");
    }
    for field in ["types", "questions"] {
        for item in data
            .get_mut(field)
            .and_then(Value::as_array_mut)
            .into_iter()
            .flatten()
        {
            if alias(item) {
                item["type"] = json!("mcq");
            }
        }
    }
}

fn extraction(input: &Value) -> Result<Value> {
    let mut event = if let Some(items) = input["items"].as_array() {
        ensure!(
            !items.is_empty() && input["batchRequestId"].is_string(),
            "missing batch"
        );
        json!({"action":"extract_batch","batchRequestId":input["batchRequestId"],"items":items})
    } else {
        ensure!(
            input["requestId"].is_string() && input["data"].is_object(),
            "missing extraction"
        );
        json!({"action":"extract","requestId":input["requestId"],"data":input["data"]})
    };
    // Validate across parts, using positions rather than model-supplied ids (often
    // absent or repeated). Keep sound siblings and their grounded learning records.
    let indexed: Vec<_> = exam_quality::submitted_questions(&event)
        .cloned()
        .enumerate()
        .map(|(index, mut q)| {
            if q.is_object() {
                q["id"] = json!(index.to_string());
            }
            q
        })
        .collect();
    let issues = exam_quality::review(&indexed);
    let rejected: std::collections::HashSet<_> = issues
        .iter()
        .filter_map(|issue| issue["questionId"].as_str()?.parse::<usize>().ok())
        .collect();
    let mut index = 0;
    let mut filter = |data: &mut Value| {
        normalize_choice(data);
        if let Some(list) = data.get_mut("questions").and_then(Value::as_array_mut) {
            let original = list.len();
            list.retain(|_| {
                let keep = !rejected.contains(&index);
                index += 1;
                keep
            });
            if list.len() < original
                && data["shortageReason"]
                    .as_str()
                    .unwrap_or("")
                    .trim()
                    .is_empty()
            {
                data["shortageReason"] =
                    json!("Candidates excluded during duplicate and quality checks.");
            }
        }
    };
    if let Some(items) = event.get_mut("items").and_then(Value::as_array_mut) {
        for item in items {
            if let Some(data) = item.get_mut("data") {
                filter(data);
            }
        }
    } else {
        filter(&mut event["data"]);
    }
    exam_quality::shuffle_options(&mut event);
    Ok(event)
}

// The runner's count includes unused alternatives and near duplicates from other
// batches. Check its diversified selection first and only fetch more if needed.
fn shortlist(chat: &str, result: &Value) -> Result<Value> {
    let host = &result["hostOnly"];
    let mut pool = host["reviewQuestions"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    if let Some(ids) = host["reviewRemainingIds"].as_array() {
        pool.extend(super::read_candidates(chat, ids)?);
    }
    let mut page = result;
    let mut next;
    loop {
        let issues = exam_quality::review(&pool);
        let valid: Vec<_> = pool
            .iter()
            .filter(|q| !issues.iter().any(|i| i["questionId"] == q["id"]))
            .take(30)
            .collect();
        let summary = json!({"ready":valid.len(), "reused":result["reusedFiles"]});
        if valid.len() >= 30 {
            return Ok(summary);
        }
        let ids: Vec<_> = page["hostOnly"]["candidates"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|item| !pool.iter().any(|q| q["id"] == item["id"]))
            .map(|item| item["id"].clone())
            .collect();
        if !ids.is_empty() {
            pool.extend(super::read_candidates(chat, &ids)?);
            continue;
        }
        let Some(offset) = page["nextOffset"].as_u64() else {
            return Ok(summary);
        };
        ensure!(
            offset > page["offset"].as_u64().unwrap_or(0),
            "invalid catalog offset"
        );
        next = run_study(
            chat,
            &json!({"action":"catalog","offset":offset,"limit":20}),
        )?;
        next["offset"] = json!(offset);
        page = &next;
    }
}

pub fn step(dir: &Path, note: i64, input: &Value) -> Result<Value> {
    let action = input["action"].as_str().unwrap_or("");
    let language = input["language"].as_str().unwrap_or("ko");
    let mut store = NoteStore::open(&dir.join("notes"))?;
    let repo = repository::load(dir)?[note.to_string()].is_object();
    ensure!(input["repository"] == repo, "scope changed");
    let mut args = json!({"note_id":note});
    if repo {
        let mut ids = repository::descendants(&store, note)?;
        if !more::note_sections(dir, &mut store, note, "")?.is_empty() {
            ids.push(note);
        }
        ids.sort_unstable();
        if ids.is_empty() {
            return Ok(json!({"empty":true}));
        }
        args["note_ids"] = json!(ids);
        args["course_id"] = json!(repository::course_of(dir, note)?);
    }
    let source = match more::study_source(dir, &mut store, &args) {
        Err(e) if e.is::<more::EmptyStudySource>() => return Ok(json!({"empty":true})),
        other => other?,
    };
    let bytes = serde_json::to_vec(&source)?;
    let mut digest = Sha256::new();
    digest.update(language);
    digest.update(&bytes);
    let key = hex::encode(digest.finalize());
    if matches!(action, "concepts" | "scope") {
        return super::scope::run(dir, note, &key, source, input);
    }
    if action == "check" {
        return Ok(json!({"key":key}));
    }
    if input["key"] != key {
        return Ok(json!({"changed":true}));
    }
    let chat = format!("peer-prep-{note}-{key}");
    let event = match action {
        "start" => {
            let tmp = tempfile::tempdir()?;
            let path = tmp.path().join("source.json");
            fs::write(&path, bytes)?;
            let saved = runner(&[
                "source-document",
                "import",
                "--input",
                &path.to_string_lossy(),
                "--consent",
            ])?;
            let doc = saved["data"]["documentId"]
                .as_str()
                .ok_or_else(|| anyhow::anyhow!("no document"))?;
            json!({"action":"request","selection":{"sourceDocumentId":doc},
                "settings":{"count":30,"difficulty":"easy","mode":"quiz","choices":4,"delivery":"web","language":language}})
        }
        "resume" => json!({"action":"status"}),
        "save" => extraction(&input["reply"])?,
        _ => bail!("unknown preparation step"),
    };
    let result = run_study(&chat, &event)?;
    ensure!(
        result["failures"].as_array().is_none_or(Vec::is_empty),
        "incomplete sources"
    );
    if result["needsAssembly"] == true && result["status"] == "assembling" {
        return shortlist(&chat, &result);
    }
    ensure!(
        result["needsExtraction"] == true,
        "unexpected study state: {}",
        result["status"]
    );
    let mut host = result["hostOnly"].clone();
    host["quality"] = json!(exam_quality::GUIDANCE);
    Ok(json!({"batch":host,"progress":result["progress"]}))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn normalize_single_choice_only() {
        let mut data = json!({"questionDefaults":{"type":"multiple_choice"},"types":[{"type":"multiple_choice"}],
            "questions":[{"options":["a","b"],"answerIndex":1}]});
        normalize_choice(&mut data);
        assert_eq!(data["types"][0]["type"], "mcq");
        assert_eq!(data["questionDefaults"]["type"], "mcq");
    }

    #[test]
    fn bad_candidates_do_not_block_the_rest_of_the_source() -> Result<()> {
        let event = extraction(&json!({"batchRequestId":"b","items":[
            {"requestId":"1","data":{"questions":[{"id":"q","question":"큐의 동작은?"}]}},
            {"requestId":"2","data":{"questions":[{"id":"q","question":"큐의 동작은!"},
                {"id":"q","question":"스택의 동작은?"}]}}
        ]}))?;
        assert_eq!(exam_quality::submitted_questions(&event).count(), 2);
        assert_eq!(
            event["items"][1]["data"]["questions"][0]["question"],
            "스택의 동작은?"
        );
        assert!(event["items"][1]["data"]["shortageReason"].is_string());
        let plan = json!({"totalCandidates":3,"hostOnly":{"reviewQuestions":[
            {"id":"c1","question":"큐의 동작은?"},{"id":"c2","question":"큐의 동작은!"},
            {"id":"c3","question":"스택의 동작은?"}]}});
        assert_eq!(shortlist("test", &plan)?["ready"], 2);
        Ok(())
    }

    #[test]
    fn model_cannot_create_an_exam() {
        assert!(extraction(&json!({"action":"assemble"})).is_err());
        let e = extraction(
            &json!({"action":"assemble","requestId":"abc","data":{},"candidateIds":["c1"]}),
        )
        .unwrap();
        assert_eq!(e, json!({"action":"extract","requestId":"abc","data":{}}));
    }

    #[test]
    fn change_of_transcript_invalidates_pending_result() -> Result<()> {
        let root = tempfile::tempdir()?;
        let dir = root.path();
        let store = NoteStore::open(&dir.join("notes"))?;
        let id = store.create_note("class")?;
        let child = store.create_child_note("week", Some(id))?;
        fs::write(
            dir.join("repositories.json"),
            json!({id.to_string():{"courseId":"abc"}}).to_string(),
        )?;
        fs::create_dir_all(dir.join("recordings"))?;
        let write = |text: &str| {
            fs::write(
                dir.join("recordings/test.json"),
                json!({"id":"test","noteID":child,"transcript":[{"start":0,"end":2,"text":text}]})
                    .to_string(),
            )
        };
        let check = json!({"action":"check","repository":true});
        write("hello")?;
        let before = step(dir, id, &check)?;
        assert_eq!(before, step(dir, id, &check)?);
        write("updated")?;
        assert_ne!(before, step(dir, id, &check)?);
        assert_eq!(
            step(
                dir,
                id,
                &json!({"action":"save","key":before["key"],"repository":true})
            )?["changed"],
            true
        );
        fs::remove_file(dir.join("recordings/test.json"))?;
        assert_eq!(step(dir, id, &check)?["empty"], true);
        Ok(())
    }
}
