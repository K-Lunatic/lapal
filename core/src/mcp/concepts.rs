//! A repository's concepts, kept apart by where their weight comes from:
//! - from the material: Turtleneck's analysis (importance from the files, weakness from past answers, explanation and
//!   quotes), read through its runner;
//! - from the professor: concepts an AI drew out of what the professor stressed (lecture moments Lapal caught live,
//!   Turtleneck's saved class notes), saved here with their evidence.
//! Plus the user's understanding of each concept, and links between concepts with weights, drawn as a graph.
//! Kept in `concepts/<repository>.json` in the data folder.

use super::{more, repository, string, turtleneck};
use crate::notes::NoteStore;
use anyhow::{anyhow, bail, Result};
use serde_json::{json, Map, Value};
use std::{collections::HashSet, fs, path::Path};

pub const LEVELS: [&str; 5] = ["unchecked", "unknown", "confused", "understood", "solid"];

pub(crate) fn tools() -> Vec<Value> {
    let id = json!({"type": "integer"});
    vec![
        json!({"name": "get_course_concepts", "description": "A repository's concepts, in two separate lists: from the material (Turtleneck's analysis: importance, weakness, explanation, quotes) and from the professor (saved emphasized concepts, plus the raw moments: lecture cues caught live and class notes). Also the user's understanding level per concept and the concept links. Read this before explaining a concept or planning study.",
            "inputSchema": {"type": "object", "properties": {"repository_id": id}, "required": ["repository_id"]}}),
        json!({"name": "save_emphasized_concepts", "description": "Saves the concepts the professor stressed in a repository's course, drawn from get_course_concepts' professor moments and the lecture transcripts: each with why it matters (as the professor put it) and evidence (source, location, quote). Replaces the saved list. Do not add concepts nobody stressed.",
            "inputSchema": {"type": "object", "properties": {"repository_id": id, "concepts": {"type": "array", "items": {"type": "object", "properties": {
                "name": {"type": "string"}, "why": {"type": "string"}, "weight": {"type": "integer", "description": "1–5, how strongly it was stressed"},
                "evidence": {"type": "array", "items": {"type": "object", "properties": {"source": {"type": "string"}, "location": {"type": "string"}, "quote": {"type": "string"}}}}
            }, "required": ["name", "why"]}}}, "required": ["repository_id", "concepts"]}}),
        json!({"name": "set_concept_level", "description": "Records how well the user understands a concept, after checking it with them (never from a guess): unknown, confused, understood or solid, with a short note of what they got right or wrong.",
            "inputSchema": {"type": "object", "properties": {"repository_id": id, "concept": {"type": "string"}, "level": {"type": "string", "enum": ["unknown", "confused", "understood", "solid"]}, "note": {"type": "string"}}, "required": ["repository_id", "concept", "level"]}}),
        json!({"name": "link_concepts", "description": "Saves links between a repository's concepts (prerequisite, part of, contrasts with, used in), each with a weight 1–5, for the concept graph. Adds to the saved links.",
            "inputSchema": {"type": "object", "properties": {"repository_id": id, "links": {"type": "array", "items": {"type": "object", "properties": {
                "from": {"type": "string"}, "to": {"type": "string"}, "relation": {"type": "string"}, "weight": {"type": "integer"}
            }, "required": ["from", "to"]}}}, "required": ["repository_id", "links"]}}),
    ]
}

pub(crate) fn call(dir: &Path, store: &mut NoteStore, name: &str, args: &Value) -> Result<Value> {
    let repo = super::int(args, "repository_id")?;
    let mut saved = load(dir, repo)?;
    match name {
        "get_course_concepts" => return overview(dir, store, repo),
        "save_emphasized_concepts" => {
            let concepts = args.get("concepts").and_then(Value::as_array).ok_or_else(|| anyhow!("concepts must be a list"))?;
            if concepts.len() > 200 {
                bail!("at most 200 concepts");
            }
            saved["professor"] = json!(concepts.iter().filter(|c| c["name"].as_str().is_some_and(|n| !n.trim().is_empty())).cloned().collect::<Vec<_>>());
        }
        "set_concept_level" => {
            let level = string(args, "level")?;
            if !LEVELS.contains(&level.as_str()) {
                bail!("level must be one of {LEVELS:?}");
            }
            let note = args.get("note").and_then(Value::as_str).unwrap_or("");
            set_level_in(&mut saved, &string(args, "concept")?, &level, note);
        }
        "link_concepts" => {
            let links = args.get("links").and_then(Value::as_array).ok_or_else(|| anyhow!("links must be a list"))?;
            let list = saved["links"].as_array_mut().unwrap();
            for link in links {
                if link["from"].as_str().is_some() && link["to"].as_str().is_some() && link["from"] != link["to"] {
                    list.retain(|l| !(l["from"] == link["from"] && l["to"] == link["to"]));
                    list.push(json!({"from": link["from"], "to": link["to"], "relation": link["relation"], "weight": link["weight"].as_i64().unwrap_or(2).clamp(1, 5)}));
                }
            }
        }
        _ => bail!("unknown tool {name}"),
    }
    save(dir, repo, &saved)?;
    Ok(json!({"ok": true}))
}

fn path(dir: &Path, repo: i64) -> std::path::PathBuf {
    dir.join("concepts").join(format!("{repo}.json"))
}

fn load(dir: &Path, repo: i64) -> Result<Value> {
    let mut data = match fs::read(path(dir, repo)) {
        Ok(bytes) => serde_json::from_slice(&bytes)?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => json!({}),
        Err(error) => return Err(error.into()),
    };
    for (key, empty) in [("professor", json!([])), ("levels", json!({})), ("links", json!([]))] {
        if data.get(key).is_none() {
            data[key] = empty;
        }
    }
    Ok(data)
}

fn save(dir: &Path, repo: i64, data: &Value) -> Result<()> {
    let folder = dir.join("concepts");
    fs::create_dir_all(&folder)?;
    let temporary = folder.join(format!("{repo}.json.{}", std::process::id()));
    fs::write(&temporary, serde_json::to_vec_pretty(data)?)?;
    #[cfg(unix)]
    fs::set_permissions(&temporary, <fs::Permissions as std::os::unix::fs::PermissionsExt>::from_mode(0o600))?;
    fs::rename(temporary, path(dir, repo))?;
    Ok(())
}

fn set_level_in(saved: &mut Value, concept: &str, level: &str, note: &str) {
    let levels: &mut Map<String, Value> = saved["levels"].as_object_mut().unwrap();
    levels.insert(concept.trim().to_string(), json!({"level": level, "note": note, "at": super::now_ms()}));
}

/// From the app: the user sets their own level on a concept.
pub fn set_level(dir: &Path, repo: i64, concept: &str, level: &str) -> Result<Value> {
    if !LEVELS.contains(&level) {
        bail!("level must be one of {LEVELS:?}");
    }
    let mut saved = load(dir, repo)?;
    set_level_in(&mut saved, concept, level, "");
    save(dir, repo, &saved)?;
    Ok(json!({"ok": true}))
}

/// Everything the concept screen and an AI need, the two kinds of concept kept apart.
pub fn overview(dir: &Path, store: &mut NoteStore, repo: i64) -> Result<Value> {
    let listing = repository::list(dir, store)?;
    let info = listing["repositories"].as_array().into_iter().flatten().find(|r| r["id"] == repo).cloned()
        .ok_or_else(|| anyhow!("note {repo} is not a repository"))?;
    let course_id = info["courseId"].as_str().unwrap_or("");
    let course_name = info["courseName"].as_str().unwrap_or("");
    let mut saved = load(dir, repo)?;
    if apply_exam_results(&mut saved, repo) {
        save(dir, repo, &saved)?;
    }
    // A repository without a course has no Turtleneck material; only what was saved here.
    let found = if course_id.is_empty() { Err(anyhow!("This repository is not linked to a course.")) } else { turtleneck::learning(dir, course_id, course_name) };
    let (mut material, analyses, class_notes, problem) = match found {
        Ok(found) => (found["concepts"].clone(), found["analyses"].clone(), found["notes"].clone(), Value::Null),
        Err(error) => (json!([]), json!([]), json!([]), json!(format!("{error:#}"))),
    };
    // What the professor stressed, as Lapal heard it live: markers in recordings of this repository's notes.
    let notes: HashSet<i64> = repository::descendants(store, repo)?.into_iter().chain([repo]).collect();
    let titles: std::collections::HashMap<i64, String> = store.list_notes()?.into_iter().map(|n| (n.id, n.title)).collect();
    let mut moments = Vec::new();
    for (_, recording) in more::recordings(dir)? {
        let Some(note) = recording["noteID"].as_i64().filter(|n| notes.contains(n)) else { continue };
        for marker in recording["markers"].as_array().into_iter().flatten() {
            let text = marker["note"].as_str().unwrap_or("");
            if text.starts_with('[') {
                moments.push(json!({"note": titles.get(&note), "noteId": note, "recording": recording["id"], "seconds": marker["seconds"], "text": text}));
            }
        }
    }
    // Turtleneck's material concepts come from every analysis of the course (the midterm's too). One is in the notes
    // now when a quote it rests on is in their text; the professor's are out when they rest on a midterm report.
    let squash = |text: &str| text.chars().filter(|c| !c.is_whitespace()).collect::<String>();
    let mut corpus = String::new();
    for id in &notes {
        for section in more::note_sections(dir, store, *id, "").unwrap_or_default() {
            corpus.push_str(&squash(section["text"].as_str().unwrap_or("")));
        }
    }
    let active_scope = material.as_array().into_iter().flatten().any(|concept| concept["activeScope"] == true);
    if active_scope {
        // The active re-analysis is the visible study set. Keep professor
        // emphasis only when its evidence is actually present in this scope;
        // this lets transcript cues such as “직접 해 보세요” survive while
        // preventing older midterm-only markers from leaking back in.
        if let Some(items) = saved["professor"].as_array_mut() {
            items.retain(|concept| {
                !concept["evidence"].as_array().into_iter().flatten().any(|e| {
                    e["source"].as_str().is_some_and(|t| t.contains("중간고사"))
                        || e["location"].as_str().is_some_and(|t| t.contains("중간고사"))
                        || e["quote"].as_str().is_some_and(|t| {
                            let normalized = squash(t);
                            normalized.len() >= 4 && corpus.contains(&normalized)
                        }) == false
                })
            });
        }
        // Every completed transcript is also a lightweight emphasis stream. If
        // a material concept cites a recording section containing an explicit
        // cue (시험/출제/직접 해보기/과제/중요), expose that concept as a
        // professor emphasis immediately; the next full AI pass can refine it.
        let cues = ["시험", "출제", "직접", "해보", "해 보", "과제", "꼭", "중요", "기억", "혼자"];
        let existing: HashSet<String> = saved["professor"].as_array().into_iter().flatten()
            .filter_map(|item| item["name"].as_str().map(str::to_string)).collect();
        let mut automatic = Vec::new();
        for concept in material.as_array().into_iter().flatten() {
            let Some(name) = concept["concept"].as_str().filter(|v| !v.trim().is_empty()) else { continue; };
            if existing.contains(name) { continue; }
            let evidence = concept["evidence"].as_array().into_iter().flatten().find_map(|reference| {
                let location = reference["location"].as_str().unwrap_or("");
                let quote = reference["quote"].as_str().unwrap_or("");
                (location.starts_with("녹음 ") && cues.iter().any(|cue| quote.contains(cue))).then(|| json!({
                    "source": "교수 녹음 전사", "location": location, "quote": quote
                }))
            });
            if let Some(evidence) = evidence {
                automatic.push(json!({"name": name, "why": "강의 전사에서 교수님의 시험·실습·중요도 강조 신호가 확인됨", "weight": 3, "evidence": [evidence]}));
            }
        }
        if let Some(items) = saved["professor"].as_array_mut() { items.extend(automatic); }
    }
    for concept in material.as_array_mut().into_iter().flatten() {
        let here = concept["evidence"].as_array().into_iter().flatten()
            .filter_map(|e| e["quote"].as_str()).map(squash).any(|q| q.chars().count() >= 4 && corpus.contains(&q));
        concept["inNotes"] = json!(active_scope || here);
    }
    for concept in saved["professor"].as_array_mut().into_iter().flatten() {
        let midterm = concept["evidence"].as_array().into_iter().flatten()
            .any(|e| ["source", "location", "quote"].iter().any(|k| e[*k].as_str().is_some_and(|t| t.contains("중간고사"))));
        concept["inNotes"] = json!(!midterm);
    }
    let names: Vec<String> = material.as_array().into_iter().flatten().filter_map(|c| c["concept"].as_str().map(str::to_string))
        .chain(saved["professor"].as_array().into_iter().flatten().filter_map(|c| c["name"].as_str().map(str::to_string)))
        .collect();
    let mut links = related(&material, &saved["professor"], &names);
    links.extend(saved["links"].as_array().cloned().unwrap_or_default().into_iter().map(|mut l| { l["saved"] = json!(true); l }));
    Ok(json!({
        "repository": {"id": repo, "title": info["title"], "courseId": course_id, "courseName": course_name},
        "material": material, "professor": saved["professor"], "moments": moments, "classNotes": class_notes,
        "levels": saved["levels"], "links": links, "analyses": analyses, "turtleneckProblem": problem
    }))
}

/// Finished Turtleneck exams of this repository set the level of each concept they asked about, once per exam:
/// the student's answers are the evidence, not a guess. Later exams (and the user's own choice) override earlier ones.
fn apply_exam_results(saved: &mut Value, repo: i64) -> bool {
    let Ok(exams) = turtleneck::exam_outcomes(repo) else { return false };
    let mut changed = false;
    for (exam, answers) in exams {
        let applied = saved["appliedExams"].as_array().is_some_and(|a| a.iter().any(|e| e == exam.as_str()));
        if applied {
            continue;
        }
        for (concept, level, note) in levels_from_answers(&answers) {
            set_level_in(saved, &concept, level, &note);
        }
        if !saved["appliedExams"].is_array() {
            saved["appliedExams"] = json!([]);
        }
        saved["appliedExams"].as_array_mut().unwrap().push(json!(exam));
        changed = true;
    }
    changed
}

/// Per concept: every question right without a hint → understood (solid with two or more); none right even with a
/// hint → unknown; anything between (a hint needed, some wrong, marked confusing) → confused.
fn levels_from_answers(answers: &[Value]) -> Vec<(String, &'static str, String)> {
    // (asked, right without a hint, right at all, marked confusing)
    let mut by_concept: std::collections::BTreeMap<String, (usize, usize, usize, bool)> = Default::default();
    for answer in answers {
        let Some(concept) = answer["concept"].as_str() else { continue };
        let entry = by_concept.entry(concept.trim().to_string()).or_default();
        entry.0 += 1;
        if answer["correct"] == true {
            entry.2 += 1;
            if answer["hint"] != true {
                entry.1 += 1;
            }
        }
        entry.3 |= answer["confused"] == true;
    }
    by_concept.into_iter().map(|(concept, (asked, right, any, confused))| {
        let level = if any == 0 { "unknown" } else if right == asked && !confused { if asked >= 2 { "solid" } else { "understood" } } else { "confused" };
        (concept, level, format!("exam: {right}/{asked} right without a hint"))
    }).collect()
}

/// Links found without AI: a concept whose explanation or evidence names another concept is linked to it, weighted
/// by how often. shortcut: plain name matching; an AI's link_concepts adds the relations words cannot show.
fn related(material: &Value, professor: &Value, names: &[String]) -> Vec<Value> {
    let mut links = Vec::new();
    let texts: Vec<(String, String)> = material.as_array().into_iter().flatten().filter_map(|c| {
        let name = c["concept"].as_str()?.to_string();
        let mut text = c["learningMaterial"].as_str().unwrap_or("").to_string();
        for e in c["evidence"].as_array().into_iter().flatten() { text.push(' '); text.push_str(e["quote"].as_str().unwrap_or("")); }
        Some((name, text))
    }).chain(professor.as_array().into_iter().flatten().filter_map(|c| {
        let name = c["name"].as_str()?.to_string();
        let mut text = c["why"].as_str().unwrap_or("").to_string();
        for e in c["evidence"].as_array().into_iter().flatten() { text.push(' '); text.push_str(e["quote"].as_str().unwrap_or("")); }
        Some((name, text))
    })).collect();
    for (name, text) in &texts {
        for other in names {
            if other == name || other.chars().count() < 2 {
                continue;
            }
            // The other concept's main word (its first word, at least two letters) appearing counts.
            let key = other.split_whitespace().next().unwrap_or(other);
            let count = text.matches(key).count();
            if count > 0 && key.chars().count() >= 2 && !name.contains(key) {
                links.push(json!({"from": name, "to": other, "weight": count.min(5), "relation": "mentions"}));
            }
        }
    }
    links.extend(shared_words(names));
    links
}

/// The words of a concept's name that carry meaning: two letters or more, Korean particles at the end dropped.
fn words(name: &str) -> HashSet<String> {
    name.split(|c: char| !c.is_alphanumeric() && c != '-')
        .map(|w| {
            let mut w = w.to_lowercase();
            for particle in ["에서", "으로", "의", "와", "과", "를", "을", "은", "는", "이", "가", "로", "에"] {
                if w.chars().count() > 2 && w.ends_with(particle) {
                    w.truncate(w.len() - particle.len());
                    break;
                }
            }
            w
        })
        .filter(|w| w.chars().count() >= 2)
        .collect()
}

/// Concepts whose names share words ("2-3 트리 삽입", "2-3 트리 분리") belong together: linked, weighted by how many
/// words they share, so the graph clusters by topic the way a note graph does. Words shared by most concepts say
/// nothing and are skipped.
fn shared_words(names: &[String]) -> Vec<Value> {
    let sets: Vec<HashSet<String>> = names.iter().map(|n| words(n)).collect();
    let mut seen: std::collections::HashMap<&String, usize> = std::collections::HashMap::new();
    for set in &sets {
        for w in set {
            *seen.entry(w).or_default() += 1;
        }
    }
    let common = (names.len() / 3).max(3);
    let mut links = Vec::new();
    for i in 0..names.len() {
        for j in i + 1..names.len() {
            let shared = sets[i].intersection(&sets[j]).filter(|w| seen[w] <= common).count();
            if shared > 0 && names[i] != names[j] {
                links.push(json!({"from": names[i], "to": names[j], "weight": shared.min(5), "relation": "shares"}));
            }
        }
    }
    links
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn concepts_link_by_mention_and_levels_are_kept() {
        let material = json!([
            {"concept": "스택", "learningMaterial": "후입선출 구조", "evidence": []},
            {"concept": "중위식의 후위식 변환", "learningMaterial": "연산자를 스택에 쌓아 변환한다. 스택이 비면 끝", "evidence": []}
        ]);
        let names = vec!["스택".to_string(), "중위식의 후위식 변환".to_string()];
        let links = related(&material, &json!([]), &names);
        assert_eq!(links.len(), 1, "{links:?}");
        assert_eq!(links[0]["from"], "중위식의 후위식 변환");
        assert_eq!(links[0]["to"], "스택");
        assert_eq!(links[0]["weight"], 2);
        let dir = std::env::temp_dir().join(format!("pn-concepts-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        set_level(&dir, 9, "스택", "confused").unwrap();
        assert!(set_level(&dir, 9, "스택", "great").is_err());
        assert_eq!(load(&dir, 9).unwrap()["levels"]["스택"]["level"], "confused");
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn exam_answers_set_levels() {
        let answers = vec![
            json!({"concept": "스택", "correct": true, "hint": false, "confused": false}),
            json!({"concept": "스택", "correct": true, "hint": false, "confused": false}),
            json!({"concept": "큐", "correct": true, "hint": true, "confused": false}),
            json!({"concept": "덱", "correct": false, "hint": false, "confused": false}),
            json!({"concept": "힙", "correct": true, "hint": false, "confused": true}),
            json!({"concept": "트리", "correct": true, "hint": false, "confused": false}),
        ];
        let levels: std::collections::HashMap<String, &str> = levels_from_answers(&answers).into_iter().map(|(c, l, _)| (c, l)).collect();
        assert_eq!(levels["스택"], "solid");
        assert_eq!(levels["큐"], "confused");
        assert_eq!(levels["덱"], "unknown");
        assert_eq!(levels["힙"], "confused");
        assert_eq!(levels["트리"], "understood");
    }

    #[test]
    fn names_sharing_a_word_are_linked() {
        let names: Vec<String> = ["2-3 트리 삽입", "2-3 트리의 분리", "스택", "큐", "덱", "해시"].iter().map(|s| s.to_string()).collect();
        let links = shared_words(&names);
        assert_eq!(links.len(), 1, "{links:?}");
        assert_eq!(links[0]["weight"], 2);
    }
}
