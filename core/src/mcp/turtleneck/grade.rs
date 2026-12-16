//! Written answers graded the moment an exam is submitted: Turtleneck holds them until an AI sends each rubric
//! criterion met or not (`grade_batch`), which used to wait for the student to ask a chat. Lapal asks the connected
//! Claude CLI once, with only what grading needs (question, rubric, answer, explanation, short source quotes and the
//! student's answer), checks the reply against the rubric, and sends it to that exam's own conversation.

use super::{data_dir, run_study};
use anyhow::{anyhow, bail, Result};
use rusqlite::{Connection, OpenFlags};
use serde_json::{json, Value};
use std::{io::Write, path::{Path, PathBuf}, process::{Command, Stdio}};

const INSTRUCTION: &str = "너는 대학 시험 채점자다. 아래 각 문항의 평가 기준(rubric)마다 학생 답이 충족하는지 판단한다.
- 정답·해설·자료 인용을 근거로 판단하고, 표현이 달라도 의미가 같으면 인정한다.
- 빈 답, \"모르겠다\", 키워드만 나열한 답은 충족하지 않은 것으로 본다.
- O/X 문항은 O·참·맞다·true를 같은 답으로, X·거짓·틀리다·false를 같은 답으로 본다.
- feedback은 학생에게 보여줄 한국어 한두 문장: 무엇이 맞았는지, 빠졌거나 틀린 점은 무엇인지 구체적으로.
JSON 하나만 출력한다: {\"grades\":[{\"questionId\":\"...\",\"criteria\":[{\"met\":true,\"feedback\":\"...\"}]}]}
criteria는 그 문항 rubric과 같은 순서·같은 개수로 쓴다.";

/// The Claude CLI: the one installed with Lapal's agents, else `claude` on the PATH.
fn claude(dir: &Path) -> PathBuf {
    let bundled = dir.parent().unwrap_or(dir).join("Lapal Agents/node_modules/@anthropic-ai/claude-agent-sdk-darwin-arm64/claude");
    if bundled.is_file() { bundled } else { PathBuf::from("claude") }
}

fn clip(text: &str, limit: usize) -> String {
    if text.chars().count() <= limit { text.to_string() } else { text.chars().take(limit).collect::<String>() + "…" }
}

/// What the grader sees for one written answer.
fn brief(id: &str, pending: &Value) -> Value {
    let q = &pending["question"];
    let quotes: Vec<String> = q["evidence"].as_array().into_iter().flatten().take(2)
        .filter_map(|e| e["quote"].as_str()).map(|s| clip(s, 500)).collect();
    json!({"questionId": id, "type": q["typeLabel"], "question": q["question"], "code": q["code"], "answer": q["answer"],
        "acceptedAnswers": q["acceptedAnswers"], "rubric": q["rubric"], "explanation": q["explanation"], "sourceQuotes": quotes,
        "studentAnswer": pending["text"]})
}

/// The first JSON object in the model's reply (it may wrap it in a code fence).
fn json_in(reply: &str) -> Result<Value> {
    let start = reply.find('{').ok_or_else(|| anyhow!("the grader gave no JSON"))?;
    let end = reply.rfind('}').ok_or_else(|| anyhow!("the grader gave no JSON"))?;
    Ok(serde_json::from_str(&reply[start..=end])?)
}

/// The grader's reply as Turtleneck's grade_batch grades: every pending question, each rubric criterion by its exact
/// text, in order. A criterion the reply leaves out counts as not met, so nothing is passed without a judgement.
fn grades(pending: &serde_json::Map<String, Value>, reply: &Value) -> Result<Vec<Value>> {
    let given = reply["grades"].as_array().ok_or_else(|| anyhow!("the grader's reply has no grades"))?;
    pending.iter().map(|(id, item)| {
        let rubric = item["question"]["rubric"].as_array().cloned().unwrap_or_default();
        let found = given.iter().find(|g| g["questionId"] == id.as_str())
            .ok_or_else(|| anyhow!("the grader skipped question {id}"))?;
        let marks = found["criteria"].as_array().cloned().unwrap_or_default();
        let criteria: Vec<Value> = rubric.iter().enumerate().map(|(i, criterion)| {
            let mark = marks.get(i);
            let feedback = mark.and_then(|m| m["feedback"].as_str()).filter(|f| !f.trim().is_empty()).unwrap_or("채점 근거를 받지 못해 충족하지 않은 것으로 처리했어요.");
            json!({"criterion": criterion, "met": mark.and_then(|m| m["met"].as_bool()).unwrap_or(false), "feedback": feedback})
        }).collect();
        Ok(json!({"questionId": id, "criteria": criteria}))
    }).collect()
}

/// Grades the written answers waiting in `chat` and sends them to Turtleneck. Does nothing when none are waiting.
pub fn grade(dir: &Path, chat: &str) -> Result<Value> {
    let db = Connection::open_with_flags(data_dir().join("study-sessions.db"), OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let state: String = db.query_row("SELECT state FROM study_sessions WHERE conversation = ?1", [chat], |r| r.get(0))
        .map_err(|_| anyhow!("no Turtleneck exam in {chat}"))?;
    drop(db);
    let state: Value = serde_json::from_str(&state)?;
    let pending = match (state["phase"].as_str(), state["pendingGrades"].as_object()) {
        (Some("grading"), Some(p)) if !p.is_empty() => p.clone(),
        _ => return Ok(json!({"graded": 0})),
    };
    let grade_id = state["batchGradeId"].as_str().ok_or_else(|| anyhow!("Turtleneck has no grading request open"))?;
    let answers: Vec<Value> = pending.iter().map(|(id, p)| brief(id, p)).collect();
    let prompt = format!("{INSTRUCTION}\n\n{}", serde_json::to_string_pretty(&json!({"answers": answers}))?);
    let mut child = Command::new(claude(dir))
        .args(["-p", "--output-format", "json", "--model", "sonnet", "--tools", ""])
        .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn()
        .map_err(|_| anyhow!("Claude CLI is not available to grade written answers"))?;
    child.stdin.take().unwrap().write_all(prompt.as_bytes())?;
    let output = child.wait_with_output()?;
    let envelope: Value = serde_json::from_slice(&output.stdout)
        .map_err(|_| anyhow!("Claude CLI failed: {}", clip(String::from_utf8_lossy(&output.stderr).trim(), 300)))?;
    if envelope["is_error"] == true { bail!("Claude CLI: {}", clip(envelope["result"].as_str().unwrap_or("error"), 300)); }
    let graded = grades(&pending, &json_in(envelope["result"].as_str().unwrap_or(""))?)?;
    run_study(chat, &json!({"action": "grade_batch", "gradeId": grade_id, "grades": graded}))?;
    Ok(json!({"graded": graded.len()}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_reply_becomes_grades_for_every_criterion_in_order() {
        let pending: serde_json::Map<String, Value> = serde_json::from_value(json!({
            "q1": {"question": {"rubric": ["스택의 LIFO", "push/pop 설명"]}, "text": "나중에 넣은 게 먼저 나와요"},
            "q2": {"question": {"rubric": ["O/X 판단"]}, "text": "O"}})).unwrap();
        let reply = json_in("```json\n{\"grades\":[{\"questionId\":\"q2\",\"criteria\":[{\"met\":true,\"feedback\":\"맞아요.\"}]},\
            {\"questionId\":\"q1\",\"criteria\":[{\"met\":true,\"feedback\":\"LIFO를 설명했어요.\"}]}]}\n```").unwrap();
        let graded = grades(&pending, &reply).unwrap();
        assert_eq!(graded[0]["criteria"][0], json!({"criterion": "스택의 LIFO", "met": true, "feedback": "LIFO를 설명했어요."}));
        assert_eq!(graded[0]["criteria"][1]["met"], false, "a criterion the reply leaves out is not met");
        assert_eq!(graded[1]["criteria"][0]["criterion"], "O/X 판단");
        assert!(grades(&pending, &json!({"grades": []})).is_err(), "every waiting answer needs a judgement");
    }
}
