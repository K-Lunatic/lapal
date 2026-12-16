//! Exams to share with someone who may not have Lapal: one self-contained HTML page that opens in any browser, with
//! each question, its choices or code, and the answer and explanation behind a tap. Only the questions travel: no
//! answers the student gave, no history, no sources or quotes from the course material.

use serde_json::Value;

fn escape(text: &str) -> String {
    text.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;")
}

fn text(value: &Value) -> String {
    match value {
        Value::String(s) => s.clone(),
        Value::Null => String::new(),
        Value::Array(items) => items.iter().map(text).collect::<Vec<_>>().join(", "),
        other => other.to_string(),
    }
}

/// A list stored either as JSON or as a Python-style string ("['a', 'b']").
fn list(value: &Value) -> Vec<String> {
    match value {
        Value::Array(items) => items.iter().map(text).filter(|s| !s.is_empty()).collect(),
        Value::String(s) if s.starts_with('[') => {
            serde_json::from_str::<Vec<Value>>(&s.replace('\'', "\"")).map(|v| v.iter().map(text).collect()).unwrap_or_default()
        }
        _ => Vec::new(),
    }
}

fn question(q: &Value) -> String {
    let mut html = format!("<li class=\"q\"><div class=\"meta\">{} · {}점</div><p class=\"stem\">{}</p>",
        escape(text(&q["typeLabel"]).trim()),
        q["points"].as_f64().map(|p| p.to_string()).unwrap_or_else(|| "-".into()),
        escape(&text(&q["question"])).replace('\n', "<br>"));
    let code = text(&q["code"]);
    if !code.trim().is_empty() {
        html += &format!("<pre><code>{}</code></pre>", escape(&code));
    }
    let options = list(&q["options"]);
    if !options.is_empty() {
        html += "<ol class=\"options\" type=\"A\">";
        for option in &options { html += &format!("<li>{}</li>", escape(option)); }
        html += "</ol>";
    }
    let answer = {
        let a = text(&q["answer"]);
        if a.is_empty() { list(&q["acceptedAnswers"]).join(" / ") } else { a }
    };
    let explanation = text(&q["explanation"]);
    html += &format!("<details><summary>정답 보기</summary><p class=\"answer\">{}</p>{}</details></li>",
        escape(&answer), if explanation.is_empty() { String::new() } else { format!("<p class=\"why\">{}</p>", escape(&explanation).replace('\n', "<br>")) });
    html
}

/// "자료구조", "자료구조 시험 2개", or "자료구조 · 운영체제".
fn page_title(exams: &[(String, Vec<Value>)]) -> String {
    let mut titles: Vec<&str> = Vec::new();
    for (t, _) in exams { if !titles.contains(&t.as_str()) { titles.push(t); } }
    if exams.len() > 1 && titles.len() == 1 { format!("{} 시험 {}개", titles[0], exams.len()) } else { titles.join(" · ") }
}

/// One page for the given exams: (title, questions).
pub fn page(exams: &[(String, Vec<Value>)]) -> String {
    let mut body = String::new();
    for (title, questions) in exams {
        body += &format!("<section><h2>{}</h2><p class=\"count\">{}문항</p><ol class=\"questions\">", escape(title), questions.len());
        for q in questions { body += &question(q); }
        body += "</ol></section>";
    }
    format!(r#"<!doctype html>
<html lang="ko"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title}</title>
<style>
:root {{ --ink: #1c1c1e; --muted: #6e6e73; --line: #e5e3df; --paper: #faf9f7; --brass: #a8844a; --card: #ffffff; }}
@media (prefers-color-scheme: dark) {{ :root {{ --ink: #ececec; --muted: #9a9a9f; --line: #2c2c2e; --paper: #111112; --card: #1a1a1c; }} }}
body {{ margin: 0; background: var(--paper); color: var(--ink); font: 16px/1.6 -apple-system, "Apple SD Gothic Neo", "Noto Sans KR", sans-serif; }}
main {{ max-width: 760px; margin: 0 auto; padding: 40px 16px 80px; }}
header h1 {{ font-size: 28px; margin: 0 0 4px; letter-spacing: -0.02em; }}
header p {{ color: var(--muted); margin: 0 0 32px; font-size: 14px; }}
h2 {{ font-size: 21px; margin: 40px 0 0; }}
.count {{ color: var(--muted); margin: 2px 0 16px; font-size: 14px; }}
ol.questions {{ padding: 0; list-style: none; counter-reset: q; }}
li.q {{ counter-increment: q; background: var(--card); border: 1px solid var(--line); border-radius: 14px; padding: 18px 20px; margin: 12px 0; }}
li.q .meta::before {{ content: counter(q) "번 · "; color: var(--ink); font-weight: 700; }}
.meta {{ color: var(--brass); font-size: 13px; font-weight: 600; }}
.stem {{ margin: 6px 0 10px; font-weight: 600; }}
pre {{ background: var(--paper); border: 1px solid var(--line); border-radius: 10px; padding: 12px; overflow-x: auto; font-size: 14px; }}
ol.options {{ margin: 8px 0; padding-left: 24px; }} ol.options li {{ margin: 4px 0; }}
details {{ margin-top: 10px; border-top: 1px dashed var(--line); padding-top: 10px; }}
summary {{ cursor: pointer; color: var(--muted); font-size: 14px; }}
.answer {{ font-weight: 700; margin: 8px 0 4px; }} .why {{ color: var(--muted); margin: 0; font-size: 15px; }}
footer {{ color: var(--muted); font-size: 12px; text-align: center; margin-top: 48px; }}
</style></head><body><main>
<header><h1>{title}</h1><p>Lapal에서 만든 시험지예요. 각 문항의 ‘정답 보기’를 누르면 정답과 해설이 나와요.</p></header>
{body}
<footer>Lapal · 필기 · 녹음 · AI 학습 친구</footer>
</main></body></html>
"#, title = escape(&page_title(exams)), body = body)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn the_page_shows_questions_and_answers_but_nothing_private() {
        let questions = vec![
            json!({"type": "mcq", "typeLabel": "객관식", "points": 2, "question": "나올 수 없는 순서는?", "options": ["3, 2, 4, 1", "3, 1, 2, 4"],
                   "answer": "3, 1, 2, 4", "explanation": "3을 꺼내면 <1>은 2 아래에 있다.", "evidence": "[{'location': '페이지 7'}]"}),
            json!({"type": "code_output", "typeLabel": "실행 결과 예측", "points": 10, "question": "stack[0]은?", "code": "s->stack[(s->top)++] = item;",
                   "answer": "", "acceptedAnswers": "['20']"}),
        ];
        let html = page(&[("자료구조 & 복습".to_string(), questions)]);
        assert!(html.contains("자료구조 &amp; 복습") && html.contains("나올 수 없는 순서는?") && html.contains("<li>3, 1, 2, 4</li>"));
        assert!(html.contains("&lt;1&gt;") && html.contains("s-&gt;stack") && html.contains(">20</p>"), "escaped, and the accepted answer stands in");
        assert!(!html.contains("페이지 7"), "no quotes or sources from the course material");
    }
}
