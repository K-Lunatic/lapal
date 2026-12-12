use anyhow::{bail, Result};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use std::{fs, io::{Read, Write}, path::{Path, PathBuf}, time::{Duration, SystemTime, UNIX_EPOCH}};

const MAX_PAGE_BYTES: usize = 2 * 1024 * 1024;

#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct Note {
    pub id: i64,
    pub title: String,
    pub page_count: i64,
    /// Set for a page nested inside another note.
    pub parent_id: Option<i64>,
    /// Milliseconds since 1970 when it went to Recently Deleted.
    pub deleted_at: Option<i64>,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct PageInfo {
    pub id: i64,
    pub position: i64,
    pub byte_len: i64,
    pub storage_kind: String,
    pub mime_type: Option<String>,
    /// Milliseconds since 1970 when the page was added (None for pages added before this was kept) and deleted;
    /// deleted pages stay so replays can show them until then.
    pub created_at: Option<i64>,
    pub deleted_at: Option<i64>,
    /// For a page of a shared PDF: which page of it (from 0) and the file's name, the same for every page sharing it.
    pub pdf_page: Option<i64>,
    pub asset: Option<String>,
    pub rotation: i64,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct BlockInfo {
    pub id: i64,
    pub page_id: i64,
    pub position: i64,
    pub kind: String,
    pub byte_len: i64,
}

/// One block as the app saves it: `id` is None for a new block.
#[derive(Debug, Deserialize)]
pub struct BlockWrite {
    pub id: Option<i64>,
    pub kind: String,
    pub content: String,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct BlockBody {
    pub id: i64,
    pub kind: String,
    /// Base64, like block-read, so any bytes survive JSON.
    pub content: String,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct NoteManifest {
    pub schema_version: u8,
    pub notes: Vec<NoteManifestEntry>,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct NoteManifestEntry {
    pub id: i64,
    pub title: String,
    pub page_count: i64,
    pub pages: Vec<PageInfo>,
}

pub struct NoteStore {
    db: Connection,
    root: PathBuf,
}

impl NoteStore {
    pub fn open(root: &Path) -> Result<Self> {
        crate::private_dir(root)?;
        let db = Connection::open(root.join("notes.sqlite"))?;
        secure_file(&root.join("notes.sqlite"))?;
        db.busy_timeout(Duration::from_secs(5))?;
        db.pragma_update(None, "journal_mode", "WAL")?;
        db.pragma_update(None, "synchronous", "FULL")?;
        db.pragma_update(None, "foreign_keys", "ON")?;
        db.execute_batch(
            "CREATE TABLE IF NOT EXISTS notes (
                id INTEGER PRIMARY KEY,
                title TEXT NOT NULL,
                page_count INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS pages (
                id INTEGER PRIMARY KEY,
                note_id INTEGER NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
                position INTEGER NOT NULL,
                content BLOB NOT NULL,
                UNIQUE(note_id, position)
            );
            CREATE TABLE IF NOT EXISTS page_assets (
                page_id INTEGER PRIMARY KEY REFERENCES pages(id) ON DELETE CASCADE,
                path TEXT NOT NULL,
                mime_type TEXT,
                byte_len INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS blocks (
                id INTEGER PRIMARY KEY,
                page_id INTEGER NOT NULL REFERENCES pages(id) ON DELETE CASCADE,
                position INTEGER NOT NULL,
                kind TEXT NOT NULL,
                content BLOB NOT NULL,
                UNIQUE(page_id, position)
            );",
        )?;
        // Databases created before nested pages lack the column.
        let has_parent = db
            .prepare("SELECT 1 FROM pragma_table_info('notes') WHERE name = 'parent_id'")?
            .exists([])?;
        if !has_parent {
            db.execute_batch("ALTER TABLE notes ADD COLUMN parent_id INTEGER REFERENCES notes(id) ON DELETE CASCADE")?;
        }
        let has_deleted_at = db
            .prepare("SELECT 1 FROM pragma_table_info('pages') WHERE name = 'deleted_at'")?
            .exists([])?;
        if !has_deleted_at {
            db.execute_batch("ALTER TABLE pages ADD COLUMN deleted_at INTEGER")?;
        }
        let notes_have_deleted_at = db
            .prepare("SELECT 1 FROM pragma_table_info('notes') WHERE name = 'deleted_at'")?
            .exists([])?;
        if !notes_have_deleted_at {
            db.execute_batch("ALTER TABLE notes ADD COLUMN deleted_at INTEGER")?;
        }
        let has_pdf_page = db
            .prepare("SELECT 1 FROM pragma_table_info('page_assets') WHERE name = 'pdf_page'")?
            .exists([])?;
        if !has_pdf_page {
            db.execute_batch("ALTER TABLE page_assets ADD COLUMN pdf_page INTEGER")?;
        }
        let has_created_at = db
            .prepare("SELECT 1 FROM pragma_table_info('pages') WHERE name = 'created_at'")?
            .exists([])?;
        if !has_created_at {
            db.execute_batch("ALTER TABLE pages ADD COLUMN created_at INTEGER")?;
        }
        if !db.prepare("SELECT 1 FROM pragma_table_info('pages') WHERE name = 'rotation'")?.exists([])? {
            db.execute_batch("ALTER TABLE pages ADD COLUMN rotation INTEGER NOT NULL DEFAULT 0")?;
        }
        fs::create_dir_all(root.join("assets"))?;
        crate::private_dir(&root.join("assets"))?;
        Ok(Self { db, root: root.to_path_buf() })
    }

    pub fn create_note(&self, title: &str) -> Result<i64> {
        self.create_child_note(title, None)
    }

    pub fn create_child_note(&self, title: &str, parent: Option<i64>) -> Result<i64> {
        if title.trim().is_empty() || title.chars().count() > 120 {
            bail!("title must be 1–120 characters");
        }
        // The foreign key rejects a parent that does not exist.
        self.db
            .execute("INSERT INTO notes(title, parent_id) VALUES (?1, ?2)", params![title, parent])?;
        Ok(self.db.last_insert_rowid())
    }

    pub fn rename_note(&self, note_id: i64, title: &str) -> Result<()> {
        if title.trim().is_empty() || title.chars().count() > 120 {
            bail!("title must be 1–120 characters");
        }
        let updated = self.db.execute("UPDATE notes SET title = ?1 WHERE id = ?2", params![title, note_id])?;
        if updated == 0 {
            bail!("note does not exist");
        }
        Ok(())
    }

    pub fn list_notes(&self) -> Result<Vec<Note>> {
        let mut statement = self
            .db
            .prepare("SELECT id, title, page_count, parent_id, deleted_at FROM notes ORDER BY id DESC")?;
        let notes = statement
            .query_map([], |row| {
                Ok(Note {
                    id: row.get(0)?,
                    title: row.get(1)?,
                    page_count: row.get(2)?,
                    parent_id: row.get(3)?,
                    deleted_at: row.get(4)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(notes)
    }

    pub fn append_page(&mut self, note_id: i64, content: &[u8]) -> Result<i64> {
        self.append_page_record(note_id, content, None, None)
    }

    fn append_page_record(
        &mut self,
        note_id: i64,
        content: &[u8],
        asset: Option<(&Path, Option<&str>, i64)>,
        pdf_page: Option<i64>,
    ) -> Result<i64> {
        if content.len() > MAX_PAGE_BYTES {
            bail!("page exceeds 2 MiB limit");
        }
        let transaction = self.db.transaction()?;
        let updated = transaction.execute(
            "UPDATE notes SET page_count = page_count + 1 WHERE id = ?1",
            [note_id],
        )?;
        if updated == 0 {
            bail!("note does not exist");
        }
        let position: i64 = transaction.query_row(
            "SELECT page_count - 1 FROM notes WHERE id = ?1",
            [note_id],
            |row| row.get(0),
        )?;
        transaction.execute(
            "INSERT INTO pages(note_id, position, content, created_at)
             VALUES (?1, ?2, ?3, CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER))",
            params![note_id, position, content],
        )?;
        let page_id = transaction.last_insert_rowid();
        if let Some((asset_path, mime_type, byte_len)) = asset {
            transaction.execute(
                "INSERT INTO page_assets(page_id, path, mime_type, byte_len, pdf_page) VALUES (?1, ?2, ?3, ?4, ?5)",
                params![page_id, asset_path.to_string_lossy().to_string(), mime_type, byte_len, pdf_page],
            )?;
        }
        transaction.commit()?;
        Ok(page_id)
    }

    /// Adds pages `first..first + count` of a PDF (pages counted from 0) as pages of the note, all sharing one stored
    /// copy of the file. Identical PDFs, added before or by another note, share it too. Returns the new page ids.
    pub fn append_pdf(&mut self, note_id: i64, source: &Path, first: i64, count: i64) -> Result<Vec<i64>> {
        use sha2::{Digest, Sha256};
        if !(1..=10_000).contains(&count) || first < 0 {
            bail!("page range is not valid");
        }
        let mut hasher = Sha256::new();
        std::io::copy(&mut fs::File::open(source)?, &mut hasher)?;
        let asset_path = self.root.join("assets").join(format!("pdf-{}.pdf", hex::encode(hasher.finalize())));
        let byte_len = fs::metadata(source)?.len() as i64;
        if !asset_path.exists() {
            let partial = asset_path.with_extension(format!("partial-{}", std::process::id()));
            fs::copy(source, &partial)?;
            secure_file(&partial)?;
            fs::rename(&partial, &asset_path)?;
        }
        let mut added = Vec::with_capacity(count as usize);
        for index in first..first + count {
            let marker = format!("asset:{}#{index}", asset_path.file_name().and_then(|name| name.to_str()).unwrap_or_default());
            match self.append_page_record(note_id, marker.as_bytes(), Some((&asset_path, Some("application/pdf"), byte_len)), Some(index)) {
                Ok(page_id) => added.push(page_id),
                Err(error) => {
                    for page_id in added.into_iter().rev() {
                        let _ = self.delete_page(note_id, page_id);
                    }
                    self.remove_unused_asset(&asset_path.to_string_lossy());
                    return Err(error);
                }
            }
        }
        Ok(added)
    }

    /// Removes a stored file once no page uses it.
    fn remove_unused_asset(&self, stored: &str) {
        let used: bool = self.db
            .query_row("SELECT EXISTS(SELECT 1 FROM page_assets WHERE path = ?1)", [stored], |row| row.get(0))
            .unwrap_or(true);
        if !used {
            if let Ok(path) = self.trusted_asset_path(stored) {
                let _ = fs::remove_file(path);
            }
        }
    }

    pub fn append_file(&mut self, note_id: i64, source: &Path, mime_type: Option<&str>) -> Result<i64> {
        let metadata = fs::metadata(source)?;
        let extension = source.extension().and_then(|value| value.to_str()).unwrap_or("bin");
        let external = mime_type.is_some_and(|mime| mime.starts_with("image/")) || extension.eq_ignore_ascii_case("pdf") || metadata.len() as usize > MAX_PAGE_BYTES;
        if !external {
            return self.append_page(note_id, &fs::read(source)?);
        }
        let stamp = SystemTime::now().duration_since(UNIX_EPOCH)?.as_nanos();
        let asset_name = format!("asset-{stamp}-{}.{extension}", std::process::id());
        let asset_path = self.root.join("assets").join(asset_name);
        fs::copy(source, &asset_path)?;
        secure_file(&asset_path)?;
        let marker = format!("asset:{}", asset_path.file_name().and_then(|name| name.to_str()).unwrap_or_default());
        match self.append_page_record(note_id, marker.as_bytes(), Some((&asset_path, mime_type, metadata.len() as i64)), None) {
            Ok(page_id) => Ok(page_id),
            Err(error) => {
                let _ = fs::remove_file(asset_path);
                Err(error)
            }
        }
    }

    /// Saves local generated media once by content hash; embed blocks refer to its file name.
    pub fn import_media(&self, source: &Path) -> Result<String> {
        use sha2::{Digest, Sha256};
        let ext = source.extension().and_then(|value| value.to_str()).unwrap_or("").to_ascii_lowercase();
        if !["png", "jpg", "jpeg", "gif", "webp", "mp4", "webm"].contains(&ext.as_str()) {
            bail!("inline media must be PNG, JPEG, GIF, WebP, MP4, or WebM");
        }
        let size = fs::metadata(source)?.len();
        let max_mib: u64 = if matches!(ext.as_str(), "mp4" | "webm") { 2048 } else { 100 };
        if size == 0 || size > max_mib * 1024 * 1024 { bail!("inline media must be 1 byte–{max_mib} MiB"); }
        let mut input = fs::File::open(source)?;
        let mut header = [0u8; 16];
        let first = input.read(&mut header)?;
        let valid = match ext.as_str() {
            "png" => header.starts_with(b"\x89PNG\r\n\x1a\n"),
            "jpg" | "jpeg" => header.starts_with(b"\xff\xd8\xff"),
            "gif" => header.starts_with(b"GIF87a") || header.starts_with(b"GIF89a"),
            "webp" => header.starts_with(b"RIFF") && header.get(8..12) == Some(b"WEBP"),
            "mp4" => header.get(4..8) == Some(b"ftyp"),
            "webm" => header.starts_with(b"\x1a\x45\xdf\xa3"),
            _ => false,
        };
        if !valid { bail!("file does not match its media extension"); }
        let stamp = SystemTime::now().duration_since(UNIX_EPOCH)?.as_nanos();
        let temp = self.root.join("assets").join(format!("media-partial-{}-{stamp}", std::process::id()));
        let mut output = fs::OpenOptions::new().create_new(true).write(true).open(&temp)?;
        let result = (|| -> Result<String> {
            let mut hash = Sha256::new();
            hash.update(&header[..first]);
            output.write_all(&header[..first])?;
            let mut written = first as u64;
            let mut buffer = [0u8; 65536];
            loop {
                let count = input.read(&mut buffer)?;
                if count == 0 { break; }
                written += count as u64;
                if written > size { bail!("media changed while importing"); }
                hash.update(&buffer[..count]);
                output.write_all(&buffer[..count])?;
            }
            if written != size { bail!("media changed while importing"); }
            output.sync_all()?;
            drop(output);
            let name = format!("media-{}.{}", hex::encode(hash.finalize()), ext);
            let target = self.root.join("assets").join(&name);
            if target.exists() { fs::remove_file(&temp)?; }
            else { fs::rename(&temp, &target)?; secure_file(&target)?; }
            Ok(name)
        })();
        if result.is_err() { let _ = fs::remove_file(&temp); }
        result
    }

    /// The note a page is in.
    pub fn page_note(&self, page_id: i64) -> Result<Option<i64>> {
        Ok(self.db.query_row("SELECT note_id FROM pages WHERE id = ?1", [page_id], |row| row.get(0)).optional()?)
    }

    pub fn list_pages(&self, note_id: i64) -> Result<Vec<PageInfo>> {
        let mut statement = self.db.prepare(
            "SELECT p.id, p.position, COALESCE(a.byte_len, length(p.content)), CASE WHEN a.page_id IS NULL THEN 'inline' ELSE 'external' END, a.mime_type, p.deleted_at, p.created_at, a.pdf_page, a.path, p.rotation
             FROM pages p LEFT JOIN page_assets a ON a.page_id = p.id WHERE p.note_id = ?1 ORDER BY p.position",
        )?;
        let pages = statement
            .query_map([note_id], |row| {
                Ok(PageInfo {
                    id: row.get(0)?,
                    position: row.get(1)?,
                    byte_len: row.get(2)?,
                    storage_kind: row.get(3)?,
                    mime_type: row.get(4)?,
                    deleted_at: row.get(5)?,
                    created_at: row.get(6)?,
                    pdf_page: row.get(7)?,
                    rotation: row.get(9)?,
                    asset: row.get::<_, Option<String>>(8)?
                        .and_then(|path| Path::new(&path).file_name().map(|name| name.to_string_lossy().into_owned())),
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(pages)
    }

    /// Moves a note and the notes inside it to Recently Deleted (`Some(ms)`), or brings back (`None`) the note and
    /// those deleted along with it. A note restored from inside a still-deleted note moves to the top level.
    pub fn mark_note_deleted(&mut self, note_id: i64, at: Option<i64>) -> Result<()> {
        self.set_note_deleted(note_id, at, None)
    }

    /// A repository link may only trash an active note that still belongs to its repository.
    pub fn trash_child_note(&mut self, note_id: i64, at: i64, parent_id: i64) -> Result<()> {
        self.set_note_deleted(note_id, Some(at), Some(parent_id))
    }

    fn set_note_deleted(&mut self, note_id: i64, at: Option<i64>, expected_parent: Option<i64>) -> Result<()> {
        let transaction = self.db.transaction()?;
        let (current, parent): (Option<i64>, Option<i64>) = transaction
            .query_row("SELECT deleted_at, parent_id FROM notes WHERE id = ?1", [note_id], |row| Ok((row.get(0)?, row.get(1)?)))
            .optional()?
            .ok_or_else(|| anyhow::anyhow!("note does not exist"))?;
        if expected_parent.is_some() && (parent != expected_parent || current.is_some()) {
            bail!("the note is no longer an active child of the repository");
        }
        let subtree = "WITH RECURSIVE tree(id) AS (SELECT ?1 UNION SELECT n.id FROM notes n JOIN tree ON n.parent_id = tree.id)";
        match at {
            Some(at) => {
                // Notes deleted earlier keep their own time, so restoring this one doesn't bring them back.
                transaction.execute(&format!("{subtree} UPDATE notes SET deleted_at = ?2 WHERE id IN tree AND deleted_at IS NULL"), params![note_id, at])?;
            }
            None => {
                transaction.execute(&format!("{subtree} UPDATE notes SET deleted_at = NULL WHERE id IN tree AND deleted_at IS ?2"), params![note_id, current])?;
                transaction.execute(
                    "UPDATE notes SET parent_id = NULL WHERE id = ?1 AND parent_id IN (SELECT id FROM notes WHERE deleted_at IS NOT NULL)",
                    [note_id],
                )?;
            }
        }
        transaction.commit()?;
        Ok(())
    }

    /// Puts a note inside another (`Some(parent)`) or at the top level (`None`). Not inside itself or one of its own
    /// notes, and not inside a deleted note.
    pub fn move_note(&mut self, note_id: i64, parent: Option<i64>) -> Result<()> {
        self.move_notes(&[note_id], parent)
    }

    /// Moves the requested notes together, leaving their original placement if any move fails.
    pub fn move_notes(&mut self, note_ids: &[i64], parent: Option<i64>) -> Result<()> {
        let transaction = self.db.transaction()?;
        if let Some(parent) = parent {
            let target: Option<Option<i64>> = transaction
                .query_row("SELECT deleted_at FROM notes WHERE id = ?1", [parent], |row| row.get(0))
                .optional()?;
            match target {
                None => bail!("target note does not exist"),
                Some(Some(_)) => bail!("target note is deleted"),
                Some(None) => {}
            }
            for note_id in note_ids {
                let inside: bool = transaction.query_row(
                    "WITH RECURSIVE tree(id) AS (SELECT ?1 UNION SELECT n.id FROM notes n JOIN tree ON n.parent_id = tree.id)
                     SELECT EXISTS(SELECT 1 FROM tree WHERE id = ?2)",
                    params![note_id, parent],
                    |row| row.get(0),
                )?;
                if inside {
                    bail!("a note can't go inside itself");
                }
            }
        }
        for note_id in note_ids {
            if transaction.execute("UPDATE notes SET parent_id = ?2 WHERE id = ?1", params![note_id, parent])? == 0 {
                bail!("note does not exist");
            }
        }
        transaction.commit()?;
        Ok(())
    }

    /// Deletes a note, the notes inside it, their pages and blocks, and their PDF and image files, for good.
    pub fn delete_note(&mut self, note_id: i64) -> Result<()> {
        let assets: Vec<String> = self.db
            .prepare(
                "WITH RECURSIVE tree(id) AS (SELECT ?1 UNION SELECT n.id FROM notes n JOIN tree ON n.parent_id = tree.id)
                 SELECT a.path FROM page_assets a JOIN pages p ON p.id = a.page_id WHERE p.note_id IN tree",
            )?
            .query_map([note_id], |row| row.get(0))?
            .collect::<rusqlite::Result<_>>()?;
        // Checked before anything is deleted: a path outside the asset folder is never removed.
        for path in &assets {
            self.trusted_asset_path(path)?;
        }
        // Pages, blocks, asset rows and nested notes go by ON DELETE CASCADE.
        if self.db.execute("DELETE FROM notes WHERE id = ?1", [note_id])? == 0 {
            bail!("note does not exist");
        }
        for path in assets {
            self.remove_unused_asset(&path); // other notes may share a PDF
        }
        Ok(())
    }

    pub fn mark_page_deleted(&mut self, note_id: i64, page_id: i64, at: Option<i64>) -> Result<()> {
        self.set_page_time(note_id, page_id, "deleted_at", at)
    }

    /// Sets when a page counts as added, for pages added while a recording is replayed at an earlier moment.
    pub fn mark_page_created(&mut self, note_id: i64, page_id: i64, at: i64) -> Result<()> {
        self.set_page_time(note_id, page_id, "created_at", Some(at))
    }

    fn set_page_time(&mut self, note_id: i64, page_id: i64, column: &str, at: Option<i64>) -> Result<()> {
        // `column` is one of the two literals above, never input.
        let changed = self.db.execute(
            &format!("UPDATE pages SET {column} = ?3 WHERE note_id = ?1 AND id = ?2"),
            params![note_id, page_id, at],
        )?;
        if changed == 0 {
            bail!("page does not exist");
        }
        Ok(())
    }

    pub fn read_page(&self, note_id: i64, page_id: i64) -> Result<Option<Vec<u8>>> {
        let page = self.db.query_row(
            "SELECT p.content, a.path FROM pages p LEFT JOIN page_assets a ON a.page_id = p.id WHERE p.note_id = ?1 AND p.id = ?2",
            params![note_id, page_id],
            |row| Ok((row.get::<_, Vec<u8>>(0)?, row.get::<_, Option<String>>(1)?)),
        ).optional()?;
        match page {
            Some((_content, Some(path))) => Ok(Some(fs::read(self.trusted_asset_path(&path)?)?)),
            Some((content, None)) => Ok(Some(content)),
            None => Ok(None),
        }
    }

    pub fn copy_page(&self, note_id: i64, page_id: i64, destination: &Path) -> Result<()> {
        let page = self.db.query_row(
            "SELECT p.content, a.path FROM pages p LEFT JOIN page_assets a ON a.page_id = p.id WHERE p.note_id = ?1 AND p.id = ?2",
            params![note_id, page_id],
            |row| Ok((row.get::<_, Vec<u8>>(0)?, row.get::<_, Option<String>>(1)?)),
        ).optional()?.ok_or_else(|| anyhow::anyhow!("page does not exist"))?;
        if let Some(path) = page.1 {
            fs::copy(self.trusted_asset_path(&path)?, destination)?;
        } else {
            fs::write(destination, page.0)?;
        }
        Ok(())
    }

    fn trusted_asset_path(&self, stored: &str) -> Result<PathBuf> {
        let assets = fs::canonicalize(self.root.join("assets"))?;
        let candidate = fs::canonicalize(stored)?;
        if !candidate.starts_with(&assets) {
            bail!("asset path escapes the private asset directory");
        }
        Ok(candidate)
    }

    pub fn update_page(&mut self, note_id: i64, page_id: i64, content: &[u8]) -> Result<()> {
        if content.len() > MAX_PAGE_BYTES {
            bail!("page exceeds 2 MiB limit");
        }
        let updated = self.db.execute(
            "UPDATE pages SET content = ?1 WHERE note_id = ?2 AND id = ?3",
            params![content, note_id, page_id],
        )?;
        if updated == 0 {
            bail!("page does not exist");
        }
        Ok(())
    }

    pub fn delete_page(&mut self, note_id: i64, page_id: i64) -> Result<()> {
        let asset = self.db.query_row(
            "SELECT a.path FROM pages p LEFT JOIN page_assets a ON a.page_id = p.id WHERE p.note_id = ?1 AND p.id = ?2",
            params![note_id, page_id],
            |row| row.get::<_, Option<String>>(0),
        ).optional()?.flatten();
        if let Some(path) = asset.as_deref() {
            let _ = self.trusted_asset_path(path)?;
        }
        let _position: i64 = self.db.query_row(
            "SELECT position FROM pages WHERE note_id = ?1 AND id = ?2",
            params![note_id, page_id],
            |row| row.get(0),
        ).optional()?.ok_or_else(|| anyhow::anyhow!("page does not exist"))?;
        let transaction = self.db.transaction()?;
        let deleted = transaction.execute("DELETE FROM pages WHERE note_id = ?1 AND id = ?2", params![note_id, page_id])?;
        if deleted == 0 {
            bail!("page does not exist");
        }
        transaction.execute("UPDATE pages SET position = -1 - position WHERE note_id = ?1", [note_id])?;
        let ids: Vec<i64> = transaction.prepare("SELECT id FROM pages WHERE note_id = ?1 ORDER BY position DESC")?
            .query_map([note_id], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?;
        for (position, id) in ids.iter().enumerate() {
            transaction.execute("UPDATE pages SET position = ?2 WHERE id = ?1", params![id, position as i64])?;
        }
        transaction.execute("UPDATE notes SET page_count = page_count - 1 WHERE id = ?1 AND page_count > 0", [note_id])?;
        transaction.commit()?;
        if let Some(path) = asset {
            self.remove_unused_asset(&path); // other pages may share the PDF
        }
        Ok(())
    }

    /// Moves a page to a zero-based position; the destination may be another note.
    pub fn move_page(&mut self, note_id: i64, page_id: i64, to_note: i64, to_position: i64) -> Result<()> {
        let transaction = self.db.transaction()?;
        let from: i64 = transaction.query_row("SELECT position FROM pages WHERE note_id = ?1 AND id = ?2", params![note_id, page_id], |r| r.get(0))
            .optional()?.ok_or_else(|| anyhow::anyhow!("page does not exist"))?;
        let target_count: i64 = transaction.query_row("SELECT page_count FROM notes WHERE id = ?1 AND deleted_at IS NULL", [to_note], |r| r.get(0))
            .optional()?.ok_or_else(|| anyhow::anyhow!("target note does not exist"))?;
        let limit = if note_id == to_note { target_count - 1 } else { target_count };
        if !(0..=limit).contains(&to_position) { bail!("target position is out of range"); }
        if note_id == to_note && from == to_position { return Ok(()); }
        let mut source: Vec<i64> = transaction.prepare("SELECT id FROM pages WHERE note_id = ?1 ORDER BY position")?
            .query_map([note_id], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?;
        source.remove(from as usize);
        let mut target = if note_id == to_note { Vec::new() } else {
            transaction.prepare("SELECT id FROM pages WHERE note_id = ?1 ORDER BY position")?
                .query_map([to_note], |r| r.get(0))?.collect::<rusqlite::Result<Vec<_>>>()?
        };
        if note_id == to_note { source.insert(to_position as usize, page_id); }
        else { target.insert(to_position as usize, page_id); }
        transaction.execute("UPDATE pages SET position = -1 - position WHERE note_id = ?1", [note_id])?;
        if note_id != to_note {
            transaction.execute("UPDATE pages SET position = -1 - position WHERE note_id = ?1", [to_note])?;
            transaction.execute("UPDATE pages SET note_id = ?2, position = ?3 WHERE id = ?1", params![page_id, to_note, -1-target_count])?;
            transaction.execute("UPDATE notes SET page_count = page_count - 1 WHERE id = ?1", [note_id])?;
            transaction.execute("UPDATE notes SET page_count = page_count + 1 WHERE id = ?1", [to_note])?;
        }
        for (position, id) in source.iter().enumerate() {
            transaction.execute("UPDATE pages SET position = ?2 WHERE id = ?1", params![id, position as i64])?;
        }
        for (position, id) in target.iter().enumerate() {
            transaction.execute("UPDATE pages SET position = ?2 WHERE id = ?1", params![id, position as i64])?;
        }
        transaction.commit()?;
        Ok(())
    }

    pub fn rotate_page(&mut self, note_id: i64, page_id: i64) -> Result<i64> {
        let mime: Option<String> = self.db.query_row(
            "SELECT a.mime_type FROM pages p JOIN page_assets a ON a.page_id = p.id WHERE p.note_id = ?1 AND p.id = ?2",
            params![note_id, page_id], |r| r.get(0)).optional()?.flatten();
        if !matches!(mime.as_deref(), Some("application/pdf" | "image/png" | "image/jpeg")) {
            bail!("only PDF and image pages can be rotated");
        }
        for block in self.dump_blocks(page_id)? {
            if block.kind != "ink" { continue; }
            let body = base64::Engine::decode(&base64::engine::general_purpose::STANDARD, block.content)?;
            let ink: serde_json::Value = serde_json::from_slice(&body)?;
            if ink["strokes"].as_array().is_some_and(|strokes| strokes.iter().any(|s| s.get("erasedAt").is_none_or(serde_json::Value::is_null))) {
                bail!("remove active handwriting before rotating this page");
            }
        }
        self.db.execute("UPDATE pages SET rotation = (rotation + 90) % 360 WHERE id = ?1", [page_id])?;
        Ok(self.db.query_row("SELECT rotation FROM pages WHERE id = ?1", [page_id], |r| r.get(0))?)
    }

    pub fn backup_to(&self, destination: &Path) -> Result<()> {
        if destination.exists() {
            bail!("backup destination already exists; choose a new folder");
        }
        let stamp = SystemTime::now().duration_since(UNIX_EPOCH)?.as_nanos();
        let staging = destination.with_file_name(format!(
            ".{}-partial-{}-{}",
            destination.file_name().and_then(|name| name.to_str()).unwrap_or("backup"),
            std::process::id(),
            stamp,
        ));
        crate::private_dir(&staging)?;
        let result = (|| -> Result<()> {
            self.db.execute_batch("PRAGMA wal_checkpoint(PASSIVE)")?;
            for suffix in ["", "-wal", "-shm"] {
                let source = self.root.join(format!("notes.sqlite{suffix}"));
                if source.exists() {
                    let target = staging.join(format!("notes.sqlite{suffix}"));
                    fs::copy(source, &target)?;
                    secure_file(&target)?;
                }
            }
            let target_assets = staging.join("assets");
            crate::private_dir(&target_assets)?;
            for entry in fs::read_dir(self.root.join("assets"))? {
                let entry = entry?;
                if entry.file_type()?.is_file() {
                    let target = target_assets.join(entry.file_name());
                    fs::copy(entry.path(), &target)?;
                    secure_file(&target)?;
                }
            }
            Ok(())
        })();
        if let Err(error) = result {
            let _ = fs::remove_dir_all(&staging);
            return Err(error);
        }
        fs::rename(staging, destination)?;
        Ok(())
    }

    pub fn append_block(&mut self, page_id: i64, kind: &str, content: &[u8]) -> Result<i64> {
        if kind.trim().is_empty() || kind.chars().count() > 40 {
            bail!("block kind must be 1–40 characters");
        }
        if content.len() > MAX_PAGE_BYTES {
            bail!("block exceeds 2 MiB limit");
        }
        let transaction = self.db.transaction()?;
        let exists: bool = transaction.query_row(
            "SELECT EXISTS(SELECT 1 FROM pages WHERE id = ?1)",
            [page_id],
            |row| row.get(0),
        )?;
        if !exists {
            bail!("page does not exist");
        }
        let position: i64 = transaction.query_row(
            "SELECT COALESCE(MAX(position), -1) + 1 FROM blocks WHERE page_id = ?1",
            [page_id],
            |row| row.get(0),
        )?;
        transaction.execute(
            "INSERT INTO blocks(page_id, position, kind, content) VALUES (?1, ?2, ?3, ?4)",
            params![page_id, position, kind, content],
        )?;
        let id = transaction.last_insert_rowid();
        transaction.commit()?;
        Ok(id)
    }

    pub fn list_blocks(&self, page_id: i64) -> Result<Vec<BlockInfo>> {
        let mut statement = self.db.prepare(
            "SELECT id, page_id, position, kind, length(content) FROM blocks WHERE page_id = ?1 ORDER BY position",
        )?;
        let blocks = statement
            .query_map([page_id], |row| {
                Ok(BlockInfo {
                    id: row.get(0)?,
                    page_id: row.get(1)?,
                    position: row.get(2)?,
                    kind: row.get(3)?,
                    byte_len: row.get(4)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(blocks)
    }

    pub fn read_block(&self, page_id: i64, block_id: i64) -> Result<Option<Vec<u8>>> {
        Ok(self.db.query_row(
            "SELECT content FROM blocks WHERE page_id = ?1 AND id = ?2",
            params![page_id, block_id],
            |row| row.get(0),
        ).optional()?)
    }

    pub fn update_block(&mut self, page_id: i64, block_id: i64, content: &[u8]) -> Result<()> {
        if content.len() > MAX_PAGE_BYTES {
            bail!("block exceeds 2 MiB limit");
        }
        let updated = self.db.execute(
            "UPDATE blocks SET content = ?1 WHERE page_id = ?2 AND id = ?3",
            params![content, page_id, block_id],
        )?;
        if updated == 0 {
            bail!("block does not exist");
        }
        Ok(())
    }

    /// Reads every block of a page in one call, for pages the app shows.
    pub fn dump_blocks(&self, page_id: i64) -> Result<Vec<BlockBody>> {
        let mut statement = self.db.prepare("SELECT id, kind, content FROM blocks WHERE page_id = ?1 ORDER BY position")?;
        let blocks = statement
            .query_map([page_id], |row| {
                Ok(BlockBody {
                    id: row.get(0)?,
                    kind: row.get(1)?,
                    content: base64::Engine::encode(&base64::engine::general_purpose::STANDARD, row.get::<_, Vec<u8>>(2)?),
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(blocks)
    }

    /// Makes the page's blocks exactly `blocks`, in that order, in one transaction: updates listed ids, inserts
    /// new ones, deletes the rest. Returns the id of each block in order.
    pub fn sync_blocks(&mut self, page_id: i64, blocks: &[BlockWrite]) -> Result<Vec<i64>> {
        if blocks.len() > 10_000 {
            bail!("too many blocks on one page");
        }
        for block in blocks {
            if block.kind.trim().is_empty() || block.kind.chars().count() > 40 {
                bail!("block kind must be 1–40 characters");
            }
            if block.content.len() > MAX_PAGE_BYTES {
                bail!("block exceeds 2 MiB limit");
            }
        }
        let transaction = self.db.transaction()?;
        let exists: bool = transaction.query_row("SELECT EXISTS(SELECT 1 FROM pages WHERE id = ?1)", [page_id], |row| row.get(0))?;
        if !exists {
            bail!("page does not exist");
        }
        let kept: Vec<i64> = blocks.iter().filter_map(|block| block.id).collect();
        // A page's recognized text is written on its own (`set_page_text`), possibly while the page is open in an
        // editor that loaded before it existed; that editor's next sync must not delete it.
        transaction.execute(
            &format!("DELETE FROM blocks WHERE page_id = ?1 AND kind <> 'pagetext' AND id NOT IN ({})",
                     kept.iter().map(i64::to_string).collect::<Vec<_>>().join(",")),
            [page_id],
        )?;
        // Move survivors out of the way so the new order cannot collide with UNIQUE(page_id, position).
        transaction.execute("UPDATE blocks SET position = -1 - position WHERE page_id = ?1", [page_id])?;
        let mut ids = Vec::with_capacity(blocks.len());
        for (position, block) in blocks.iter().enumerate() {
            match block.id {
                Some(id) => {
                    let updated = transaction.execute(
                        "UPDATE blocks SET position = ?1, kind = ?2, content = ?3 WHERE page_id = ?4 AND id = ?5",
                        params![position as i64, block.kind, block.content.as_bytes(), page_id, id],
                    )?;
                    if updated == 0 {
                        bail!("block {id} is not on this page");
                    }
                    ids.push(id);
                }
                None => {
                    transaction.execute(
                        "INSERT INTO blocks(page_id, position, kind, content) VALUES (?1, ?2, ?3, ?4)",
                        params![page_id, position as i64, block.kind, block.content.as_bytes()],
                    )?;
                    ids.push(transaction.last_insert_rowid());
                }
            }
        }
        // Rows kept without being listed go after the listed ones.
        transaction.execute(
            "UPDATE blocks SET position = ?2 + (SELECT COUNT(*) FROM blocks o WHERE o.page_id = blocks.page_id AND o.position < 0 AND o.id < blocks.id)
             WHERE page_id = ?1 AND position < 0",
            params![page_id, blocks.len() as i64],
        )?;
        transaction.commit()?;
        Ok(ids)
    }

    /// Stores the text recognized on a PDF or image page as its `pagetext` row, leaving every other row alone.
    pub fn set_page_text(&mut self, page_id: i64, text: &str) -> Result<()> {
        if text.len() > MAX_PAGE_BYTES {
            bail!("page text exceeds 2 MiB limit");
        }
        let transaction = self.db.transaction()?;
        let exists: bool = transaction.query_row("SELECT EXISTS(SELECT 1 FROM pages WHERE id = ?1)", [page_id], |row| row.get(0))?;
        if !exists {
            bail!("page does not exist");
        }
        let updated = transaction.execute(
            "UPDATE blocks SET content = ?2 WHERE page_id = ?1 AND kind = 'pagetext'",
            params![page_id, text.as_bytes()],
        )?;
        if updated == 0 {
            transaction.execute(
                "INSERT INTO blocks(page_id, position, kind, content)
                 VALUES (?1, (SELECT COALESCE(MAX(position), -1) + 1 FROM blocks WHERE page_id = ?1), 'pagetext', ?2)",
                params![page_id, text.as_bytes()],
            )?;
        }
        transaction.commit()?;
        Ok(())
    }

    /// Notes with a page whose text matches: a block's or table cell's text (deleted ones left out) or a PDF/image page's
    /// recognized text. Deleted pages are left out. Case is ignored for ASCII only, as SQLite's LIKE does.
    /// Pages whose text matches, as (note, page), each note's pages in order.
    pub fn search_text(&self, query: &str) -> Result<Vec<(i64, i64)>> {
        let pattern = format!("%{}%", query.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_"));
        let mut statement = self.db.prepare(
            "SELECT DISTINCT p.note_id, p.id, p.position FROM blocks b JOIN pages p ON p.id = b.page_id
             WHERE p.deleted_at IS NULL AND (
                (b.kind = 'pagetext' AND CAST(b.content AS TEXT) LIKE ?1 ESCAPE '\\')
                OR (b.kind <> 'ink' AND json_valid(CAST(b.content AS TEXT))
                    AND json_extract(CAST(b.content AS TEXT), '$.deletedAt') IS NULL
                    -- The block's text or a table cell's, unless that cell was deleted.
                    AND EXISTS (SELECT 1 FROM json_tree(CAST(b.content AS TEXT)) t
                        WHERE t.key = 'text' AND t.value LIKE ?1 ESCAPE '\\'
                        AND NOT EXISTS (SELECT 1 FROM json_tree(CAST(b.content AS TEXT)) d
                            WHERE d.parent = t.parent AND d.key = 'deletedAt' AND d.type <> 'null'))))
             ORDER BY p.note_id, p.position",
        )?;
        let hits = statement.query_map([pattern], |row| Ok((row.get(0)?, row.get(1)?)))?.collect::<rusqlite::Result<Vec<(i64, i64)>>>()?;
        Ok(hits)
    }

    /// Export only metadata for another local component. Page bodies never enter this payload.
    pub fn manifest(&self) -> Result<NoteManifest> {
        let notes = self.list_notes()?;
        let mut entries = Vec::with_capacity(notes.len());
        for note in notes {
            entries.push(NoteManifestEntry {
                pages: self.list_pages(note.id)?,
                id: note.id,
                title: note.title,
                page_count: note.page_count,
            });
        }
        Ok(NoteManifest { schema_version: 1, notes: entries })
    }
}

fn secure_file(path: &Path) -> Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn large_note_lists_metadata_without_loading_pages() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let id = store.create_note("강의 필기").unwrap();
        let first = store.append_page(id, b"first").unwrap();
        for _ in 1..1000 {
            store.append_page(id, &[7; 1024]).unwrap();
        }
        assert_eq!(store.list_notes().unwrap()[0].page_count, 1000);
        let pages = store.list_pages(id).unwrap();
        assert_eq!(pages.len(), 1000);
        assert_eq!(pages[0].byte_len, 5);
        assert_eq!(store.read_page(id, first).unwrap(), Some(b"first".to_vec()));
        assert!(store.read_page(id, pages[1].id).unwrap().is_some());
    }

    #[test]
    fn failed_page_append_keeps_note_unchanged() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let id = store.create_note("test").unwrap();
        assert!(store.append_page(id + 1, b"bad").is_err());
        assert!(store.append_page(id, &vec![0; MAX_PAGE_BYTES + 1]).is_err());
        assert_eq!(store.list_notes().unwrap()[0].page_count, 0);
    }

    #[test]
    fn failed_external_append_removes_staged_asset() {
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("staged.pdf");
        fs::write(&source, b"staged asset").unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let note = store.create_note("test").unwrap();
        assert!(store.append_file(note + 1, &source, Some("application/pdf")).is_err());
        assert_eq!(fs::read_dir(dir.path().join("assets")).unwrap().count(), 0);
        assert_eq!(store.list_notes().unwrap()[0].page_count, 0);
    }

    #[test]
    fn manifest_contains_metadata_but_not_page_bodies() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let id = store.create_note("강의 필기").unwrap();
        store.append_page(id, b"secret page body").unwrap();
        let manifest = store.manifest().unwrap();
        assert_eq!(manifest.schema_version, 1);
        assert_eq!(manifest.notes[0].pages[0].byte_len, 16);
        assert!(!serde_json::to_string(&manifest).unwrap().contains("secret page body"));
    }

    #[test]
    fn page_update_is_bounded_and_scoped_to_note() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let first_note = store.create_note("first").unwrap();
        let second_note = store.create_note("second").unwrap();
        let page = store.append_page(first_note, b"old").unwrap();
        assert!(store.update_page(second_note, page, b"wrong").is_err());
        store.update_page(first_note, page, b"new").unwrap();
        assert_eq!(store.read_page(first_note, page).unwrap(), Some(b"new".to_vec()));
    }

    #[test]
    fn large_files_are_external_and_read_on_demand() {
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("lecture.pdf");
        fs::write(&source, vec![9u8; MAX_PAGE_BYTES + 1]).unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let note = store.create_note("자료").unwrap();
        let page = store.append_file(note, &source, Some("application/pdf")).unwrap();
        let info = store.list_pages(note).unwrap().pop().unwrap();
        assert_eq!(info.storage_kind, "external");
        assert_eq!(info.mime_type.as_deref(), Some("application/pdf"));
        assert_eq!(info.byte_len, (MAX_PAGE_BYTES + 1) as i64);
        assert_eq!(store.read_page(note, page).unwrap().unwrap().len(), MAX_PAGE_BYTES + 1);
        let copied = dir.path().join("copied.pdf");
        store.copy_page(note, page, &copied).unwrap();
        assert_eq!(fs::metadata(copied).unwrap().len(), (MAX_PAGE_BYTES + 1) as u64);
    }

    #[test]
    fn blocks_are_ordered_and_bodies_are_loaded_only_by_id() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let note = store.create_note("블록 문서").unwrap();
        let page = store.append_page(note, b"page").unwrap();
        let heading = store.append_block(page, "heading", "자료구조".as_bytes()).unwrap();
        let embed = store.append_block(page, "embed", b"https://example.com").unwrap();
        let blocks = store.list_blocks(page).unwrap();
        assert_eq!(blocks.iter().map(|block| block.kind.as_str()).collect::<Vec<_>>(), vec!["heading", "embed"]);
        assert_eq!(store.read_block(page, heading).unwrap(), Some("자료구조".as_bytes().to_vec()));
        assert_eq!(store.read_block(page, embed).unwrap(), Some(b"https://example.com".to_vec()));
        assert!(store.read_block(page, embed + 99).unwrap().is_none());
        store.update_block(page, heading, "자료구조 개정".as_bytes()).unwrap();
        assert_eq!(store.read_block(page, heading).unwrap(), Some("자료구조 개정".as_bytes().to_vec()));
    }

    #[test]
    fn block_sync_updates_inserts_deletes_and_reorders_in_one_step() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let note = store.create_note("sync").unwrap();
        let page = store.append_page(note, b"page").unwrap();
        let a = store.append_block(page, "paragraph", b"a").unwrap();
        let b = store.append_block(page, "paragraph", b"b").unwrap();
        let write = |id: Option<i64>, kind: &str, content: &str| BlockWrite { id, kind: kind.into(), content: content.into() };
        let ids = store
            .sync_blocks(page, &[write(Some(b), "heading1", "B"), write(None, "ink", "{}"), write(Some(a), "paragraph", "a2")])
            .unwrap();
        assert_eq!(ids[0], b);
        assert_eq!(ids[2], a);
        let dumped = store.dump_blocks(page).unwrap();
        assert_eq!(dumped.iter().map(|x| x.kind.as_str()).collect::<Vec<_>>(), vec!["heading1", "ink", "paragraph"]);
        assert_eq!(store.read_block(page, a).unwrap(), Some(b"a2".to_vec()));
        store.sync_blocks(page, &[write(Some(a), "paragraph", "only")]).unwrap();
        assert_eq!(store.list_blocks(page).unwrap().len(), 1);
        // A block from another page is refused and nothing changes.
        let other = store.append_page(note, b"other").unwrap();
        let foreign = store.append_block(other, "paragraph", b"x").unwrap();
        assert!(store.sync_blocks(page, &[write(Some(foreign), "paragraph", "steal")]).is_err());
        assert_eq!(store.read_block(page, a).unwrap(), Some(b"only".to_vec()));
    }

    #[test]
    fn search_finds_block_and_recognized_page_text() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let note = store.create_note("n").unwrap();
        let page = store.append_page(note, b"x").unwrap();
        let other = store.create_note("m").unwrap();
        let scanned = store.append_page(other, b"y").unwrap();
        let write = |kind: &str, content: &str| BlockWrite { id: None, kind: kind.into(), content: content.into() };
        store.sync_blocks(page, &[write("paragraph", r#"{"text":"운영체제 100% 정리"}"#),
                                  write("paragraph", r#"{"text":"지운 블록","deletedAt":1}"#)]).unwrap();
        store.sync_blocks(scanned, &[write("pagetext", "Scheduling 운영체제")]).unwrap();
        let table = store.append_page(note, b"z").unwrap();
        store.sync_blocks(table, &[write("table", r#"{"text":"","cells":[[{"text":"교착상태"},{"text":"삭제된 칸","deletedAt":1}]]}"#)]).unwrap();
        assert_eq!(store.search_text("교착").unwrap(), vec![(note, table)]);
        assert_eq!(store.search_text("삭제된").unwrap(), Vec::<(i64, i64)>::new());
        assert_eq!(store.search_text("운영체제").unwrap(), vec![(note, page), (other, scanned)]);
        assert_eq!(store.search_text("100%").unwrap(), vec![(note, page)]);
        assert_eq!(store.search_text("0_").unwrap(), Vec::<(i64, i64)>::new());
        assert_eq!(store.search_text("scheduling").unwrap(), vec![(other, scanned)]);
        assert_eq!(store.search_text("지운").unwrap(), Vec::<(i64, i64)>::new());
        assert_eq!(store.search_text("text").unwrap(), Vec::<(i64, i64)>::new());
        store.mark_page_deleted(other, scanned, Some(1)).unwrap();
        assert_eq!(store.search_text("운영체제").unwrap(), vec![(note, page)]);
        // Every matching page of a note, in page order.
        store.sync_blocks(table, &[write("paragraph", r#"{"text":"운영체제 2"}"#)]).unwrap();
        assert_eq!(store.search_text("운영체제").unwrap(), vec![(note, page), (note, table)]);
    }

    #[test]
    fn page_text_survives_a_sync_that_does_not_list_it() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let note = store.create_note("n").unwrap();
        let page = store.append_page(note, b"x").unwrap();
        let write = |id: Option<i64>, content: &str| BlockWrite { id, kind: "paragraph".into(), content: content.into() };
        let ids = store.sync_blocks(page, &[write(None, "a"), write(None, "b")]).unwrap();
        store.set_page_text(page, "recognized").unwrap();
        store.set_page_text(page, "recognized again").unwrap();
        // An editor that loaded before the text existed saves, dropping "b" and adding "c".
        store.sync_blocks(page, &[write(Some(ids[0]), "a"), write(None, "c")]).unwrap();
        let rows: Vec<(String, String)> = store.dump_blocks(page).unwrap().into_iter()
            .map(|row| (row.kind, String::from_utf8(base64::Engine::decode(&base64::engine::general_purpose::STANDARD, row.content).unwrap()).unwrap()))
            .collect();
        assert_eq!(rows, vec![("paragraph".into(), "a".into()), ("paragraph".into(), "c".into()), ("pagetext".into(), "recognized again".into())]);
        assert!(store.set_page_text(page + 100, "x").is_err());
    }

    #[test]
    fn notes_go_to_recently_deleted_and_come_back_or_go_for_good() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let parent = store.create_note("parent").unwrap();
        let child = store.create_child_note("child", Some(parent)).unwrap();
        let earlier = store.create_child_note("deleted before", Some(parent)).unwrap();
        let source = dir.path().join("slide.pdf");
        fs::write(&source, b"%PDF-1.4").unwrap();
        store.append_file(child, &source, Some("application/pdf")).unwrap();
        let deleted = |store: &NoteStore| store.list_notes().unwrap().into_iter().map(|n| (n.id, n.deleted_at)).collect::<Vec<_>>();
        store.mark_note_deleted(earlier, Some(1)).unwrap();
        store.mark_note_deleted(parent, Some(2)).unwrap();
        assert_eq!(deleted(&store), vec![(earlier, Some(1)), (child, Some(2)), (parent, Some(2))]);
        // Restoring the parent brings back what went with it, not the note deleted before.
        store.mark_note_deleted(parent, None).unwrap();
        assert_eq!(deleted(&store), vec![(earlier, Some(1)), (child, None), (parent, None)]);
        // A child restored from a deleted parent moves to the top level.
        store.mark_note_deleted(parent, Some(3)).unwrap();
        store.mark_note_deleted(child, None).unwrap();
        assert_eq!(store.list_notes().unwrap().iter().find(|n| n.id == child).unwrap().parent_id, None);
        let asset = fs::read_dir(dir.path().join("assets")).unwrap().count();
        assert_eq!(asset, 1);
        store.delete_note(child).unwrap();
        assert_eq!(fs::read_dir(dir.path().join("assets")).unwrap().count(), 0);
        store.delete_note(parent).unwrap();
        assert!(store.list_notes().unwrap().is_empty());
        assert!(store.delete_note(parent).is_err());
        assert!(store.mark_note_deleted(parent, None).is_err());
    }

    #[test]
    fn moving_selected_notes_is_atomic_and_keeps_their_children() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let a = store.create_note("A").unwrap();
        let b = store.create_note("B").unwrap();
        let child = store.create_child_note("Child", Some(b)).unwrap();
        let destination = store.create_note("Destination").unwrap();
        let parents = |store: &NoteStore| store.list_notes().unwrap().into_iter()
            .map(|note| (note.id, note.parent_id)).collect::<std::collections::HashMap<_, _>>();

        assert!(store.move_notes(&[a, b], Some(child)).is_err());
        assert!(store.move_notes(&[a, destination + 1], Some(destination)).is_err());
        assert_eq!(parents(&store)[&a], None);
        store.move_notes(&[a, b], Some(destination)).unwrap();
        let actual = parents(&store);
        assert_eq!(actual[&a], Some(destination));
        assert_eq!(actual[&b], Some(destination));
        assert_eq!(actual[&child], Some(b));
    }

    #[test]
    fn trashing_an_embedded_child_checks_ownership_and_keeps_its_link_restorable() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let repository = store.create_note("repository").unwrap();
        let elsewhere = store.create_note("elsewhere").unwrap();
        let child = store.create_child_note("embedded", Some(repository)).unwrap();
        let page = store.append_page(repository, b"repository page").unwrap();
        let link = format!(r#"{{"text":"","pageID":{child}}}"#);
        let block = store.append_block(page, "page", link.as_bytes()).unwrap();
        let child_page = store.append_page(child, b"child content").unwrap();
        let child_note = |store: &NoteStore| store.list_notes().unwrap().into_iter().find(|note| note.id == child).unwrap();

        store.move_note(child, Some(elsewhere)).unwrap();
        assert!(store.trash_child_note(child, 1, repository).is_err());
        assert_eq!(child_note(&store).deleted_at, None);

        store.move_note(child, Some(repository)).unwrap();
        store.trash_child_note(child, 2, repository).unwrap();
        assert_eq!(child_note(&store).deleted_at, Some(2));
        assert!(store.trash_child_note(child, 3, repository).is_err());

        store.mark_note_deleted(child, None).unwrap();
        assert_eq!(child_note(&store).parent_id, Some(repository));
        assert_eq!(child_note(&store).deleted_at, None);
        assert_eq!(store.list_pages(child).unwrap()[0].id, child_page);
        assert_eq!(store.read_block(page, block).unwrap().unwrap(), link.as_bytes());
    }

    #[test]
    fn pdf_pages_share_one_file_until_the_last_is_gone() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let note = store.create_note("n").unwrap();
        let other = store.create_note("m").unwrap();
        let source = dir.path().join("slides.pdf");
        fs::write(&source, b"%PDF-1.4 three pages").unwrap();
        let pages = store.append_pdf(note, &source, 0, 3).unwrap();
        let again = store.append_pdf(note, &source, 1, 1).unwrap();
        let elsewhere = store.append_pdf(other, &source, 2, 1).unwrap();
        let files = || fs::read_dir(dir.path().join("assets")).unwrap().count();
        assert_eq!(files(), 1);
        let listed = store.list_pages(note).unwrap();
        assert_eq!(listed.iter().map(|p| p.pdf_page).collect::<Vec<_>>(), vec![Some(0), Some(1), Some(2), Some(1)]);
        assert!(listed.iter().all(|p| p.asset == listed[0].asset && p.storage_kind == "external"));
        let copy = dir.path().join("copy.pdf");
        store.copy_page(note, again[0], &copy).unwrap();
        assert_eq!(fs::read(&copy).unwrap(), b"%PDF-1.4 three pages");
        for page in pages.iter().chain(&again) {
            store.delete_page(note, *page).unwrap();
        }
        assert_eq!(files(), 1, "the other note still uses it");
        store.delete_note(other).unwrap();
        assert_eq!(files(), 0);
        assert_eq!(elsewhere.len(), 1);
        assert!(store.append_pdf(note, &source, 0, 0).is_err());
        assert!(store.append_pdf(note + 100, &source, 0, 1).is_err());
        assert_eq!(files(), 0, "a failed append leaves no file behind");
    }

    #[test]
    fn notes_move_anywhere_but_inside_themselves() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let a = store.create_note("a").unwrap();
        let b = store.create_child_note("b", Some(a)).unwrap();
        let c = store.create_note("c").unwrap();
        let parent = |store: &NoteStore, id: i64| store.list_notes().unwrap().into_iter().find(|n| n.id == id).unwrap().parent_id;
        store.move_note(c, Some(b)).unwrap();
        assert_eq!(parent(&store, c), Some(b));
        assert!(store.move_note(a, Some(c)).is_err(), "c is inside a");
        assert!(store.move_note(a, Some(a)).is_err());
        store.move_note(b, None).unwrap();
        assert_eq!(parent(&store, b), None);
        store.mark_note_deleted(a, Some(1)).unwrap();
        assert!(store.move_note(c, Some(a)).is_err(), "a is deleted");
        assert!(store.move_note(c, Some(999)).is_err());
        assert!(store.move_note(999, None).is_err());
    }

    #[test]
    fn pages_marked_deleted_keep_their_content() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let note = store.create_note("n").unwrap();
        let page = store.append_page(note, b"kept").unwrap();
        store.mark_page_deleted(note, page, Some(1_764_800_000_000)).unwrap();
        assert_eq!(store.list_pages(note).unwrap()[0].deleted_at, Some(1_764_800_000_000));
        assert_eq!(store.read_page(note, page).unwrap().as_deref(), Some(&b"kept"[..]));
        store.mark_page_deleted(note, page, None).unwrap();
        assert_eq!(store.list_pages(note).unwrap()[0].deleted_at, None);
        let added = store.list_pages(note).unwrap()[0].created_at.unwrap();
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_millis() as i64;
        assert!((now - added).abs() < 60_000);
        store.mark_page_created(note, page, 5).unwrap();
        assert_eq!(store.list_pages(note).unwrap()[0].created_at, Some(5));
        assert!(store.mark_page_deleted(note + 1, page, None).is_err());
    }

    #[test]
    fn notes_nest_under_existing_parents_only() {
        let dir = tempfile::tempdir().unwrap();
        let store = NoteStore::open(dir.path()).unwrap();
        let parent = store.create_note("parent").unwrap();
        store.create_child_note("child", Some(parent)).unwrap();
        assert_eq!(store.list_notes().unwrap()[0].parent_id, Some(parent));
        assert!(store.create_child_note("orphan", Some(parent + 100)).is_err());
    }

    #[test]
    fn note_title_can_be_renamed_with_the_same_validation() {
        let dir = tempfile::tempdir().unwrap();
        let store = NoteStore::open(dir.path()).unwrap();
        let id = store.create_note("초안").unwrap();
        store.rename_note(id, "자료구조 강의").unwrap();
        assert_eq!(store.list_notes().unwrap()[0].title, "자료구조 강의");
        assert!(store.rename_note(id, "").is_err());
    }

    #[cfg(unix)]
    #[test]
    fn database_and_assets_are_private_files() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("private.pdf");
        fs::write(&source, b"secret").unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let note = store.create_note("private").unwrap();
        store.append_file(note, &source, Some("application/pdf")).unwrap();
        let db_mode = fs::metadata(dir.path().join("notes.sqlite")).unwrap().permissions().mode();
        let asset = fs::read_dir(dir.path().join("assets")).unwrap().next().unwrap().unwrap().path();
        let asset_mode = fs::metadata(asset).unwrap().permissions().mode();
        assert_eq!(db_mode & 0o077, 0);
        assert_eq!(asset_mode & 0o077, 0);
    }

    #[test]
    fn asset_paths_cannot_escape_the_private_directory() {
        let dir = tempfile::tempdir().unwrap();
        let outside = dir.path().join("outside.txt");
        fs::write(&outside, b"must not be read").unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let note = store.create_note("safe").unwrap();
        let page = store.append_page(note, b"marker").unwrap();
        store.db.execute(
            "INSERT INTO page_assets(page_id, path, mime_type, byte_len) VALUES (?1, ?2, NULL, 14)",
            params![page, outside.to_string_lossy()],
        ).unwrap();
        assert!(store.read_page(note, page).is_err());
    }

    #[test]
    fn deleting_page_reindexes_remaining_pages_and_removes_asset() {
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("remove.pdf");
        fs::write(&source, b"remove me").unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let note = store.create_note("pages").unwrap();
        let first = store.append_page(note, b"first").unwrap();
        let removed = store.append_file(note, &source, Some("application/pdf")).unwrap();
        let third = store.append_page(note, b"third").unwrap();
        let asset_path = fs::read_dir(dir.path().join("assets")).unwrap().next().unwrap().unwrap().path();
        store.delete_page(note, removed).unwrap();
        let pages = store.list_pages(note).unwrap();
        assert_eq!(pages.len(), 2);
        assert_eq!(pages[0].id, first);
        assert_eq!(pages[0].position, 0);
        assert_eq!(pages[1].id, third);
        assert_eq!(pages[1].position, 1);
        assert!(!asset_path.exists());
        assert_eq!(store.list_notes().unwrap()[0].page_count, 2);
    }

    #[test]
    fn pages_reorder_move_and_rotate_without_losing_counts() {
        let dir = tempfile::tempdir().unwrap();
        let image = dir.path().join("page.png");
        fs::write(&image, vec![1; MAX_PAGE_BYTES + 1]).unwrap();
        let mut store = NoteStore::open(dir.path()).unwrap();
        let first = store.create_note("first").unwrap();
        let second = store.create_note("second").unwrap();
        let a = store.append_page(first, b"a").unwrap();
        let b = store.append_file(first, &image, Some("image/png")).unwrap();
        let c = store.append_page(first, b"c").unwrap();
        store.move_page(first, a, first, 2).unwrap();
        assert_eq!(store.list_pages(first).unwrap().iter().map(|p| p.id).collect::<Vec<_>>(), [b, c, a]);
        store.move_page(first, b, second, 0).unwrap();
        assert_eq!(store.list_pages(first).unwrap().iter().map(|p| p.id).collect::<Vec<_>>(), [c, a]);
        assert_eq!(store.list_pages(second).unwrap()[0].id, b);
        assert_eq!(store.list_notes().unwrap().iter().map(|n| n.page_count).collect::<Vec<_>>(), [1, 2]);
        assert_eq!(store.rotate_page(second, b).unwrap(), 90);
        assert_eq!(store.list_pages(second).unwrap()[0].rotation, 90);
        store.sync_blocks(b, &[BlockWrite { id: None, kind: "ink".into(), content: r#"{"strokes":[{"points":[{}]}]}"#.into() }]).unwrap();
        assert!(store.rotate_page(second, b).is_err());
        assert!(store.move_page(first, c, second, 3).is_err());
        assert_eq!(store.list_pages(first).unwrap().len(), 2);
    }

    #[test]
    fn backup_copies_database_and_assets_with_private_permissions() {
        let source_dir = tempfile::tempdir().unwrap();
        let backup_dir = tempfile::tempdir().unwrap().path().join("backup");
        let asset = source_dir.path().join("lecture.pdf");
        fs::write(&asset, b"backup me").unwrap();
        let mut store = NoteStore::open(&source_dir.path().join("notes")).unwrap();
        let note = store.create_note("backup").unwrap();
        store.append_file(note, &asset, Some("application/pdf")).unwrap();
        store.backup_to(&backup_dir).unwrap();
        assert!(backup_dir.join("notes.sqlite").exists());
        assert_eq!(fs::read_dir(backup_dir.join("assets")).unwrap().count(), 1);
    }

    #[test]
    fn backup_does_not_overwrite_an_existing_destination() {
        let source_dir = tempfile::tempdir().unwrap();
        let backup_dir = tempfile::tempdir().unwrap().path().join("backup");
        fs::create_dir_all(&backup_dir).unwrap();
        fs::write(backup_dir.join("keep.txt"), b"keep").unwrap();
        let store = NoteStore::open(&source_dir.path().join("notes")).unwrap();
        store.create_note("backup").unwrap();
        assert!(store.backup_to(&backup_dir).is_err());
        assert_eq!(fs::read(backup_dir.join("keep.txt")).unwrap(), b"keep");
    }
}
