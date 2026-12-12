//! Local interactive import only. No MCP entry point, no course-wide permission.
use super::{account_runner_uncached, python, skill_dir};
use anyhow::{ensure, Result};
use serde_json::{json, Value};
use std::{path::Path, process::Command};

fn statement(id: &str, input: &Value, resource: &Value, context: &Value) -> Result<Value> {
    ensure!(input["confirmed"] == true, "explicit confirmation required");
    ensure!(
        resource["id"] == id
            && resource["courseId"] == input["courseId"]
            && resource["title"] == input["title"]
            && resource["downloadStatus"] == "PROHIBITED",
        "resource changed"
    );
    let course = context["data"]["activeCourses"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|course| course["id"] == resource["courseId"])
        .ok_or_else(|| anyhow::anyhow!("inactive course"))?;
    let user = context["data"]["user"]["id"]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow::anyhow!("missing user"))?;
    let instructor = input["instructor"].as_str().unwrap_or("").trim();
    let words = input["statement"].as_str().unwrap_or("").trim();
    ensure!(
        !words.is_empty()
            && words.chars().count() <= 2000
            && !instructor.is_empty()
            && instructor.chars().count() <= 200,
        "incomplete statement"
    );
    if let Some(name) = course["professor"]
        .as_str()
        .filter(|name| !name.trim().is_empty())
    {
        ensure!(instructor == name.trim(), "instructor does not match");
    }
    Ok(
        json!({"userId":user,"resourceId":id,"instructor":instructor,"statement":words,"userConfirmed":true}),
    )
}

fn resource(id: &str) -> Result<Value> {
    let all = account_runner_uncached(&["resources"])?;
    all["data"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|r| r["id"] == id)
        .cloned()
        .ok_or_else(|| anyhow::anyhow!("file unavailable"))
}

pub fn download(id: &str, input: Value) -> Result<Value> {
    ensure!(
        id.strip_prefix("tls-resource-")
            .is_some_and(|s| !s.is_empty() && s.bytes().all(|c| c.is_ascii_digit())),
        "invalid resource"
    );
    let item = resource(id)?;
    let permission = statement(id, &input, &item, &account_runner_uncached(&["context"])?)?;
    let mut file = tempfile::Builder::new().suffix(".json").tempfile()?;
    serde_json::to_writer(file.as_file_mut(), &permission)?;
    let skill = skill_dir()?;
    let result = Command::new(python())
        .arg(skill.join("scripts/download_permitted.py"))
        .args(["--resource-id", id, "--permission-file"])
        .arg(file.path())
        .current_dir(&skill)
        .output()?;
    ensure!(
        result.status.success(),
        "TLS did not provide the requested file"
    );
    let saved = resource(id)?;
    ensure!(
        saved["courseId"] == item["courseId"]
            && saved["title"] == item["title"]
            && saved["downloadStatus"] == "DOWNLOADED"
            && saved["restrictionStatus"] == "PROHIBITED"
            && saved["permissionGrantedAt"].is_string()
            && saved["localPath"]
                .as_str()
                .is_some_and(|path| Path::new(path).is_file()),
        "no matching approved copy"
    );
    Ok(json!({"path":saved["localPath"]}))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn requires_matching_course_instructor_file_and_actual_confirmation() {
        let item =
            json!({"courseId":"course","id":"one","title":"Stacks","downloadStatus":"PROHIBITED"});
        let context = json!({"data":{"user":{"id":"local"},"activeCourses":[{"id":"course","professor":"prof"}]}});
        let input = json!({"courseId":"course","title":"Stacks","confirmed":true,"instructor":"prof","statement":"fixture only"});
        assert_eq!(
            statement("one", &input, &item, &context).unwrap()["statement"],
            "fixture only"
        );
        assert!(statement("two", &input, &item, &context).is_err());
        for (key, value) in [
            ("confirmed", json!(false)),
            ("statement", json!(" ")),
            ("courseId", json!("other")),
            ("title", json!("Queue")),
            ("instructor", json!("other")),
        ] {
            let mut bad = input.clone();
            bad[key] = value;
            assert!(statement("one", &bad, &item, &context).is_err());
        }
    }
}
