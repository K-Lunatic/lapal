//! A concept resolves to cited sections in the current snapshot, never an entire
//! course just because it happens to share a concept name.
use super::{data_dir, runner, study_conversation};
use anyhow::{ensure, Result};
use rusqlite::{Connection, OpenFlags, OptionalExtension};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
};

type Index = BTreeMap<String, BTreeSet<String>>;
fn index(pipeline: &Value, source: &Value) -> Index {
    let locations: BTreeSet<_> = source["sections"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|s| s["location"].as_str())
        .collect();
    let mut found = Index::new();
    let learning = pipeline["units"]
        .as_array()
        .into_iter()
        .flatten()
        .flat_map(|u| u["learning"].as_array().into_iter().flatten());
    for item in learning.chain(pipeline["candidates"].as_array().into_iter().flatten()) {
        let Some(name) = item["concept"]
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            continue;
        };
        for evidence in item["evidence"].as_array().into_iter().flatten() {
            if let Some(loc) = evidence["location"]
                .as_str()
                .filter(|s| locations.contains(s))
            {
                found.entry(name.into()).or_default().insert(loc.into());
            }
        }
    }
    found
}

fn restrict(source: &mut Value, found: &Index, selected: &[String]) -> Result<()> {
    ensure!(!selected.is_empty(), "choose concepts");
    let mut keep = BTreeSet::new();
    for name in selected {
        let locations = found
            .get(name)
            .ok_or_else(|| anyhow::anyhow!("concept no longer in this source"))?;
        keep.extend(locations.iter().cloned());
    }
    source["sections"]
        .as_array_mut()
        .unwrap()
        .retain(|s| s["location"].as_str().is_some_and(|v| keep.contains(v)));
    ensure!(
        !source["sections"].as_array().unwrap().is_empty(),
        "no matching evidence"
    );
    Ok(())
}

pub(super) fn run(
    dir: &Path,
    note: i64,
    key: &str,
    mut source: Value,
    input: &Value,
) -> Result<Value> {
    let path = data_dir().join("study-sessions.db");
    let mut pipeline = Value::Null;
    let mut pending = None;
    if path.exists() {
        let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        let chat = format!("peer-prep-{note}-{key}");
        let state:Option<String>=db.query_row("SELECT p.state FROM study_pipelines p JOIN study_sessions s ON p.user=s.user AND p.exam_id='conversation:'||s.conversation WHERE s.conversation=?1",[chat],|r|r.get(0)).optional()?;
        if let Some(s) = state {
            pipeline = serde_json::from_str(&s)?;
        }
        let current = study_conversation(dir, note, "status")?;
        pending=db.query_row("SELECT json_extract(state,'$.selection.sourceDocumentId') FROM study_sessions WHERE conversation=?1 AND json_extract(state,'$.phase') IN ('extracting','assembling')",[current],|r|r.get::<_,Option<String>>(0)).optional()?.flatten();
    }
    let mut found = index(&pipeline, &source);
    // Explicit search also works before the first AI pass.
    for term in input["keywords"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
    {
        let query = term.trim().to_lowercase();
        if query.is_empty() || found.contains_key(term) {
            continue;
        }
        for section in source["sections"].as_array().unwrap() {
            if section["text"]
                .as_str()
                .is_some_and(|s| s.to_lowercase().contains(&query))
            {
                found
                    .entry(term.into())
                    .or_default()
                    .insert(section["location"].as_str().unwrap().into());
            }
        }
    }
    if input["action"] == "concepts" {
        // In teaching order: by where each concept first appears in the sources (notes in order, pages, then
        // recordings), so the student can pick a stretch of the course; the first place is shown beside it.
        let order: std::collections::HashMap<&str, usize> = source["sections"].as_array().into_iter().flatten().enumerate()
            .filter_map(|(i, s)| Some((s["location"].as_str()?, i))).collect();
        let mut topics: Vec<(usize, Value)> = found
            .iter()
            .map(|(name, locations)| {
                let recordings = locations.iter().filter(|l| l.contains("녹음 ")).count();
                let first = locations.iter().filter_map(|l| order.get(l.as_str()).map(|i| (*i, l.clone()))).min();
                (first.as_ref().map_or(usize::MAX, |f| f.0),
                 json!({"name":name,"pages":locations.len()-recordings,"minutes":recordings,"first":first.map(|f| f.1)}))
            })
            .collect();
        topics.sort_by(|a, b| a.0.cmp(&b.0));
        let topics: Vec<Value> = topics.into_iter().map(|(_, t)| t).collect();
        return Ok(json!({"key":key,"topics":topics,"pending":pending}));
    }
    ensure!(
        input["key"] == key && input["consent"] == true,
        "check scope and consent"
    );
    let selected: Vec<String> = serde_json::from_value(input["selected"].clone())?;
    restrict(&mut source, &found, &selected)?;
    let tmp = tempfile::tempdir()?;
    let path = tmp.path().join("source.json");
    std::fs::write(&path, serde_json::to_vec(&source)?)?;
    let saved = runner(&[
        "source-document",
        "import",
        "--input",
        &path.to_string_lossy(),
        "--consent",
    ])?;
    Ok(
        json!({"document":saved["data"]["documentId"],"sections":source["sections"].as_array().unwrap().len()}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn scope_merges_transcript_and_page_and_fails_closed() {
        let mut source = json!({"sections":[{"location":"페이지 1"},{"location":"페이지 2"},{"location":"녹음 x · 1분"}]});
        let data = json!({"units":[{"learning":[{"concept":"스택","evidence":[{"location":"페이지 1"},{"location":"삭제됨"}]}]}],"candidates":[{"concept":"스택","evidence":[{"location":"녹음 x · 1분"}]}]});
        let map = index(&data, &source);
        assert!(restrict(&mut source, &map, &["큐".into()]).is_err());
        restrict(&mut source, &map, &["스택".into()]).unwrap();
        assert_eq!(
            source["sections"],
            json!([{"location":"페이지 1"},{"location":"녹음 x · 1분"}])
        );
    }
}
