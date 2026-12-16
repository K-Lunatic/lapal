//! Note sharing over Turtleneck's mesh (Turtleneck docs/PEER_MESH_RFC.md, Lapal adapter A-2).
//!
//! Block ids are local to each device, so a shared note gives every page and block a key
//! `<peer that made it>:p<id>` / `:b<id>`, and each device keeps its own key → local id map in
//! `mesh-shares.json`. `diff` turns local edits since the last exchange into `page.sync` payloads;
//! `apply` writes a peer's block only when the peer based it on this device's current version.
//! Otherwise both changed it: both devices pick the same winner (larger content hash) for the block
//! and keep the other version right after it under the same derived key, so they converge with no copies twice.
use crate::mcp::{blank_page, log_edit, log_line};
use crate::notes::{BlockWrite, NoteStore};
use anyhow::{bail, Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};

/// Stay under the mesh's 256 KiB message limit with room for the envelope.
const MAX_PAYLOAD: usize = 200 * 1024;

#[derive(Debug, Default, Serialize, Deserialize)]
struct Shares {
    notes: BTreeMap<String, Share>,
}

#[derive(Debug, Serialize, Deserialize)]
struct Share {
    note: i64,
    pages: BTreeMap<String, PageState>,
}

/// What both sides last agreed a page looked like.
#[derive(Debug, Default, Clone, Serialize, Deserialize)]
struct PageState {
    id: i64,
    ink: Option<String>,
    /// (key, local id, content hash), in page order.
    blocks: Vec<(String, i64, String)>,
}

fn shares_path(dir: &Path) -> PathBuf {
    dir.join("mesh-shares.json")
}

fn load(dir: &Path) -> Result<Shares> {
    let path = shares_path(dir);
    if !path.exists() {
        return Ok(Shares::default());
    }
    Ok(serde_json::from_slice(&std::fs::read(path)?)?)
}

fn save(dir: &Path, shares: &Shares) -> Result<()> {
    let path = shares_path(dir);
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, serde_json::to_vec_pretty(shares)?)?;
    std::fs::rename(tmp, path)?;
    Ok(())
}

fn hash(parts: &[&[u8]]) -> String {
    let mut h = Sha256::new();
    for part in parts {
        h.update((part.len() as u64).to_be_bytes());
        h.update(part);
    }
    hex::encode(&h.finalize()[..16])
}

fn block_hash(kind: &str, content: &str) -> String {
    hash(&[kind.as_bytes(), content.as_bytes()])
}

/// Text blocks of a page as (id, kind, content), leaving out recognized page text, which each device makes itself.
fn blocks_of(store: &NoteStore, page: i64) -> Result<Vec<(i64, String, String)>> {
    Ok(store
        .dump_blocks(page)?
        .into_iter()
        .filter(|b| b.kind != "pagetext")
        .filter_map(|b| {
            let content = String::from_utf8(STANDARD.decode(&b.content).ok()?).ok()?;
            Some((b.id, b.kind, content))
        })
        .collect())
}

fn note_of_key(me: &str, note_key: &str) -> Option<i64> {
    let (owner, id) = note_key.split_once(':')?;
    (owner == me).then(|| id.parse().ok()).flatten()
}

/// Keys of the notes this device shares or has received.
pub fn shared(dir: &Path) -> Result<Vec<String>> {
    Ok(load(dir)?.notes.into_keys().collect())
}

/// Local edits to a shared note since the last exchange, as `page.sync` payloads (one per changed page).
/// Records them as exchanged. Pages too large for one message are skipped and named in `skipped`.
pub fn diff(dir: &Path, me: &str, note_key: &str) -> Result<Value> {
    let notes = dir.join("notes");
    let store = NoteStore::open(&notes)?;
    let mut shares = load(dir)?;
    let note = match shares.notes.get(note_key) {
        Some(share) => share.note,
        None => note_of_key(me, note_key).context("not a note this device shares")?,
    };
    let title = store.list_notes()?.into_iter().find(|n| n.id == note).map(|n| n.title).context("shared note no longer exists")?;
    let share = shares.notes.entry(note_key.to_string()).or_insert_with(|| Share { note, pages: BTreeMap::new() });
    let mut payloads = Vec::new();
    let mut skipped = Vec::new();
    for (position, page) in store.list_pages(note)?.into_iter().filter(|p| p.deleted_at.is_none()).enumerate() {
        let page_key = share.pages.iter().find(|(_, s)| s.id == page.id).map(|(k, _)| k.clone())
            .unwrap_or_else(|| format!("{me}:p{}", page.id));
        let previous = share.pages.get(&page_key).cloned();
        let known: HashMap<i64, (String, String)> = previous.iter()
            .flat_map(|s| s.blocks.iter().map(|(k, id, h)| (*id, (k.clone(), h.clone())))).collect();
        let mut state = PageState { id: page.id, ink: previous.as_ref().and_then(|p| p.ink.clone()), blocks: vec![] };
        let mut out_blocks = Vec::new();
        let mut changed = previous.is_none();
        for (id, kind, content) in blocks_of(&store, page.id)? {
            let h = block_hash(&kind, &content);
            let (key, old) = match known.get(&id) {
                Some((k, old)) => (k.clone(), Some(old.clone())),
                None => (format!("{me}:b{id}"), None),
            };
            if old.as_deref() == Some(h.as_str()) {
                out_blocks.push(json!({ "key": key }));
            } else {
                changed = true;
                out_blocks.push(json!({ "key": key, "kind": kind, "content": content, "baseHash": old }));
            }
            state.blocks.push((key, id, h));
        }
        let previous_order: Vec<&String> = previous.iter().flat_map(|p| p.blocks.iter().map(|(k, _, _)| k)).collect();
        if previous_order != state.blocks.iter().map(|(k, _, _)| k).collect::<Vec<_>>() {
            changed = true;
        }
        let mut payload = json!({ "op": "page.sync", "noteTitle": title, "page": page_key, "position": position, "blocks": out_blocks });
        if page.storage_kind == "inline" {
            if let Some(ink) = store.read_page(note, page.id)?.and_then(|b| String::from_utf8(b).ok()) {
                let h = hash(&[ink.as_bytes()]);
                if state.ink.as_deref() != Some(h.as_str()) {
                    changed = true;
                    payload["ink"] = json!({ "content": ink, "baseHash": state.ink });
                    state.ink = Some(h);
                }
            }
        }
        if !changed {
            continue;
        }
        // shortcut: an oversized page is skipped rather than split; split it into chunks once large pages need sharing.
        if serde_json::to_vec(&payload)?.len() > MAX_PAYLOAD {
            skipped.push(page_key);
            continue;
        }
        share.pages.insert(page_key, state);
        payloads.push(payload);
    }
    save(dir, &shares)?;
    Ok(json!({ "payloads": payloads, "skipped": skipped }))
}

/// Writes one `page.sync` from a peer. Returns how many blocks were updated and kept as conflicts.
pub fn apply(dir: &Path, me: &str, note_key: &str, payload: &Value) -> Result<Value> {
    if payload["op"] != "page.sync" {
        bail!("unsupported note.patch op");
    }
    let page_key = payload["page"].as_str().context("page key missing")?.to_string();
    let notes = dir.join("notes");
    let mut store = NoteStore::open(&notes)?;
    let mut shares = load(dir)?;
    if !shares.notes.contains_key(note_key) {
        let note = match note_of_key(me, note_key) {
            Some(id) => id,
            None => {
                let title = payload["noteTitle"].as_str().filter(|t| !t.is_empty()).unwrap_or("Shared note");
                let id = store.create_note(title)?;
                log_line(&notes, json!({ "note": id, "page": 0 }))?;
                id
            }
        };
        shares.notes.insert(note_key.to_string(), Share { note, pages: BTreeMap::new() });
    }
    let share = shares.notes.get_mut(note_key).unwrap();
    let note = share.note;
    let mut state = match share.pages.get(&page_key) {
        Some(state) => state.clone(),
        None => {
            let id = store.append_page(note, blank_page().as_bytes())?;
            PageState { id, ..Default::default() }
        }
    };
    let page = state.id;
    let current: HashMap<i64, (String, String)> = blocks_of(&store, page)?.into_iter().map(|(id, k, c)| (id, (k, c))).collect();
    let current_hash = |id: i64| current.get(&id).map(|(k, c)| block_hash(k, c));
    let previous: HashMap<String, (i64, String)> = state.blocks.iter().map(|(k, id, h)| (k.clone(), (*id, h.clone()))).collect();

    let incoming = payload["blocks"].as_array().context("blocks missing")?;
    let incoming_keys: HashSet<&str> = incoming.iter().filter_map(|b| b["key"].as_str()).collect();
    // (write, key to record, hash to record): key None marks a block only this device has.
    let mut plan: Vec<(BlockWrite, Option<String>, String)> = Vec::new();
    let mut used = HashSet::new();
    let (mut updated, mut conflicts) = (0, 0);
    for block in incoming {
        let key = block["key"].as_str().context("block key missing")?;
        let local = previous.get(key).map(|(id, _)| *id).filter(|id| current.contains_key(id));
        let synced = previous.get(key).map(|(_, h)| h.clone());
        match (block.get("content").and_then(Value::as_str), local) {
            (Some(content), Some(id)) => {
                let kind = block["kind"].as_str().context("block kind missing")?;
                let new_hash = block_hash(kind, content);
                let mine = current_hash(id).unwrap();
                used.insert(id);
                if mine == new_hash || block["baseHash"].as_str() == Some(mine.as_str()) {
                    if mine != new_hash {
                        updated += 1;
                    }
                    plan.push((BlockWrite { id: Some(id), kind: kind.into(), content: content.into() }, Some(key.into()), new_hash));
                } else {
                    conflicts += 1;
                    let ours = current[&id].clone();
                    let theirs = (kind.to_string(), content.to_string());
                    let (winner, loser, loser_hash) = if mine > new_hash { (ours, theirs, new_hash.clone()) } else { (theirs, ours, mine.clone()) };
                    // Recorded as the peer's version, so a winning local edit is sent on the next diff.
                    plan.push((BlockWrite { id: Some(id), kind: winner.0, content: winner.1 }, Some(key.into()), new_hash));
                    let copy = format!("{key}~{}", &loser_hash[..12]);
                    if !previous.contains_key(&copy) && !incoming_keys.contains(copy.as_str()) {
                        // Empty hash: not yet exchanged, so the next diff sends it too.
                        plan.push((BlockWrite { id: None, kind: loser.0, content: loser.1 }, Some(copy), String::new()));
                    }
                }
            }
            (Some(content), None) => {
                let kind = block["kind"].as_str().context("block kind missing")?;
                updated += 1;
                plan.push((BlockWrite { id: None, kind: kind.into(), content: content.into() }, Some(key.into()), block_hash(kind, content)));
            }
            (None, Some(id)) => {
                used.insert(id);
                let (k, c) = current[&id].clone();
                plan.push((BlockWrite { id: Some(id), kind: k, content: c }, Some(key.into()), synced.unwrap_or_default()));
            }
            (None, None) => {}
        }
    }
    // Blocks the peer removed: drop them unless changed here since, then they stay.
    for (key, (id, synced)) in &previous {
        if incoming_keys.contains(key.as_str()) || !current.contains_key(id) {
            continue;
        }
        if current_hash(*id).as_deref() == Some(synced.as_str()) {
            used.insert(*id);
            updated += 1;
        } else {
            conflicts += 1;
        }
    }
    // Everything else on the page (added here, not yet sent, or kept above) stays, after the shared blocks.
    for (id, kind, content) in blocks_of(&store, page)? {
        if !used.contains(&id) {
            let key = previous.iter().find(|(_, (i, _))| *i == id).map(|(k, _)| k.clone());
            let synced = key.as_ref().map(|k| previous[k].1.clone()).unwrap_or_default();
            plan.push((BlockWrite { id: Some(id), kind, content }, key, synced));
        }
    }
    let writes: Vec<BlockWrite> = plan.iter().map(|(w, _, _)| BlockWrite { id: w.id, kind: w.kind.clone(), content: w.content.clone() }).collect();
    let ids = store.sync_blocks(page, &writes)?;
    state.blocks = plan.into_iter().zip(ids).filter_map(|((_, key, h), id)| key.map(|k| (k, id, h))).collect();

    if let Some(ink) = payload.get("ink") {
        let content = ink["content"].as_str().context("ink content missing")?;
        let mine = store.read_page(note, page)?.map(|b| hash(&[&b]));
        if mine.as_deref() == ink["baseHash"].as_str() || state.ink.is_none() {
            store.update_page(note, page, content.as_bytes())?;
            state.ink = Some(hash(&[content.as_bytes()]));
        } else if mine.as_deref() != Some(hash(&[content.as_bytes()]).as_str()) {
            // shortcut: concurrent ink edits keep this device's strokes; merge strokes once both sides draw at once.
            conflicts += 1;
        }
    }
    share.pages.insert(page_key, state);
    save(dir, &shares)?;
    log_edit(&notes, note, page)?;
    Ok(json!({ "note": note, "page": page, "updated": updated, "conflicts": conflicts }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn text(t: &str) -> String {
        json!({ "text": t }).to_string()
    }

    /// Two devices, A sharing one note with B; every diff is applied on the other side.
    struct Pair {
        a: tempfile::TempDir,
        b: tempfile::TempDir,
        key: String,
    }

    impl Pair {
        fn new() -> (Pair, i64, i64) {
            let (a, b) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
            let mut store = NoteStore::open(&a.path().join("notes")).unwrap();
            let note = store.create_note("Shared").unwrap();
            let page = store.append_page(note, blank_page().as_bytes()).unwrap();
            store.sync_blocks(page, &[BlockWrite { id: None, kind: "text".into(), content: text("one") }]).unwrap();
            (Pair { a, b, key: format!("A:{note}") }, note, page)
        }

        fn send(&self, from: &Path, me: &str, to: &Path, them: &str) -> Vec<Value> {
            let out = diff(from, me, &self.key).unwrap();
            out["payloads"].as_array().unwrap().iter().map(|p| apply(to, them, &self.key, p).unwrap()).collect()
        }

        fn texts(dir: &Path) -> Vec<String> {
            let store = NoteStore::open(&dir.join("notes")).unwrap();
            let shares = load(dir).unwrap();
            let share = shares.notes.values().next().unwrap();
            let page = share.pages.values().next().unwrap().id;
            blocks_of(&store, page).unwrap().into_iter().map(|(_, _, c)| serde_json::from_str::<Value>(&c).unwrap()["text"].as_str().unwrap().to_string()).collect()
        }

        fn edit(dir: &Path, edit: impl FnOnce(&mut Vec<BlockWrite>)) {
            let mut store = NoteStore::open(&dir.join("notes")).unwrap();
            let page = load(dir).unwrap().notes.values().next().unwrap().pages.values().next().unwrap().id;
            let mut blocks: Vec<BlockWrite> = blocks_of(&store, page).unwrap().into_iter()
                .map(|(id, kind, content)| BlockWrite { id: Some(id), kind, content }).collect();
            edit(&mut blocks);
            store.sync_blocks(page, &blocks).unwrap();
        }
    }

    #[test]
    fn snapshot_then_edits_flow_both_ways_without_echo() {
        let (p, _, _) = Pair::new();
        let (a, b) = (p.a.path(), p.b.path());
        p.send(a, "A", b, "B");
        assert_eq!(Pair::texts(b), ["one"]);
        assert!(diff(b, "B", &p.key).unwrap()["payloads"].as_array().unwrap().is_empty(), "applying must not echo back");

        Pair::edit(b, |blocks| {
            blocks[0].content = text("one, edited on B");
            blocks.push(BlockWrite { id: None, kind: "text".into(), content: text("two from B") });
        });
        p.send(b, "B", a, "A");
        assert_eq!(Pair::texts(a), ["one, edited on B", "two from B"]);
        assert!(diff(a, "A", &p.key).unwrap()["payloads"].as_array().unwrap().is_empty());

        Pair::edit(a, |blocks| { blocks.remove(1); });
        p.send(a, "A", b, "B");
        assert_eq!(Pair::texts(b), ["one, edited on B"]);
    }

    fn settle(p: &Pair) {
        let (a, b) = (p.a.path(), p.b.path());
        for _ in 0..3 {
            p.send(a, "A", b, "B");
            p.send(b, "B", a, "A");
        }
        assert!(diff(a, "A", &p.key).unwrap()["payloads"].as_array().unwrap().is_empty(), "A still has something to send");
        assert!(diff(b, "B", &p.key).unwrap()["payloads"].as_array().unwrap().is_empty(), "B still has something to send");
    }

    fn assert_converged_with_both(p: &Pair) {
        let (on_a, on_b) = (Pair::texts(p.a.path()), Pair::texts(p.b.path()));
        assert_eq!(on_a, on_b, "devices disagree");
        assert_eq!(on_a.len(), 2, "each version exactly once: {on_a:?}");
        assert!(on_a.contains(&"A's version".to_string()) && on_a.contains(&"B's version".to_string()));
    }

    #[test]
    fn concurrent_edits_one_after_the_other_keep_both_versions_once() {
        let (p, _, _) = Pair::new();
        let (a, b) = (p.a.path(), p.b.path());
        p.send(a, "A", b, "B");
        Pair::edit(a, |blocks| blocks[0].content = text("A's version"));
        Pair::edit(b, |blocks| blocks[0].content = text("B's version"));
        let result = p.send(a, "A", b, "B");
        assert_eq!(result[0]["conflicts"], 1);
        settle(&p);
        assert_converged_with_both(&p);
    }

    #[test]
    fn concurrent_edits_crossing_in_flight_converge() {
        let (p, _, _) = Pair::new();
        let (a, b) = (p.a.path(), p.b.path());
        p.send(a, "A", b, "B");
        Pair::edit(a, |blocks| blocks[0].content = text("A's version"));
        Pair::edit(b, |blocks| blocks[0].content = text("B's version"));
        // Both diff before either hears from the other, as two live devices do.
        let from_a = diff(a, "A", &p.key).unwrap()["payloads"].clone();
        let from_b = diff(b, "B", &p.key).unwrap()["payloads"].clone();
        for payload in from_a.as_array().unwrap() { apply(b, "B", &p.key, payload).unwrap(); }
        for payload in from_b.as_array().unwrap() { apply(a, "A", &p.key, payload).unwrap(); }
        settle(&p);
        assert_converged_with_both(&p);
    }

    #[test]
    fn ink_follows_and_receiver_gets_a_titled_note() {
        let (p, note, page) = Pair::new();
        let (a, b) = (p.a.path(), p.b.path());
        let ink = json!({ "version": 1, "kind": "ink", "width": 1024.0, "height": 1365.0, "strokes": [[1, 2]] }).to_string();
        NoteStore::open(&a.join("notes")).unwrap().update_page(note, page, ink.as_bytes()).unwrap();
        let applied = p.send(a, "A", b, "B");
        let store = NoteStore::open(&b.join("notes")).unwrap();
        let local = applied[0]["note"].as_i64().unwrap();
        assert_eq!(store.list_notes().unwrap().iter().find(|n| n.id == local).unwrap().title, "Shared");
        assert_eq!(store.read_page(local, applied[0]["page"].as_i64().unwrap()).unwrap().unwrap(), ink.as_bytes());
    }
}
