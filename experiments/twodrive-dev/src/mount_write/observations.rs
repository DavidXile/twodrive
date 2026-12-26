//! The first version of an editable file survives background refreshes and
//! dirty restarts. Only acknowledged local mutations may replace that version.
use super::Version;
use crate::{model::MetadataEntry, state::State};
use anyhow::ensure;
use rusqlite::{
    Connection, OpenFlags, OptionalExtension, Transaction, TransactionBehavior, params,
};
use sha2::{Digest, Sha256};
use std::{collections::HashMap, fs, io::ErrorKind, path::Path};

const DATABASE: &str = "observed.sqlite3";
const LEGACY: &str = "observed.json";
// A legacy writer removes this on a clean mount. On a dirty mount its
// HashMap<String, Version> decoder must reject the SQLite-only format.
const SQLITE_MARKER: &[u8] = br#"{"format":"twodrive-observed-sqlite-1"}"#;
const LIMIT: usize = 100_000;
const HAS_IMPORTS: &str =
    "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'legacy_imports'";

pub(super) struct Observations {
    db: Connection,
    committed: HashMap<String, Version>,
    // Keep exact first versions on an I/O error. A later lookup must retry
    // this batch before accepting any new observations or authorizing a write.
    pending: HashMap<String, Option<Version>>,
}

fn upsert<'a>(
    tx: &Transaction<'_>,
    versions: impl IntoIterator<Item = (&'a String, &'a Version)>,
) -> anyhow::Result<()> {
    let mut write = tx.prepare(
        "INSERT INTO versions(path, id, etag, directory) VALUES (?1, ?2, ?3, ?4)
         ON CONFLICT(path) DO UPDATE SET
           id = excluded.id, etag = excluded.etag, directory = excluded.directory",
    )?;
    for (path, v) in versions {
        write.execute(params![path, v.id, v.etag, v.directory])?;
    }
    Ok(())
}

fn read_private_file(path: &Path) -> anyhow::Result<Option<Vec<u8>>> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            ensure!(meta.is_file(), "挂载版本记录不是普通文件");
            Ok(Some(fs::read(path)?))
        }
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
    }
}

/// Import a legacy writer's last snapshot even if a previous installation
/// already created the database. Keep the exact input in the same private
/// recovery directory. A conflicting baseline cannot safely be guessed.
fn import_legacy(
    state: &State,
    tx: &Transaction<'_>,
    bytes: &[u8],
    tracked: bool,
) -> anyhow::Result<()> {
    let old: HashMap<String, Version> = serde_json::from_slice(bytes)?;
    let digest = format!("{:x}", Sha256::digest(bytes));
    // An untracked v1 database may already have imported this JSON and
    // deleted some of its rows. Never resurrect them or guess the order.
    let new_snapshot = tx.execute(
        "INSERT INTO legacy_imports(sha256) VALUES (?1) ON CONFLICT(sha256) DO NOTHING",
        [&digest],
    )? == 1;
    let mut check = tx
        .prepare("SELECT id = ?2 AND etag = ?3 AND directory = ?4 FROM versions WHERE path = ?1")?;
    for (path, v) in &old {
        let agrees: Option<bool> = check
            .query_row(params![path, v.id, v.etag, v.directory], |row| row.get(0))
            .optional()?;
        ensure!(
            agrees.unwrap_or(tracked && new_snapshot),
            "新旧挂载版本记录不一致，请先恢复未同步内容"
        );
    }
    if new_snapshot {
        upsert(tx, &old)?;
    }
    let archive = format!("observed-legacy-{digest}.json");
    if let Some(existing) = read_private_file(&state.dir.join(&archive))? {
        ensure!(existing == bytes, "旧挂载版本备份不一致");
    } else {
        state.write_bytes(&archive, bytes)?;
    }
    Ok(())
}

impl Observations {
    pub(super) fn open(state: &State) -> anyhow::Result<Self> {
        let path = state.dir.join(DATABASE);
        let mut db = Connection::open_with_flags(
            &path,
            OpenFlags::SQLITE_OPEN_READ_WRITE
                | OpenFlags::SQLITE_OPEN_CREATE
                | OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))?;
        }
        db.pragma_update(None, "synchronous", "FULL")?;
        let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let legacy = read_private_file(&state.dir.join(LEGACY))?;
        let marked = legacy.as_deref() == Some(SQLITE_MARKER);
        let version: i64 = tx.pragma_query_value(None, "user_version", |row| row.get(0))?;
        match version {
            0 => {
                ensure!(!marked, "缺少挂载版本数据库，请先恢复未同步内容");
                tx.execute_batch(
                    "CREATE TABLE versions(
                        path TEXT PRIMARY KEY, id TEXT NOT NULL, etag TEXT NOT NULL,
                        directory INTEGER NOT NULL CHECK(directory IN (0,1))
                     ) WITHOUT ROWID;",
                )?;
                tx.pragma_update(None, "user_version", 1)?;
            }
            1 => {}
            _ => anyhow::bail!("未知的挂载版本记录格式"),
        }
        let tracked = tx.prepare(HAS_IMPORTS)?.exists([])?;
        if !tracked {
            tx.execute_batch("CREATE TABLE legacy_imports(sha256 TEXT PRIMARY KEY) WITHOUT ROWID")?;
        }
        if let Some(bytes) = legacy.as_deref().filter(|_| !marked) {
            import_legacy(state, &tx, bytes, version == 0 || tracked)?;
        }
        tx.commit()?;
        // The run lock excludes another worker. Do not publish a writer until
        // the atomic marker succeeds. A crash in this gap replays identical
        // rows before any mutation, including before a delete or rename.
        if !marked {
            state.write_bytes(LEGACY, SQLITE_MARKER)?;
        }
        let committed = db
            .prepare("SELECT path, id, etag, directory FROM versions")?
            .query_map([], |row| {
                Ok((
                    row.get(0)?,
                    Version {
                        id: row.get(1)?,
                        etag: row.get(2)?,
                        directory: row.get(3)?,
                    },
                ))
            })?
            .collect::<rusqlite::Result<_>>()?;
        Ok(Self {
            db,
            committed,
            pending: HashMap::new(),
        })
    }

    pub(super) fn get(&mut self, path: &str) -> anyhow::Result<Option<Version>> {
        self.flush()?;
        Ok(self.committed.get(path).cloned())
    }

    pub(super) fn observe<'a>(
        &mut self,
        entries: impl IntoIterator<Item = &'a MetadataEntry>,
    ) -> anyhow::Result<()> {
        self.flush()?;
        for entry in entries {
            if entry.path != "/" && !self.committed.contains_key(&entry.path) {
                self.pending
                    .entry(entry.path.clone())
                    .or_insert_with(|| Some(Version::from(entry)));
                if self.committed.len() + self.pending.len() > LIMIT {
                    self.pending.clear();
                    anyhow::bail!("挂载版本记录超过预算");
                }
            }
        }
        self.flush()
    }

    pub(super) fn change(
        &mut self,
        changes: impl IntoIterator<Item = (String, Option<Version>)>,
    ) -> anyhow::Result<()> {
        self.pending.extend(changes);
        self.flush()
    }

    pub(super) fn rename(&mut self, from: &str, to: &str, next: Version) -> anyhow::Result<()> {
        self.flush()?;
        let prefix = format!("{from}/");
        for path in self.committed.keys() {
            if path == from || path.starts_with(&prefix) {
                self.pending.insert(path.clone(), None);
            }
        }
        self.change([(to.into(), Some(next))])
    }

    fn flush(&mut self) -> anyhow::Result<()> {
        if self.pending.is_empty() {
            return Ok(());
        }
        let tx = self.db.transaction()?;
        {
            let mut remove = tx.prepare("DELETE FROM versions WHERE path = ?1")?;
            for (path, version) in &self.pending {
                if version.is_none() {
                    remove.execute([path])?;
                }
            }
        }
        upsert(
            &tx,
            self.pending
                .iter()
                .filter_map(|(path, v)| v.as_ref().map(|v| (path, v))),
        )?;
        tx.commit()?;
        for (path, version) in std::mem::take(&mut self.pending) {
            match version {
                Some(v) => self.committed.insert(path, v),
                None => self.committed.remove(&path),
            };
        }
        Ok(())
    }

    #[cfg(test)]
    pub(super) fn changes(&self) -> u64 {
        self.db.total_changes()
    }
}

/// Called by the mount worker under its run lock, after the VFS cache was
/// checked for dirty files. Recovery payloads and Office jobs also need the
/// original versions even if the external cache is already clean.
pub fn reset_clean_observations(directory: &Path) -> anyhow::Result<()> {
    if !directory.try_exists()? {
        return Ok(());
    }
    let state = State::new(directory.to_owned())?;
    let status = super::recovery_status(&state.dir)?;
    if status["files"] != 0 || status["editor_pending"] != 0 {
        return Ok(());
    }
    if state.dir.join(DATABASE).try_exists()? {
        let mut db = Connection::open_with_flags(
            state.dir.join(DATABASE),
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )?;
        let version: i64 = db.pragma_query_value(None, "user_version", |row| row.get(0))?;
        ensure!(matches!(version, 0 | 1), "未知的挂载版本记录格式");
        if version == 1 {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            tx.execute("DELETE FROM versions", [])?;
            // A later clean downgrade can legitimately observe the same
            // unchanged version again. Preserve the private archives.
            if tx.prepare(HAS_IMPORTS)?.exists([])? {
                tx.execute("DELETE FROM legacy_imports", [])?;
            }
            tx.commit()?;
        }
    }
    if state.dir.join(LEGACY).try_exists()? {
        std::fs::remove_file(state.dir.join(LEGACY))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn version(id: &str, directory: bool) -> Version {
        Version {
            id: id.into(),
            etag: format!("etag-{id}"),
            directory,
        }
    }

    #[test]
    fn legacy_observations_migrate_once_and_keep_exact_paths_across_mutations() {
        let root = tempfile::tempdir().unwrap();
        let state = State::new(root.path().join("recovery")).unwrap();
        let legacy = [
            ("/100%_", version("folder", true)),
            ("/100%_/file", version("child", false)),
            ("/100%_sibling", version("sibling", false)),
            ("/parent", version("old", true)),
        ];
        state.save(LEGACY, &HashMap::from(legacy)).unwrap();
        let bytes = fs::read(state.dir.join(LEGACY)).unwrap();
        let seen = Observations::open(&state).unwrap();
        let archive = format!("observed-legacy-{:x}.json", Sha256::digest(&bytes));
        assert_eq!(fs::read(state.dir.join(&archive)).unwrap(), bytes);
        assert!(state.read::<HashMap<String, Version>>(LEGACY).is_err());
        drop(seen);

        // A failure to publish the marker can leave the committed database
        // and original snapshot together. Replaying this exact input is safe.
        state.write_bytes(LEGACY, &bytes).unwrap();
        let mut seen = Observations::open(&state).unwrap();
        assert_eq!(seen.get("/100%_/file").unwrap().unwrap().etag, "etag-child");
        seen.rename("/100%_", "/新目录", version("moved", true))
            .unwrap();
        seen.change([("/parent".into(), Some(version("new", true)))])
            .unwrap();
        drop(seen);

        // The legacy archive still has the source subtree. A second import
        // would resurrect it and roll back the parent's confirmed version.
        let mut seen = Observations::open(&state).unwrap();
        assert!(seen.get("/100%_").unwrap().is_none());
        assert!(seen.get("/100%_/file").unwrap().is_none());
        assert_eq!(seen.get("/100%_sibling").unwrap().unwrap().id, "sibling");
        assert!(seen.get("/新目录").unwrap().unwrap().directory);
        assert_eq!(seen.get("/parent").unwrap().unwrap().etag, "etag-new");
        seen.change([("/新目录".into(), None)]).unwrap();
        drop(seen);

        let mut seen = Observations::open(&state).unwrap();
        assert!(seen.get("/新目录").unwrap().is_none());
        assert_eq!(fs::read(state.dir.join(archive)).unwrap(), bytes);
    }

    #[test]
    fn untracked_or_replayed_legacy_snapshot_never_restores_a_deleted_path() {
        let root = tempfile::tempdir().unwrap();
        let state = State::new(root.path().join("recovery")).unwrap();
        let old = HashMap::from([("/deleted", version("gone", false))]);
        state.save(LEGACY, &old).unwrap();
        let mut seen = Observations::open(&state).unwrap();
        seen.change([("/deleted".into(), None)]).unwrap();
        drop(seen);

        state.save(LEGACY, &old).unwrap();
        assert!(Observations::open(&state).is_err());
        // Original SQLite v1 left the full JSON in place without recording
        // which version had been imported. This input is equally ambiguous.
        let db = Connection::open(state.dir.join(DATABASE)).unwrap();
        db.execute_batch("DROP TABLE legacy_imports").unwrap();
        assert!(Observations::open(&state).is_err());
        let count: i64 = db
            .query_row("SELECT count(*) FROM versions", [], |row| row.get(0))
            .unwrap();
        assert_eq!(count, 0);
        assert_eq!(
            state.read::<HashMap<String, Version>>(LEGACY).unwrap()["/deleted"].id,
            "gone"
        );
    }

    #[test]
    fn conflicting_rollback_keeps_both_sources_and_never_imports_a_partial_snapshot() {
        let root = tempfile::tempdir().unwrap();
        let state = State::new(root.path().join("recovery")).unwrap();
        let mut seen = Observations::open(&state).unwrap();
        seen.change([("/file".into(), Some(version("current", false)))])
            .unwrap();
        drop(seen);

        let old = HashMap::from([
            ("/file", version("rollback", false)),
            ("/another", version("extra", false)),
        ]);
        state.save(LEGACY, &old).unwrap();
        let bytes = fs::read(state.dir.join(LEGACY)).unwrap();
        assert!(Observations::open(&state).is_err());
        assert_eq!(fs::read(state.dir.join(LEGACY)).unwrap(), bytes);
        let db = Connection::open(state.dir.join(DATABASE)).unwrap();
        let record: (i64, String) = db
            .query_row("SELECT count(*), min(id) FROM versions", [], |row| {
                Ok((row.get(0)?, row.get(1)?))
            })
            .unwrap();
        assert_eq!(record, (1, "current".into()));
    }

    #[test]
    fn sqlite_marker_without_its_database_cannot_authorize_a_new_baseline() {
        let root = tempfile::tempdir().unwrap();
        let state = State::new(root.path().join("recovery")).unwrap();
        state.write_bytes(LEGACY, SQLITE_MARKER).unwrap();
        assert!(Observations::open(&state).is_err());
        assert_eq!(fs::read(state.dir.join(LEGACY)).unwrap(), SQLITE_MARKER);
    }

    #[test]
    fn failed_migration_retries_without_resetting_recovery_versions() {
        let root = tempfile::tempdir().unwrap();
        let state = State::new(root.path().join("recovery")).unwrap();
        state.write_bytes(LEGACY, b"{").unwrap();
        assert!(Observations::open(&state).is_err());
        assert_eq!(std::fs::read(state.dir.join(LEGACY)).unwrap(), b"{");
        state
            .save(LEGACY, &HashMap::from([("/file", version("first", false))]))
            .unwrap();
        let mut seen = Observations::open(&state).unwrap();
        assert_eq!(seen.get("/file").unwrap().unwrap().id, "first");
        drop(seen);

        state.write_bytes("pending.content", b"local edit").unwrap();
        reset_clean_observations(&state.dir).unwrap();
        let mut seen = Observations::open(&state).unwrap();
        assert_eq!(seen.get("/file").unwrap().unwrap().id, "first");
        drop(seen);
        std::fs::remove_file(state.dir.join("pending.content")).unwrap();
        reset_clean_observations(&state.dir).unwrap();
        assert!(!state.dir.join(LEGACY).exists());
        let mut seen = Observations::open(&state).unwrap();
        assert!(seen.get("/file").unwrap().is_none());
        assert_eq!(fs::read(state.dir.join(LEGACY)).unwrap(), SQLITE_MARKER);
        drop(seen);
        state
            .save(LEGACY, &HashMap::from([("/file", version("first", false))]))
            .unwrap();
        let mut seen = Observations::open(&state).unwrap();
        assert_eq!(seen.get("/file").unwrap().unwrap().id, "first");
    }
}
