use anyhow::{bail, Result};
use lapal_core::notes::NoteStore;
use lapal_core::{discover, init, offer, pair, peers, send, serve_named};
use std::{env, fs, net::SocketAddr, path::PathBuf};

#[tokio::main]
async fn main() -> Result<()> {
    let args: Vec<String> = env::args().collect();
    if args.len() < 3 {
        bail!("usage: lapal-core <data-dir> mcp|init|offer|pair|peers|discover|serve|send|note-new|note-rename|note-list|note-append|note-ink-new|note-ink-save|note-pages|note-read|note-copy|note-page-delete|note-page-mark|note-page-created|note-backup|block-append|block-list|block-read|block-update|block-dump|block-sync|note-manifest ...");
    }
    let dir = PathBuf::from(&args[1]);
    let _ = lapal_core::mcp::turtleneck::CACHE_DIR.set(dir.clone());
    // Turtleneck may run from inside the signed app bundle: Python must not write __pycache__ there.
    env::set_var("PYTHONDONTWRITEBYTECODE", "1");
    match args[2].as_str() {
        "init" => println!("{}", init(&dir)?),
        "offer" if args.len() == 5 => println!("{}", offer(&dir, &args[3], &args[4])?),
        "pair" if args.len() == 4 => println!("{}", serde_json::to_string(&pair(&dir, &args[3])?)?),
        "peers" => println!("{}", serde_json::to_string(&peers(&dir)?)?),
        "discover" => {
            for (name, addrs) in discover(5).await? {
                println!("{name}: {addrs:?}");
            }
        }
        "serve" if args.len() >= 4 => {
            let bind: SocketAddr = args[3].parse()?;
            let alias = args
                .windows(2)
                .find(|pair| pair[0] == "--alias")
                .map(|pair| pair[1].as_str())
                .unwrap_or("Lapal");
            serve_named(&dir, bind, !args.iter().any(|x| x == "--no-mdns"), alias).await?;
        }
        "send" if args.len() >= 5 => {
            let address = if args.len() > 5 {
                Some(args[5].parse()?)
            } else {
                None
            };
            println!(
                "{}",
                send(&dir, &args[3], &PathBuf::from(&args[4]), address).await?
            );
        }
        "study-prep" if args.len() == 4 => {
            let input = serde_json::from_reader(std::io::stdin().lock())?;
            println!("{}", lapal_core::mcp::turtleneck::prep::step(&dir, args[3].parse()?, &input)?);
        }
        "mcp" => lapal_core::mcp::run(&dir)?,
        "note-new" if args.len() == 4 || args.len() == 5 => {
            let parent = args.get(4).map(|value| value.parse()).transpose()?;
            let mut store = NoteStore::open(&dir.join("notes"))?;
            let note = store.create_child_note(&args[3], parent)?;
            if parent.is_some() { lapal_core::mcp::cards::sync(&dir.join("notes"), &mut store)?; }
            println!("{note}");
        }
        "note-rename" if args.len() == 5 => {
            NoteStore::open(&dir.join("notes"))?.rename_note(args[3].parse()?, &args[4])?;
        }
        "note-list" if args.len() == 3 => {
            println!(
                "{}",
                serde_json::to_string(&NoteStore::open(&dir.join("notes"))?.list_notes()?)?
            );
        }
        "media-import" if args.len() == 4 => {
            println!("{}", NoteStore::open(&dir.join("notes"))?.import_media(&PathBuf::from(&args[3]))?);
        }
        "note-append" if args.len() == 5 => {
            let source = PathBuf::from(&args[4]);
            let mime = match source.extension().and_then(|value| value.to_str()).map(str::to_ascii_lowercase).as_deref() {
                Some("pdf") => Some("application/pdf"),
                Some("png") => Some("image/png"),
                Some("jpg") | Some("jpeg") => Some("image/jpeg"),
                _ => None,
            };
            let mut store = NoteStore::open(&dir.join("notes"))?;
            println!(
                "{}",
                store.append_file(args[3].parse()?, &source, mime)?
            );
        }
        "note-ink-new" if args.len() == 4 => {
            let mut store = NoteStore::open(&dir.join("notes"))?;
            let document = serde_json::json!({
                "version": 1,
                "kind": "ink",
                "width": 1024.0,
                "height": 1365.0,
                "strokes": []
            });
            println!("{}", store.append_page(args[3].parse()?, document.to_string().as_bytes())?);
        }
        "note-ink-save" if args.len() == 6 => {
            let source = PathBuf::from(&args[5]);
            let mut store = NoteStore::open(&dir.join("notes"))?;
            store.update_page(args[3].parse()?, args[4].parse()?, &fs::read(source)?)?;
        }
        "note-pages" if args.len() == 4 => {
            println!(
                "{}",
                serde_json::to_string(
                    &NoteStore::open(&dir.join("notes"))?.list_pages(args[3].parse()?)?
                )?
            );
        }
        "note-read" if args.len() == 5 => {
            let store = NoteStore::open(&dir.join("notes"))?;
            let content = store
                .read_page(args[3].parse()?, args[4].parse()?)?
                .ok_or_else(|| anyhow::anyhow!("page does not exist"))?;
            println!("{}", base64::Engine::encode(&base64::engine::general_purpose::STANDARD, content));
        }
        "note-copy" if args.len() == 6 => {
            NoteStore::open(&dir.join("notes"))?.copy_page(args[3].parse()?, args[4].parse()?, &PathBuf::from(&args[5]))?;
        }
        "note-page-delete" if args.len() == 5 => {
            NoteStore::open(&dir.join("notes"))?.delete_page(args[3].parse()?, args[4].parse()?)?;
        }
        "note-page-mark" if args.len() == 6 => {
            // <note> <page> <milliseconds since 1970 | none>
            let at = if args[5] == "none" { None } else { Some(args[5].parse()?) };
            NoteStore::open(&dir.join("notes"))?.mark_page_deleted(args[3].parse()?, args[4].parse()?, at)?;
        }
        "note-page-created" if args.len() == 6 => {
            // <note> <page> <milliseconds since 1970>
            NoteStore::open(&dir.join("notes"))?.mark_page_created(args[3].parse()?, args[4].parse()?, args[5].parse()?)?;
        }
        "note-page-move" if args.len() == 7 => {
            NoteStore::open(&dir.join("notes"))?.move_page(args[3].parse()?, args[4].parse()?, args[5].parse()?, args[6].parse()?)?;
        }
        "note-page-rotate" if args.len() == 5 => {
            println!("{}", NoteStore::open(&dir.join("notes"))?.rotate_page(args[3].parse()?, args[4].parse()?)?);
        }
        "note-backup" if args.len() == 4 => {
            NoteStore::open(&dir.join("notes"))?.backup_to(&PathBuf::from(&args[3]))?;
        }
        "block-append" if args.len() == 6 => {
            let source = PathBuf::from(&args[5]);
            let mut store = NoteStore::open(&dir.join("notes"))?;
            println!("{}", store.append_block(args[3].parse()?, &args[4], &fs::read(source)?)?);
        }
        "block-list" if args.len() == 4 => {
            println!("{}", serde_json::to_string(&NoteStore::open(&dir.join("notes"))?.list_blocks(args[3].parse()?)?)?);
        }
        "block-read" if args.len() == 5 => {
            let content = NoteStore::open(&dir.join("notes"))?
                .read_block(args[3].parse()?, args[4].parse()?)?
                .ok_or_else(|| anyhow::anyhow!("block does not exist"))?;
            println!("{}", base64::Engine::encode(&base64::engine::general_purpose::STANDARD, content));
        }
        "block-update" if args.len() == 6 => {
            let source = PathBuf::from(&args[5]);
            let mut store = NoteStore::open(&dir.join("notes"))?;
            store.update_block(args[3].parse()?, args[4].parse()?, &fs::read(source)?)?;
        }
        "block-dump" if args.len() == 4 => {
            println!("{}", serde_json::to_string(&NoteStore::open(&dir.join("notes"))?.dump_blocks(args[3].parse()?)?)?);
        }
        "block-sync" if args.len() == 5 => {
            let blocks: Vec<lapal_core::notes::BlockWrite> = serde_json::from_slice(&fs::read(PathBuf::from(&args[4]))?)?;
            let ids = NoteStore::open(&dir.join("notes"))?.sync_blocks(args[3].parse()?, &blocks)?;
            println!("{}", serde_json::to_string(&ids)?);
        }
        "block-page-text" if args.len() == 5 => {
            let text = String::from_utf8(fs::read(PathBuf::from(&args[4]))?)?;
            NoteStore::open(&dir.join("notes"))?.set_page_text(args[3].parse()?, &text)?;
        }
        "note-mark-deleted" if args.len() == 5 => {
            let at = if args[4] == "none" { None } else { Some(args[4].parse()?) };
            let mut store = NoteStore::open(&dir.join("notes"))?;
            store.mark_note_deleted(args[3].parse()?, at)?;
            lapal_core::mcp::cards::sync(&dir.join("notes"), &mut store)?;
        }
        "note-trash-child" if args.len() == 6 => {
            let mut store = NoteStore::open(&dir.join("notes"))?;
            store.trash_child_note(args[3].parse()?, args[4].parse()?, args[5].parse()?)?;
            lapal_core::mcp::cards::sync(&dir.join("notes"), &mut store)?;
        }
        "note-delete" if args.len() == 4 => {
            NoteStore::open(&dir.join("notes"))?.delete_note(args[3].parse()?)?;
        }
        "note-append-pdf" if args.len() == 7 => {
            let ids = NoteStore::open(&dir.join("notes"))?.append_pdf(args[3].parse()?, &PathBuf::from(&args[4]), args[5].parse()?, args[6].parse()?)?;
            println!("{}", serde_json::to_string(&ids)?);
        }
        "note-move" if args.len() >= 5 => {
            let parent = if args[4] == "none" { None } else { Some(args[4].parse()?) };
            let ids = std::iter::once(&args[3])
                .chain(args[5..].iter())
                .map(|id| id.parse())
                .collect::<std::result::Result<Vec<i64>, _>>()?;
            let mut store = NoteStore::open(&dir.join("notes"))?;
            store.move_notes(&ids, parent)?;
            lapal_core::mcp::cards::sync(&dir.join("notes"), &mut store)?;
        }
        "note-search" if args.len() == 4 => {
            println!("{}", serde_json::to_string(&NoteStore::open(&dir.join("notes"))?.search_text(&args[3])?)?);
        }
        // The text comes on stdin: it may hold a secret, which must not appear in arguments or files.
        "route-message" if args.len() == 3 => {
            let mut text = String::new();
            std::io::Read::read_to_string(&mut std::io::stdin(), &mut text)?;
            println!("{}", lapal_core::guard::route(&text));
        }
        "guard-tool" if args.len() == 3 => {
            let mut text = String::new();
            std::io::Read::read_to_string(&mut std::io::stdin(), &mut text)?;
            println!("{}", serde_json::json!({"blocked": lapal_core::guard::guard_tool(&text)}));
        }
        "turtleneck-assignments" if args.len() == 3 => {
            println!("{}", serde_json::json!({"assignments": lapal_core::mcp::turtleneck::assignments()?}));
        }
        "concepts" if args.len() == 4 => {
            let mut store = NoteStore::open(&dir.join("notes"))?;
            println!("{}", lapal_core::mcp::concepts::overview(&dir, &mut store, args[3].parse()?)?);
        }
        "latest-analysis" if args.len() == 4 => {
            println!("{}", lapal_core::mcp::turtleneck::latest_analysis(&dir, args[3].parse()?)?);
        }
        "concept-level" if args.len() == 6 => {
            println!("{}", lapal_core::mcp::concepts::set_level(&dir, args[3].parse()?, &args[4], &args[5])?);
        }
        "repository-list" if args.len() == 3 => {
            let store = NoteStore::open(&dir.join("notes"))?;
            println!("{}", lapal_core::mcp::repository::list(&dir, &store)?);
        }
        // repository-set <note> on <course id> <course name> | repository-set <note> off
        "repository-set" if args.len() == 5 && args[4] == "off" || args.len() == 7 && args[4] == "on" => {
            let store = NoteStore::open(&dir.join("notes"))?;
            let on = args[4] == "on";
            let (course, name) = if on { (args[5].as_str(), args[6].as_str()) } else { ("", "") };
            println!("{}", lapal_core::mcp::repository::set(&dir, &store, args[3].parse()?, on, course, name)?);
        }
        "turtleneck-sync" if args.len() == 3 || args.len() == 4 => {
            let force = args.get(3).is_some_and(|a| a == "--force");
            println!("{}", serde_json::json!({"report": lapal_core::mcp::turtleneck::sync(force)?}));
        }
        // Note sharing over Turtleneck's mesh: <my peer id> <note key>.
        "mesh-diff" if args.len() == 5 => println!("{}", lapal_core::mesh_share::diff(&dir, &args[3], &args[4])?),
        "mesh-apply" if args.len() == 5 => {
            let payload: serde_json::Value = serde_json::from_reader(std::io::stdin().lock())?;
            println!("{}", lapal_core::mesh_share::apply(&dir, &args[3], &args[4], &payload)?);
        }
        "mesh-shares" if args.len() == 3 => println!("{}", serde_json::to_string(&lapal_core::mesh_share::shared(&dir)?)?),
        "turtleneck-vault" if args.len() == 4 => {
            let mut request = String::new();
            std::io::Read::read_to_string(&mut std::io::stdin(), &mut request)?;
            println!("{}", lapal_core::mcp::turtleneck::vault(&args[3], &request)?);
        }
        "turtleneck-connect" if args.len() == 3 => {
            lapal_core::mcp::turtleneck::connect()?;
            println!("{}", serde_json::json!({"started": true}));
        }
        "turtleneck-exam-answer" if args.len() == 5 => println!("{}", lapal_core::mcp::turtleneck::exam_answer(&args[3], &args[4])?),
        "turtleneck-pause-exam" if args.len() == 4 => {
            lapal_core::mcp::turtleneck::pause_exam(&dir, &args[3])?;
            println!("{}", serde_json::json!({"paused": args[3]}));
        }
        "turtleneck-resume-exam" if args.len() == 4 => println!("{}", lapal_core::mcp::turtleneck::resume_exam(&dir, &args[3])?),
        "turtleneck-paused-exams" if args.len() == 3 => {
            println!("{}", serde_json::json!({"paused": lapal_core::mcp::turtleneck::paused_exams(&dir)}));
        }
        "turtleneck-share-exams" if args.len() >= 5 => {
            // out.html exam-id…
            println!("{}", lapal_core::mcp::turtleneck::share_exams(&args[4..], &PathBuf::from(&args[3]))?);
        }
        "turtleneck-feed" if args.len() == 3 => println!("{}", lapal_core::mcp::turtleneck::feed()?),
        "turtleneck-lecture-audio" if args.len() == 4 || args.len() == 5 => {
            let not_for_attendance = args.get(4).is_some_and(|a| a == "not-for-attendance");
            println!("{}", lapal_core::mcp::turtleneck::lecture_audio(&args[3], not_for_attendance)?);
        }
        "turtleneck-lecture-media" if args.len() == 5 => println!("{}", lapal_core::mcp::turtleneck::lecture_media(&args[3], &args[4])?),
        "turtleneck-courses" if args.len() == 3 => {
            println!("{}", serde_json::json!({"courses": lapal_core::mcp::turtleneck::courses()?}));
        }
        "calendar-list" if args.len() == 3 => println!("{}", lapal_core::mcp::calendar::list(&dir)?),
        "daily-report" if args.len() == 3 => println!("{}", lapal_core::mcp::calendar::report(&dir)?),
        "recording-transcript-note" if args.len() == 4 => {
            println!("{}", lapal_core::mcp::transcripts::save(&dir, &mut NoteStore::open(&dir.join("notes"))?, &args[3])?);
        }
        "notes-sync-cards" if args.len() == 3 => {
            println!("{}", lapal_core::mcp::cards::sync(&dir.join("notes"), &mut NoteStore::open(&dir.join("notes"))?)?);
        }
        "calendar-scan" if args.len() == 3 => println!("{}", lapal_core::mcp::calendar::scan(&dir)?),
        "calendar-add" if args.len() == 6 || args.len() == 7 => {
            // title date(or first..last) time(or "") [detail]
            let (date, end) = args[4].split_once("..").map_or((args[4].as_str(), None), |(a, b)| (a, Some(b)));
            let time = Some(args[5].as_str());
            let detail = args.get(6).map(String::as_str).unwrap_or("");
            println!("{}", lapal_core::mcp::calendar::add(&dir, &args[3], date, end, time, detail, "user")?);
        }
        "calendar-remove" if args.len() == 4 => println!("{}", lapal_core::mcp::calendar::remove(&dir, &args[3])?),
        "calendar-mark" if args.len() == 5 || args.len() == 6 => {
            let reason = args.get(5).map(String::as_str).unwrap_or("");
            println!("{}", lapal_core::mcp::calendar::mark(&dir, &args[3], args[4] == "handled", reason)?);
        }
        "turtleneck-check-assignments" if args.len() == 3 => {
            println!("{}", serde_json::json!({"report": lapal_core::mcp::turtleneck::check_assignments()?}));
        }
        "turtleneck-status" if args.len() == 3 => {
            println!("{}", lapal_core::mcp::turtleneck::status());
        }
        "turtleneck-update" if args.len() == 4 && (args[3] == "check" || args[3] == "apply") => {
            println!("{}", lapal_core::mcp::turtleneck::update(args[3] == "apply")?);
        }
        "turtleneck-materials" if args.len() == 3 => {
            println!("{}", serde_json::json!({"materials": lapal_core::mcp::turtleneck::materials()?}));
        }
        "turtleneck-approved-file" if args.len() == 4 => {
            let input = serde_json::from_reader(std::io::stdin().lock())?;
            println!("{}", lapal_core::mcp::turtleneck::permission::download(&args[3], input)?);
        }
        "turtleneck-fetch" if args.len() == 4 => {
            let (path, title) = lapal_core::mcp::turtleneck::fetch(&args[3])?;
            println!("{}", serde_json::json!({"path": path, "title": title}));
        }
        "turtleneck-exams" if args.len() == 4 => {
            use lapal_core::mcp::turtleneck;
            let exams = if args[3] == "all" { turtleneck::all_exams()? } else { turtleneck::exams(args[3].parse()?)? };
            let launcher = turtleneck::launcher().unwrap_or(serde_json::Value::Null);
            println!("{}", serde_json::json!({"exams": exams, "launcher": launcher}));
        }
        "turtleneck-material-exams" if args.len() == 4 => {
            use lapal_core::mcp::turtleneck;
            let exams = turtleneck::material::exams_for(&dir, &NoteStore::open(&dir.join("notes"))?, args[3].parse()?)?;
            println!("{}", serde_json::json!({"exams": exams, "launcher": turtleneck::launcher().unwrap_or(serde_json::Value::Null)}));
        }
        "turtleneck-grade-exam" if args.len() == 4 => println!("{}", lapal_core::mcp::turtleneck::grade::grade(&dir, &args[3])?),
        "turtleneck-retake-exam" if args.len() == 4 => println!("{}", lapal_core::mcp::turtleneck::material::retake(&args[3])?),
        "turtleneck-exam-mistakes" if args.len() == 4 => println!("{}", lapal_core::mcp::turtleneck::exam_mistakes(&args[3])?),
        "turtleneck-delete-exam" if args.len() == 4 => {
            lapal_core::mcp::turtleneck::delete_exam(&dir, &args[3])?;
            println!("{{}}");
        }
        "turtleneck-restore-exam" if args.len() == 4 => {
            lapal_core::mcp::turtleneck::restore_exam(&dir, &args[3])?;
            println!("{{}}");
        }
        "turtleneck-deleted-exams" if args.len() == 3 => {
            println!("{}", serde_json::json!({"exams": lapal_core::mcp::turtleneck::deleted_exams(&dir)?}));
        }
        "note-manifest" if args.len() == 3 => {
            println!(
                "{}",
                serde_json::to_string(&NoteStore::open(&dir.join("notes"))?.manifest()?)?
            );
        }
        _ => bail!("invalid command or arguments"),
    }
    Ok(())
}
