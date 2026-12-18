//! Policy checks specific to the Lapal exam workflow. The runner still validates
//! the question schema, the answer format and whether the evidence occurs in the source.

use serde_json::{json, Value};
use std::collections::HashMap;

pub(super) const GUIDANCE: &str = "Write self-contained questions grounded in the cited material. For selectable code blanks put 2-3 named holes in a multiline code panel with indentation and offer complete answer tuples as options. Preserve written-answer format when requested. Never refer to invisible source ordinals. Ordering answers must be a JSON permutation of zero-based block indices. Check the answer independently, including calculations, boundary conditions and whether exactly one option is right for a single-choice question. Vary what the student has to work out: changing option order, examples, wording or decoration does not make an equivalent question new. Use a diagram, image, table, formula or code panel only when the question actually asks the student to use that panel. A definition or rule can be tested with text alone. For a graph or tree problem specify the relevant nodes, edges, weights, direction, start node or conventions and ensure the answer follows from the displayed data. A Mermaid visual is accepted only as a real source-grounded graph/flow with its nodes and edges shown, not as a placeholder. Before assembling, compare all selected candidates for equivalent reasoning, contradictions and answers given away by other questions. If there are too few sound candidates, report the shortfall honestly.";

pub(super) fn submitted_questions(event: &Value) -> impl Iterator<Item = &Value> {
    [&event["questions"], &event["data"]["questions"]].into_iter()
        .chain(event["items"].as_array().into_iter().flatten().map(|item| &item["data"]["questions"]))
        .filter_map(Value::as_array)
        .flatten()
}

/// Puts each single-choice question's options in a random order, keeping `answerIndex` on the right one: the AI
/// writing them tends to put the answer first. Left alone when an option or explanation points at a position
/// ("1번", "①", "모두", "위 보기"…), which a new order would make wrong.
pub(super) fn shuffle_options(event: &mut Value) {
    use std::hash::{BuildHasher, RandomState};
    let state = RandomState::new();
    let mut counter = 0u64;
    let mut random = |bound: usize| { counter += 1; (state.hash_one(counter) % bound as u64) as usize };
    for path in ["/questions", "/data/questions"] {
        if let Some(list) = event.pointer_mut(path) { shuffle_list(list, &mut random); }
    }
    if let Some(items) = event.get_mut("items").and_then(Value::as_array_mut) {
        for item in items {
            if let Some(list) = item.pointer_mut("/data/questions") { shuffle_list(list, &mut random); }
        }
    }
}

fn shuffle_list(list: &mut Value, random: &mut impl FnMut(usize) -> usize) {
    // Text that names an option by its place: "2번", "①", or an option such as "모두 옳다" / "none of the above".
    fn names_place(text: &str) -> bool {
        let chars: Vec<char> = text.chars().collect();
        chars.windows(2).any(|w| w[0].is_ascii_digit() && w[1] == '번') || ['①', '②', '③', '④', '⑤'].iter().any(|c| text.contains(*c))
    }
    const WHOLE: [&str; 6] = ["모두", "위 보기", "보기 중", "all of", "none of", "both"];
    for question in list.as_array_mut().into_iter().flatten() {
        let (Some(options), Some(answer)) = (question["options"].as_array(), question["answerIndex"].as_u64()) else { continue };
        let answer = answer as usize;
        if options.len() < 2 || answer >= options.len() { continue; }
        let option_texts: Vec<&str> = options.iter().filter_map(Value::as_str).collect();
        let notes = [&question["question"], &question["explanation"], &question["hint"]].into_iter().filter_map(Value::as_str);
        if option_texts.iter().any(|t| names_place(t) || WHOLE.iter().any(|w| t.contains(w))) || notes.into_iter().any(names_place) { continue; }
        let mut order: Vec<usize> = (0..options.len()).collect();
        for i in (1..order.len()).rev() { order.swap(i, random(i + 1)); }
        let shuffled: Vec<Value> = order.iter().map(|&i| options[i].clone()).collect();
        question["answerIndex"] = json!(order.iter().position(|&i| i == answer).unwrap());
        question["options"] = Value::Array(shuffled);
    }
}

// Preserve operators and signs: e.g. "x < 1" and "x > 1" are different conditions.
fn normalized(text: &str) -> String {
    text.trim_end_matches(|c: char| c.is_whitespace() || "?!.,。？！".contains(c))
        .chars().filter(|c| !c.is_whitespace()).flat_map(char::to_lowercase).collect()
}

fn number_template(stem: &str) -> String {
    let mut in_number = false;
    let mut out = String::new();
    for c in stem.chars() {
        if c.is_ascii_digit() {
            if !in_number { out.push('#'); }
            in_number = true;
        } else {
            in_number = false;
            out.push(c);
        }
    }
    out.replace("#를", "#을").replace("#가", "#이").replace("#는", "#은")
}

fn placeholder_panel(value: &Value) -> bool {
    let Some(content) = value.as_str() else { return false };
    let text = normalized(content);
    ["nodes/edges또는table", "자료의해당구조를시각적으로확인", "insertdiagramhere",
        "diagramplaceholder", "여기에그림삽입"].iter().any(|phrase| text.contains(phrase))
        || (text.starts_with("nodes:") && text.contains(";edges:"))
}

pub(super) fn review<'a>(questions: impl IntoIterator<Item = &'a Value>) -> Vec<Value> {
    let mut stems = HashMap::new();
    let mut templates = HashMap::new();
    let mut issues = Vec::new();
    for (index, question) in questions.into_iter().enumerate() {
        let stem = question["question"].as_str().unwrap_or_default();
        let id = question["id"].as_str().map(str::to_owned).unwrap_or_else(|| format!("#{}", index + 1));
        let key = normalized(stem);
        let concept = normalized(question["concept"].as_str().unwrap_or_default());
        let before = issues.len();
        let options = question["options"].as_array();
        if let Some(options) = options {
            // Keep case, punctuation and internal spaces in code/math answers.
            let mut seen = std::collections::HashSet::new();
            if options.iter().filter_map(Value::as_str).any(|option| {
                let option = option.trim();
                option.is_empty() || !seen.insert(option)
            }) {
                issues.push(json!({"questionId":id,"issue":"empty_or_repeated_option"}));
            }
            if question["answerIndex"].as_u64().is_some_and(|i| i >= options.len() as u64) {
                issues.push(json!({"questionId":id,"issue":"invalid_answer_index"}));
            }
        }
        if placeholder_panel(&question["visual"]["content"]) || placeholder_panel(&question["code"]) {
            issues.push(json!({"questionId":id,"issue":"placeholder_panel"}));
        }
        let template = (!concept.is_empty() && key.chars().filter(|c| c.is_alphabetic()).count() >= 10
            && key.contains(|c: char| c.is_ascii_digit()) && question["visual"].is_null()
            && question["code"].as_str().unwrap_or_default().is_empty())
            .then(|| (concept, number_template(&key)));
        if let Some(first) = stems.get(&key) {
            issues.push(json!({"questionId": id, "issue": "duplicate_stem", "duplicateOf": first}));
        } else if let Some(first) = template.as_ref().and_then(|t| templates.get(t)) {
            issues.push(json!({"questionId": id, "issue": "same_numeric_template", "duplicateOf": first}));
        }
        if ["자료의 해당 구조", "자료의 이 부분에서", "the structure in the material"].iter().any(|text| stem.contains(text)) {
            issues.push(json!({"questionId": id, "issue": "unspecified_subject"}));
        }

        // Mermaid is a self-contained diagram source.  Treat it as a diagram
        // for cue matching so a graph question cannot pass with an unrelated
        // visual kind.
        let visual = question["visual"]["kind"].as_str().map(|kind| if kind == "mermaid" { "diagram" } else { kind });
        let images = question["images"].as_array().is_some_and(|images| !images.is_empty());
        let code = question["code"].as_str().is_some_and(|code| !code.trim().is_empty());
        let panel = if visual == Some("code") { &question["visual"]["content"] } else { &question["code"] };
        if panel.as_str().is_some_and(|text| !text.trim().contains('\n')
            && text.matches(';').count() >= 3 && text.contains('{')) {
            issues.push(json!({"questionId":id,"issue":"multiline_code_required"}));
        }
        let ordinal = ["실행 사례 ", "자료의 ", "자료에 있는 "].iter().any(|prefix|
            stem.split_once(prefix).is_some_and(|(_, tail)| tail.trim().starts_with(|c: char| c.is_ascii_digit())));
        if (ordinal || stem.contains("자료에 제시된")) && !images && visual.is_none() && !code {
            issues.push(json!({"questionId":id,"issue":"missing_source_example"}));
        }
        let referenced = referenced_material(stem);
        if (visual.is_some_and(|kind| !referenced.contains(&kind))
            || (images && referenced.is_empty())) && !stem.contains("자료에 제시된")
        {
            issues.push(json!({"questionId": id, "issue": "unreferenced_visual"}));
        }
        if referenced.iter().any(|kind| {
            visual != Some(*kind) && !images && !(*kind == "code" && code)
        }) {
            issues.push(json!({"questionId": id, "issue": "missing_referenced_material"}));
        }
        // A bad candidate must not prevent a corrected replacement from being used.
        if issues.len() == before && !key.is_empty() {
            stems.insert(key, id.clone());
            if let Some(template) = template { templates.insert(template, id); }
        }
    }
    issues
}

fn referenced_material(stem: &str) -> Vec<&'static str> {
    let lower = stem.to_lowercase();
    let explicit: [(&str, &[&str]); 4] = [
        ("diagram", &["다음 그림", "아래 그림", "위 그림", "그림에서", "주어진 그래프", "다음 그래프",
            "아래 그래프", "위 그래프", "다음 트리", "아래 트리", "위 트리", "주어진 트리",
            "의 그림에서", "the diagram", "graph below", "graph shown", "tree below", "the figure", "the image"]),
        ("table", &["다음 행렬", "아래 행렬", "주어진 행렬", "행렬에서", "다음 표", "아래 표", "위 표", "표에서", "표를 보고", "the table"]),
        ("formula", &["다음 수식", "아래 수식", "위 수식", "주어진 수식", "the formula", "the equation"]),
        ("code", &["다음 코드", "아래 코드", "위 코드", "이 코드", "코드의 출력", "코드의 실행", "코드에서",
            "the code", "this code", "the snippet", "following code"]),
    ];
    let mut references: Vec<_> = explicit.into_iter().filter_map(|(kind, phrases)| {
        phrases.iter().any(|phrase| lower.contains(phrase)).then_some(kind)
    }).collect();
    // A qualifier may name the instance ("다음 2-3 트리", "the weighted graph below").
    let instance = ["다음 ", "아래 ", "주어진 "].iter().any(|start| {
        lower.match_indices(start).any(|(index, start)| {
            let tail = lower[index + start.len()..].trim_start();
            if tail.starts_with("중 ") || tail.starts_with("중에서 ") { return false; }
            tail.split_whitespace().take(3)
                .any(|word| ["트리", "그래프", "그림", "도식"].iter().any(|kind| word.starts_with(kind)))
        })
    }) || ["graph below", "tree shown", "tree below"].iter().any(|phrase| lower.contains(phrase));
    if instance && !references.contains(&"diagram") {
        references.push("diagram");
    }
    references
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn templates_and_fake_panels_are_rejected_without_losing_valid_replacements() {
        let questions = [
            json!({"id":"text","question":"다음 중 트리의 일반적인 성질은?"}),
            json!({"id":"bad","question":"다음 코드에서 값을 구하라","visual":{"kind":"code","content":"nodes: a,b; edges: a->b"}}),
            json!({"id":"ok","question":"다음 코드에서 값을 구하라","code":"print(10)"}),
            json!({"id":"a","concept":"선형 조사","question":"크기가 11인 해시 테이블에 23을 넣을 위치는?"}),
            json!({"id":"b","concept":"선형 조사","question":"크기가 7인 해시 테이블에 19를 넣을 위치는?"}),
            json!({"id":"c","question":"x < 1의 의미는?","options":["x","X"]}),
            json!({"id":"d","question":"x > 1의 의미는?","options":["a"," a "]}),
        ];
        assert_eq!(review(&questions), vec![
            json!({"questionId":"bad","issue":"placeholder_panel"}),
            json!({"questionId":"b","issue":"same_numeric_template","duplicateOf":"a"}),
            json!({"questionId":"d","issue":"empty_or_repeated_option"}),
        ]);
    }

    #[test]
    fn definitions_stay_text_only_and_unused_visuals_are_rejected() {
        let questions = [
            json!({"id": "a", "question": "Kruskal 알고리즘에서 간선을 선택하는 기본 순서는?"}),
            json!({"id": "b", "question": "Kruskal 알고리즘에서 간선을 선택하는 기본 순서는!",
                "visual": {"kind": "diagram"}}),
            json!({"id": "c", "question": "아래 그래프에서 A에서 B까지의 최단 거리는?",
                "visual": {"kind": "diagram"}}),
            json!({"id": "d", "question": "다음 2-3 트리에 40을 삽입한 결과는?"}),
            json!({"id": "e", "question": "자료의 해당 구조에서 가장 직접적으로 확인되는 기본 동작은?",
                "visual": {"kind": "code"}}),
            json!({"id": "f", "question": "다음 코드의 출력은?", "code": "print(1)"}),
            json!({"id": "g", "question": "다음 그래프에서 A에서 C까지의 경로는?",
                "visual": {"kind": "mermaid", "content": "graph TD\n A --> B\n B --> C"}}),
        ];
        assert_eq!(review(&questions), vec![
            json!({"questionId": "b", "issue": "duplicate_stem", "duplicateOf": "a"}),
            json!({"questionId": "b", "issue": "unreferenced_visual"}),
            json!({"questionId": "d", "issue": "missing_referenced_material"}),
            json!({"questionId": "e", "issue": "unspecified_subject"}),
            json!({"questionId": "e", "issue": "unreferenced_visual"}),
        ]);
    }

    #[test]
    fn all_parts_of_an_extraction_batch_are_checked_together() {
        let event = json!({"action": "extract_batch", "items": [
            {"data": {"questions": [{"id": "c1", "question": "큐의 제거 순서는?"}]}},
            {"data": {"questions": [{"id": "c2", "question": "큐의 제거 순서는"}]}},
        ]});
        assert_eq!(review(submitted_questions(&event)), vec![
            json!({"questionId": "c2", "issue": "duplicate_stem", "duplicateOf": "c1"}),
        ]);
    }

    #[test]
    fn options_are_shuffled_with_the_answer_kept_unless_they_name_a_place() {
        let mut event = json!({"items": [{"data": {"questions": [
            {"options": ["a", "b", "c", "d"], "answerIndex": 2, "explanation": "한 번 더 본다"},
            {"options": ["a", "b", "c", "모두 옳다"], "answerIndex": 0},
            {"options": ["a", "b", "c", "d"], "answerIndex": 0, "explanation": "2번이 답이다"},
        ]}}]});
        let mut moved = false;
        for _ in 0..20 {
            shuffle_options(&mut event);
            let questions = &event["items"][0]["data"]["questions"];
            let first = &questions[0];
            assert_eq!(first["options"][first["answerIndex"].as_u64().unwrap() as usize], "c");
            moved |= first["answerIndex"] != 2;
            assert_eq!(questions[1]["options"], json!(["a", "b", "c", "모두 옳다"]));
            assert_eq!(questions[2]["answerIndex"], 0);
        }
        assert!(moved);
    }
}


#[test]
fn rejects_orphan_examples_and_flattened_code() {
    let items = [
        json!({"id":"a","question":"실행 사례 95에서 Dijkstra 단계를 배열하세요."}),
        json!({"id":"b","question":"다음 코드의 출력은?", "code":"int main(){ int a=1; print(a); return 0; }"}),
        json!({"id":"c","question":"다음 행렬에서 거리를 구하세요.", "visual":{"kind":"table","content":"0 1\n1 0"}}),
    ];
    let issues = review(&items);
    assert_eq!(issues.len(), 2);
    assert_eq!(issues[0]["issue"], "missing_source_example");
    assert_eq!(issues[1]["issue"], "multiline_code_required");
}
