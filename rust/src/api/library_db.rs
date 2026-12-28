use std::collections::{HashMap, HashSet};
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::{
    atomic::{AtomicU64, Ordering},
    Arc, Mutex, OnceLock, Weak,
};
use std::time::{Duration, Instant, UNIX_EPOCH};

use anyhow::{anyhow, Result};
use flutter_rust_bridge::frb;
use md5::{Digest, Md5};
use rusqlite::{params, Connection, OptionalExtension, Transaction, TransactionBehavior};

pub mod play_counts;
pub use play_counts::{
    export_play_counts, export_play_history, get_play_count, get_play_history_stats,
    get_top_played, import_play_counts, import_play_history, increment_play_count,
};

const SMALL_COVER_MAX_DIMENSION: u32 = 128;
const MEDIUM_COVER_MAX_DIMENSION: u32 = 320;
const MAX_PERSISTED_SMALL_COVERS: i64 = 4096;
const MAX_PERSISTED_MEDIUM_COVERS: i64 = 512;
const MAX_PERSISTED_LARGE_COVERS: i64 = 64;
const COVER_PRUNE_READ_BATCH: i64 = 2;
const COVER_PRUNE_WRITE_BATCH: i64 = 16;
const COVER_ACCESS_REFRESH_INTERVAL_MS: i64 = 6 * 60 * 60 * 1000;
const DATABASE_LAYOUT_VERSION: &str = "2";
static INDEX_TEMP_SEQUENCE: AtomicU64 = AtomicU64::new(0);

#[derive(Default)]
struct LibraryAccess {
    index_write: Mutex<()>,
    layout: Mutex<()>,
    cover: Mutex<Option<Connection>>,
}

fn library_access(index_dir: &Path) -> Result<Arc<LibraryAccess>> {
    static LIBRARIES: OnceLock<Mutex<HashMap<PathBuf, Weak<LibraryAccess>>>> = OnceLock::new();
    let directory = index_dir.join(".");
    let key = match fs::canonicalize(&directory) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            fs::create_dir_all(&directory)?;
            fs::canonicalize(&directory)?
        }
        result => result?,
    };
    let mut libraries = LIBRARIES
        .get_or_init(|| Mutex::new(HashMap::new()))
        .lock()
        .map_err(|_| anyhow!("library registry lock poisoned"))?;
    if let Some(access) = libraries.get(&key).and_then(Weak::upgrade) {
        return Ok(access);
    }
    libraries.retain(|_, entry| entry.strong_count() > 0);
    let access = Arc::new(LibraryAccess::default());
    libraries.insert(key, Arc::downgrade(&access));
    Ok(access)
}

#[derive(Clone)]
pub struct IndexAudio {
    pub title: String,
    pub artist: String,
    pub album: String,
    pub album_artist: Option<String>,
    pub track: u32,
    pub disc: u32,
    pub duration: u64,
    pub bitrate: Option<u32>,
    pub sample_rate: Option<u32>,
    pub path: String,
    pub modified: u64,
    pub created: u64,
    pub by: Option<String>,
    pub play_count: i64,
}

#[derive(Clone)]
pub struct PlayCountEntry {
    pub path: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub play_count: i64,
}

/// 播放流水导出/导入单元：一首歌一条，时间戳秒列表。
#[derive(Clone)]
pub struct PlayHistoryEntry {
    pub path: String,
    pub played_at: Vec<i64>,
}

/// 单日播放次数，day 为本地日期 YYYY-MM-DD。
#[derive(Clone)]
pub struct DayCount {
    pub day: String,
    pub count: i64,
}

/// 播放流水聚合统计：趋势、收听节律、报告页的数据源。
#[derive(Clone)]
pub struct PlayHistoryStats {
    /// 流水总条数。
    pub total: i64,
    /// 统计窗口内最早/最晚播放时间戳（秒），无流水时为 0。
    pub first_at: i64,
    pub last_at: i64,
    /// 全库最早播放时间戳（秒），不受统计窗口影响；无流水时为 0。
    pub earliest_at: i64,
    /// 按本地日期聚合的每日播放次数，升序，只含有播放的日期。
    pub daily: Vec<DayCount>,
    /// 24 小时分布，索引 0-23。
    pub hourly: Vec<i64>,
    /// 星期 × 小时分布，168 格，索引 = 星期(0=周日..6=周六) * 24 + 小时。
    pub weekday_hourly: Vec<i64>,
}

#[derive(Clone)]
pub struct IndexFolder {
    pub path: String,
    pub modified: u64,
    pub latest: u64,
    pub audios: Vec<IndexAudio>,
}

pub(crate) struct IndexFolderSnapshot {
    pub path: String,
    pub modified: u64,
}

pub(crate) struct IndexRootSnapshot {
    pub path: String,
    pub modified: u64,
}

pub(crate) struct IndexSnapshot {
    pub version: u64,
    pub folders: Vec<IndexFolderSnapshot>,
    pub roots: Vec<IndexRootSnapshot>,
    pub roots_known: bool,
}

fn sqlite_path(index_dir: &Path) -> PathBuf {
    index_dir.join("library.sqlite")
}

fn legacy_sqlite_path(index_dir: &Path) -> PathBuf {
    index_dir.join("library.sqlite.legacy")
}

fn migrating_sqlite_path(index_dir: &Path) -> PathBuf {
    index_dir.join("library.sqlite.migrating")
}

fn sqlite_sidecar_path(path: &Path, suffix: &str) -> PathBuf {
    let mut value = path.as_os_str().to_os_string();
    value.push(suffix);
    PathBuf::from(value)
}

fn index_temp_file(index_path: &Path) -> io::Result<(PathBuf, std::fs::File)> {
    let parent = index_path
        .parent()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "index path has no parent"))?;
    fs::create_dir_all(parent)?;
    loop {
        let sequence = INDEX_TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed);
        let mut name = index_path
            .file_name()
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "index path has no name"))?
            .to_os_string();
        name.push(format!(".{}.{}.tmp", std::process::id(), sequence));
        let path = parent.join(name);
        match OpenOptions::new().write(true).create_new(true).open(&path) {
            Ok(file) => return Ok((path, file)),
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(error),
        }
    }
}

#[cfg(windows)]
fn replace_file_atomically(source: &Path, target: &Path) -> io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows::core::PCWSTR;
    use windows::Win32::Storage::FileSystem::{
        MoveFileExW, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH,
    };

    let source = source
        .as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect::<Vec<_>>();
    let target = target
        .as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect::<Vec<_>>();
    unsafe {
        MoveFileExW(
            PCWSTR(source.as_ptr()),
            PCWSTR(target.as_ptr()),
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
        )
    }
    .map_err(io::Error::other)
}

#[cfg(not(windows))]
fn replace_file_atomically(source: &Path, target: &Path) -> io::Result<()> {
    fs::rename(source, target)
}

fn atomic_write_with_replace<F>(index_path: &Path, bytes: &[u8], replace: F) -> io::Result<()>
where
    F: FnOnce(&Path, &Path) -> io::Result<()>,
{
    let (temp_path, mut temp_file) = index_temp_file(index_path)?;
    let write_result = temp_file
        .write_all(bytes)
        .and_then(|()| temp_file.flush())
        .and_then(|()| temp_file.sync_all());
    drop(temp_file);
    if let Err(error) = write_result {
        let _ = fs::remove_file(&temp_path);
        return Err(error);
    }
    if let Err(error) = replace(&temp_path, index_path) {
        let _ = fs::remove_file(&temp_path);
        return Err(error);
    }
    Ok(())
}

fn write_index_json(index_dir: &Path, index: &serde_json::Value) -> io::Result<()> {
    let bytes = serde_json::to_vec(index).map_err(io::Error::other)?;
    atomic_write_with_replace(
        &index_dir.join("index.json"),
        &bytes,
        replace_file_atomically,
    )
}

fn with_index_write_lock<T>(index_dir: &Path, operation: impl FnOnce() -> Result<T>) -> Result<T> {
    let access = library_access(index_dir)?;
    let _guard = access
        .index_write
        .lock()
        .map_err(|_| anyhow!("index write lock poisoned"))?;
    operation()
}

fn write_index_snapshot_with<F>(
    index_dir: &Path,
    index: &serde_json::Value,
    after_json_write: F,
) -> Result<()>
where
    F: FnOnce(),
{
    with_index_write_lock(index_dir, || {
        write_index_json(index_dir, index)?;
        after_json_write();
        write_index_value_to_sqlite(index_dir, index)
    })
}

pub(crate) fn write_index_snapshot(index_dir: &Path, index: &serde_json::Value) -> Result<()> {
    write_index_snapshot_with(index_dir, index, || {})
}

#[derive(Clone, Default)]
#[frb(ignore)]
struct AudioIdentity {
    media_id: Option<String>,
    metadata_key: Option<String>,
}

fn path_lookup_key(value: &str) -> String {
    let mut normalized = value.trim().replace('\\', "/");
    while normalized.ends_with('/') && normalized.len() > 1 {
        normalized.pop();
    }
    normalized.to_lowercase()
}

#[cfg(windows)]
fn stable_file_id(path: &Path) -> Option<String> {
    use std::os::windows::io::AsRawHandle;
    use windows::Win32::Foundation::HANDLE;
    use windows::Win32::Storage::FileSystem::{
        GetFileInformationByHandle, BY_HANDLE_FILE_INFORMATION,
    };

    let file = std::fs::File::open(path).ok()?;
    let mut info = BY_HANDLE_FILE_INFORMATION::default();
    unsafe {
        GetFileInformationByHandle(HANDLE(file.as_raw_handle() as isize), &mut info).ok()?;
    }
    let file_index = ((info.nFileIndexHigh as u64) << 32) | info.nFileIndexLow as u64;
    Some(format!(
        "win:{:08x}:{:016x}",
        info.dwVolumeSerialNumber, file_index
    ))
}

#[cfg(unix)]
fn stable_file_id(path: &Path) -> Option<String> {
    use std::os::unix::fs::MetadataExt;

    let metadata = std::fs::metadata(path).ok()?;
    Some(format!(
        "unix:{:016x}:{:016x}",
        metadata.dev(),
        metadata.ino()
    ))
}

#[cfg(not(any(windows, unix)))]
fn stable_file_id(_path: &Path) -> Option<String> {
    None
}

pub(crate) fn stable_file_id_for_path(path: &Path) -> Option<String> {
    stable_file_id(path)
}

fn normalize_identity_part(value: &str) -> String {
    value
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

fn metadata_match_key(
    path: &Path,
    title: &str,
    artist: &str,
    album: &str,
    album_artist: Option<&str>,
    track: u64,
    duration: u64,
    bitrate: Option<u64>,
    sample_rate: Option<u64>,
) -> String {
    let extension = path
        .extension()
        .and_then(|value| value.to_str())
        .unwrap_or_default()
        .to_lowercase();
    let material = format!(
        "{}\x1f{}\x1f{}\x1f{}\x1f{}\x1f{}\x1f{}\x1f{}\x1f{}",
        normalize_identity_part(title),
        normalize_identity_part(artist),
        normalize_identity_part(album),
        normalize_identity_part(album_artist.unwrap_or_default()),
        track,
        duration,
        bitrate.unwrap_or_default(),
        sample_rate.unwrap_or_default(),
        extension,
    );
    let mut hasher = Md5::new();
    hasher.update(material.as_bytes());
    format!("meta:{:x}", hasher.finalize())
}

fn audio_identity(
    path: &str,
    title: &str,
    artist: &str,
    album: &str,
    album_artist: Option<&str>,
    track: u64,
    duration: u64,
    bitrate: Option<u64>,
    sample_rate: Option<u64>,
) -> AudioIdentity {
    let path = Path::new(path);
    AudioIdentity {
        media_id: stable_file_id(path),
        metadata_key: Some(metadata_match_key(
            path,
            title,
            artist,
            album,
            album_artist,
            track,
            duration,
            bitrate,
            sample_rate,
        )),
    }
}

fn open_raw_connection(db_path: &Path) -> Result<Connection> {
    if let Some(parent) = db_path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let conn = Connection::open(db_path)?;
    conn.busy_timeout(Duration::from_secs(5))?;
    Ok(conn)
}

fn remove_database_file(path: &Path) -> Result<()> {
    match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error.into()),
    }
}

fn remove_database_files(path: &Path) -> Result<()> {
    remove_database_file(path)?;
    remove_database_file(&sqlite_sidecar_path(path, "-wal"))?;
    remove_database_file(&sqlite_sidecar_path(path, "-shm"))?;
    Ok(())
}

fn has_database_layout_marker(conn: &Connection) -> Result<bool> {
    let marker: Option<String> = conn
        .query_row(
            "SELECT value FROM meta WHERE key = 'database_layout_version'",
            [],
            |row| row.get(0),
        )
        .optional()?;
    Ok(marker.as_deref() == Some(DATABASE_LAYOUT_VERSION))
}

fn cover_tier_exceeds_limit(conn: &Connection, condition: &str, max_entries: i64) -> Result<bool> {
    Ok(conn.query_row(
        &format!(
            "SELECT EXISTS(
               SELECT 1 FROM cover_thumbnails
               WHERE {condition}
               LIMIT 1 OFFSET ?1
             )"
        ),
        params![max_entries],
        |row| row.get(0),
    )?)
}

fn should_rebuild_database(conn: &Connection) -> Result<bool> {
    let auto_vacuum: i64 = conn.pragma_query_value(None, "auto_vacuum", |row| row.get(0))?;
    if auto_vacuum != 0 {
        return Ok(false);
    }
    Ok(cover_tier_exceeds_limit(
        conn,
        "width <= 128 AND height <= 128",
        MAX_PERSISTED_SMALL_COVERS,
    )? || cover_tier_exceeds_limit(
        conn,
        "(width > 128 OR height > 128) AND width <= 320 AND height <= 320",
        MAX_PERSISTED_MEDIUM_COVERS,
    )? || cover_tier_exceeds_limit(
        conn,
        "width > 320 OR height > 320",
        MAX_PERSISTED_LARGE_COVERS,
    )?)
}

fn legacy_audio_column_exists(conn: &Connection, column: &str) -> Result<bool> {
    Ok(conn
        .prepare(&format!("SELECT {column} FROM legacy.audios LIMIT 1"))
        .is_ok())
}

fn rebuild_database_from_legacy(index_dir: &Path) -> Result<()> {
    let current_path = sqlite_path(index_dir);
    let legacy_path = legacy_sqlite_path(index_dir);
    let migrating_path = migrating_sqlite_path(index_dir);
    remove_database_files(&migrating_path)?;

    let migration_result = (|| -> Result<()> {
        let mut conn = open_raw_connection(&migrating_path)?;
        conn.pragma_update(None, "auto_vacuum", "INCREMENTAL")?;
        init_schema(&conn)?;
        conn.execute(
            "ATTACH DATABASE ?1 AS legacy",
            params![legacy_path.to_string_lossy().as_ref()],
        )?;
        let legacy_catalog_columns = ["genre", "year", "composer", "bpm"]
            .into_iter()
            .map(|column| {
                if legacy_audio_column_exists(&conn, column)? {
                    Ok(column)
                } else {
                    Ok("NULL")
                }
            })
            .collect::<Result<Vec<_>>>()?;
        {
            let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
            tx.execute_batch(
                "INSERT OR REPLACE INTO meta(key, value)
                   SELECT key, value FROM legacy.meta;
                 INSERT INTO folders(path, modified, latest)
                    SELECT path, modified, latest FROM legacy.folders;",
            )?;
            tx.execute_batch(&format!(
                "INSERT INTO audios(
                   path, folder_path, title, artist, album, album_artist,
                   genre, year, composer, bpm, track, disc, duration, bitrate,
                   sample_rate, modified, created, by, play_count, media_id, metadata_key
                 ) SELECT
                   path, folder_path, title, artist, album, album_artist,
                   {}, {}, {}, {}, track, disc, duration, bitrate,
                   sample_rate, modified, created, by, play_count, media_id, metadata_key
                 FROM legacy.audios;",
                legacy_catalog_columns[0],
                legacy_catalog_columns[1],
                legacy_catalog_columns[2],
                legacy_catalog_columns[3],
            ))?;
            tx.execute(
                "INSERT OR REPLACE INTO meta(key, value)
                 VALUES('database_layout_version', ?1)",
                params![DATABASE_LAYOUT_VERSION],
            )?;
            tx.commit()?;
        }
        conn.execute_batch(
            "DETACH DATABASE legacy;
             PRAGMA optimize;
             PRAGMA wal_checkpoint(TRUNCATE);",
        )?;
        drop(conn);
        remove_database_file(&sqlite_sidecar_path(&migrating_path, "-wal"))?;
        remove_database_file(&sqlite_sidecar_path(&migrating_path, "-shm"))?;
        std::fs::rename(&migrating_path, &current_path)?;
        let conn = open_raw_connection(&current_path)?;
        if !has_database_layout_marker(&conn)? {
            return Err(anyhow!("rebuilt database layout marker missing"));
        }
        drop(conn);
        Ok(())
    })();

    if let Err(error) = migration_result {
        remove_database_files(&migrating_path)?;
        if legacy_path.exists() {
            remove_database_files(&current_path)?;
            std::fs::rename(&legacy_path, &current_path)?;
        }
        return Err(error);
    }

    remove_database_files(&legacy_path)?;
    Ok(())
}

fn ensure_database_layout(index_dir: &Path) -> Result<()> {
    let access = library_access(index_dir)?;
    let _guard = access
        .layout
        .lock()
        .map_err(|_| anyhow!("database layout lock poisoned"))?;
    let current_path = sqlite_path(index_dir);
    let legacy_path = legacy_sqlite_path(index_dir);

    if !current_path.exists() && legacy_path.exists() {
        return rebuild_database_from_legacy(index_dir);
    }
    if !current_path.exists() {
        return Ok(());
    }

    let conn = open_raw_connection(&current_path)?;
    init_schema(&conn)?;
    if has_database_layout_marker(&conn)? {
        drop(conn);
        remove_database_files(&legacy_path)?;
        return Ok(());
    }
    if !should_rebuild_database(&conn)? {
        conn.execute(
            "INSERT OR REPLACE INTO meta(key, value)
             VALUES('database_layout_version', ?1)",
            params![DATABASE_LAYOUT_VERSION],
        )?;
        return Ok(());
    }
    conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")?;
    drop(conn);
    remove_database_files(&legacy_path)?;
    remove_database_file(&sqlite_sidecar_path(&current_path, "-wal"))?;
    remove_database_file(&sqlite_sidecar_path(&current_path, "-shm"))?;
    std::fs::rename(&current_path, &legacy_path)?;
    rebuild_database_from_legacy(index_dir)
}

fn open_connection(index_dir: &Path) -> Result<Connection> {
    ensure_database_layout(index_dir)?;
    open_raw_connection(&sqlite_path(index_dir))
}

pub(crate) fn read_current_index_snapshot(index_dir: &Path) -> Result<Option<IndexSnapshot>> {
    let conn = open_connection(index_dir)?;
    init_schema(&conn)?;
    let Some(stored_signature) = stored_index_source_signature(&conn)? else {
        return Ok(None);
    };
    let current_signature = match index_source_signature(index_dir) {
        Ok(signature) => signature,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    if current_signature != stored_signature {
        return Ok(None);
    }
    let version: Option<u64> = conn
        .query_row("SELECT value FROM meta WHERE key = 'version'", [], |row| {
            row.get::<_, String>(0)
        })
        .optional()?
        .and_then(|value| value.parse().ok());
    let Some(version) = version else {
        return Ok(None);
    };
    let mut stmt = conn.prepare("SELECT path, modified FROM folders ORDER BY path")?;
    let rows = stmt.query_map([], |row| {
        let modified: i64 = row.get(1)?;
        Ok(IndexFolderSnapshot {
            path: row.get(0)?,
            modified: modified.max(0) as u64,
        })
    })?;
    let folders = rows.collect::<rusqlite::Result<Vec<_>>>()?;
    let roots_value: Option<String> = conn
        .query_row("SELECT value FROM meta WHERE key = 'roots'", [], |row| {
            row.get::<_, String>(0)
        })
        .optional()?;
    let mut roots = Vec::new();
    let mut roots_known = false;
    if let Some(value) = roots_value {
        if let Ok(serde_json::Value::Array(items)) =
            serde_json::from_str::<serde_json::Value>(&value)
        {
            roots_known = true;
            roots = items
                .iter()
                .filter_map(|item| {
                    Some(IndexRootSnapshot {
                        path: item.get("path")?.as_str()?.to_string(),
                        modified: item.get("modified")?.as_u64()?,
                    })
                })
                .collect();
        }
    }
    Ok(Some(IndexSnapshot {
        version,
        folders,
        roots,
        roots_known,
    }))
}

fn backfill_audio_identities(conn: &Connection) -> Result<()> {
    let missing = {
        let mut stmt = conn.prepare(
            "SELECT path, title, artist, album, album_artist, track, duration, bitrate, sample_rate
             FROM audios WHERE media_id IS NULL OR metadata_key IS NULL",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, String>(3)?,
                row.get::<_, Option<String>>(4)?,
                row.get::<_, i64>(5)?,
                row.get::<_, i64>(6)?,
                row.get::<_, Option<i64>>(7)?,
                row.get::<_, Option<i64>>(8)?,
            ))
        })?;
        rows.collect::<rusqlite::Result<Vec<_>>>()?
    };
    let mut update = conn.prepare(
        "UPDATE audios SET
           media_id = COALESCE(media_id, ?2),
           metadata_key = COALESCE(metadata_key, ?3)
         WHERE path = ?1",
    )?;
    for (path, title, artist, album, album_artist, track, duration, bitrate, sample_rate) in missing
    {
        let identity = audio_identity(
            &path,
            &title,
            &artist,
            &album,
            album_artist.as_deref(),
            track.max(0) as u64,
            duration.max(0) as u64,
            bitrate.map(|value| value.max(0) as u64),
            sample_rate.map(|value| value.max(0) as u64),
        );
        update.execute(params![path, identity.media_id, identity.metadata_key])?;
    }
    Ok(())
}

fn init_schema(conn: &Connection) -> Result<()> {
    conn.execute_batch(
        r#"
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA temp_store = MEMORY;
        PRAGMA auto_vacuum = INCREMENTAL;

        CREATE TABLE IF NOT EXISTS meta (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS folders (
          path TEXT PRIMARY KEY,
          modified INTEGER NOT NULL,
          latest INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS audios (
          path TEXT PRIMARY KEY,
          folder_path TEXT NOT NULL,
          title TEXT NOT NULL,
           artist TEXT NOT NULL,
           album TEXT NOT NULL,
           album_artist TEXT,
           genre TEXT,
           year TEXT,
           composer TEXT,
           bpm TEXT,
           track INTEGER,
          disc INTEGER,
          duration INTEGER NOT NULL,
          bitrate INTEGER,
          sample_rate INTEGER,
          modified INTEGER NOT NULL,
          created INTEGER NOT NULL,
          by TEXT,
          play_count INTEGER NOT NULL DEFAULT 0,
          media_id TEXT,
          metadata_key TEXT
        );

        CREATE INDEX IF NOT EXISTS idx_audios_folder_path_path ON audios(folder_path, path);
        CREATE INDEX IF NOT EXISTS idx_audios_title ON audios(title);
        CREATE INDEX IF NOT EXISTS idx_audios_artist ON audios(artist);
        CREATE INDEX IF NOT EXISTS idx_audios_album ON audios(album);

        CREATE TABLE IF NOT EXISTS cover_thumbnails (
          path TEXT NOT NULL,
          width INTEGER NOT NULL,
          height INTEGER NOT NULL,
          source_modified INTEGER NOT NULL,
          source_size INTEGER NOT NULL,
          last_accessed INTEGER NOT NULL DEFAULT 0,
          png BLOB NOT NULL,
          PRIMARY KEY (path, width, height)
        );

        CREATE TABLE IF NOT EXISTS listen_paths (
          id INTEGER PRIMARY KEY,
          path TEXT NOT NULL UNIQUE
        );

        CREATE TABLE IF NOT EXISTS play_history (
          path_id INTEGER NOT NULL,
          played_at INTEGER NOT NULL,
          UNIQUE(path_id, played_at)
        );

        CREATE INDEX IF NOT EXISTS idx_play_history_played_at ON play_history(played_at);
        "#,
    )?;
    let play_count_col = conn
        .prepare("SELECT play_count FROM audios LIMIT 1")
        .is_ok();
    if !play_count_col {
        conn.execute_batch("ALTER TABLE audios ADD COLUMN play_count INTEGER NOT NULL DEFAULT 0;")?;
    }
    let disc_col = conn.prepare("SELECT disc FROM audios LIMIT 1").is_ok();
    if !disc_col {
        conn.execute_batch("ALTER TABLE audios ADD COLUMN disc INTEGER;")?;
    }
    let media_id_col = conn.prepare("SELECT media_id FROM audios LIMIT 1").is_ok();
    if !media_id_col {
        conn.execute_batch("ALTER TABLE audios ADD COLUMN media_id TEXT;")?;
    }
    let metadata_key_col = conn
        .prepare("SELECT metadata_key FROM audios LIMIT 1")
        .is_ok();
    if !metadata_key_col {
        conn.execute_batch("ALTER TABLE audios ADD COLUMN metadata_key TEXT;")?;
    }
    let file_size_col = conn.prepare("SELECT file_size FROM audios LIMIT 1").is_ok();
    if !file_size_col {
        conn.execute_batch("ALTER TABLE audios ADD COLUMN file_size INTEGER NOT NULL DEFAULT 0;")?;
    }
    let valid_col = conn.prepare("SELECT valid FROM audios LIMIT 1").is_ok();
    if !valid_col {
        conn.execute_batch("ALTER TABLE audios ADD COLUMN valid INTEGER NOT NULL DEFAULT 1;")?;
    }
    let hidden_col = conn.prepare("SELECT hidden FROM audios LIMIT 1").is_ok();
    if !hidden_col {
        conn.execute_batch("ALTER TABLE audios ADD COLUMN hidden INTEGER NOT NULL DEFAULT 0;")?;
    }
    let genre_col = conn.prepare("SELECT genre FROM audios LIMIT 1").is_ok();
    if !genre_col {
        conn.execute_batch("ALTER TABLE audios ADD COLUMN genre TEXT;")?;
    }
    let year_col = conn.prepare("SELECT year FROM audios LIMIT 1").is_ok();
    if !year_col {
        conn.execute_batch("ALTER TABLE audios ADD COLUMN year TEXT;")?;
    }
    let composer_col = conn.prepare("SELECT composer FROM audios LIMIT 1").is_ok();
    if !composer_col {
        conn.execute_batch("ALTER TABLE audios ADD COLUMN composer TEXT;")?;
    }
    let bpm_col = conn.prepare("SELECT bpm FROM audios LIMIT 1").is_ok();
    if !bpm_col {
        conn.execute_batch("ALTER TABLE audios ADD COLUMN bpm TEXT;")?;
    }
    let cover_last_accessed_col = conn
        .prepare("SELECT last_accessed FROM cover_thumbnails LIMIT 1")
        .is_ok();
    if !cover_last_accessed_col {
        conn.execute_batch(
            "ALTER TABLE cover_thumbnails ADD COLUMN last_accessed INTEGER NOT NULL DEFAULT 0;",
        )?;
    }
    conn.execute_batch(
        "CREATE INDEX IF NOT EXISTS idx_audios_media_id ON audios(media_id);
         CREATE INDEX IF NOT EXISTS idx_audios_metadata_key ON audios(metadata_key);
         CREATE INDEX IF NOT EXISTS idx_audios_valid ON audios(valid);
         CREATE INDEX IF NOT EXISTS idx_audios_genre ON audios(genre);
         CREATE INDEX IF NOT EXISTS idx_audios_year ON audios(year);
         CREATE INDEX IF NOT EXISTS idx_audios_composer ON audios(composer);
         CREATE INDEX IF NOT EXISTS idx_audios_bpm ON audios(bpm);
         DROP INDEX IF EXISTS idx_audios_folder_path;",
    )?;
    let identity_backfill: Option<String> = conn
        .query_row(
            "SELECT value FROM meta WHERE key = 'identity_backfill_v1'",
            [],
            |row| row.get(0),
        )
        .optional()?;
    if identity_backfill.as_deref() != Some("1") {
        backfill_audio_identities(conn)?;
        conn.execute(
            "INSERT OR REPLACE INTO meta(key, value) VALUES('identity_backfill_v1', '1')",
            [],
        )?;
    }
    Ok(())
}

fn file_source_signature(path: &Path) -> io::Result<(i64, i64)> {
    let metadata = std::fs::metadata(path)?;
    let modified = metadata
        .modified()?
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos()
        .min(i64::MAX as u128) as i64;
    let size = metadata.len().min(i64::MAX as u64) as i64;
    Ok((modified, size))
}

fn cover_source_signature(path: &Path) -> io::Result<(i64, i64)> {
    file_source_signature(path)
}

fn index_source_signature(index_dir: &Path) -> io::Result<(i64, i64)> {
    file_source_signature(&index_dir.join("index.json"))
}

fn stored_index_source_signature(conn: &Connection) -> Result<Option<(i64, i64)>> {
    let stored_modified: Option<String> = conn
        .query_row(
            "SELECT value FROM meta WHERE key = 'index_source_modified'",
            [],
            |row| row.get(0),
        )
        .optional()?;
    let stored_size: Option<String> = conn
        .query_row(
            "SELECT value FROM meta WHERE key = 'index_source_size'",
            [],
            |row| row.get(0),
        )
        .optional()?;
    match (stored_modified, stored_size) {
        (None, None) => Ok(None),
        (Some(modified), Some(size)) => Ok(Some((
            modified
                .parse()
                .map_err(|_| anyhow!("invalid sqlite index modified signature"))?,
            size.parse()
                .map_err(|_| anyhow!("invalid sqlite index size signature"))?,
        ))),
        _ => Err(anyhow!("incomplete sqlite index source signature")),
    }
}

fn ensure_index_source_current(conn: &Connection, index_dir: &Path) -> Result<()> {
    let stored = stored_index_source_signature(conn)?
        .ok_or_else(|| anyhow!("sqlite index source signature missing"))?;
    let current = index_source_signature(index_dir)?;
    if stored != current {
        return Err(anyhow!("sqlite index source signature mismatch"));
    }
    Ok(())
}

#[derive(Clone, Copy)]
enum CoverTier {
    Small,
    Medium,
    Large,
}

fn cover_tier(width: u32, height: u32) -> CoverTier {
    let max_dimension = width.max(height);
    if max_dimension <= SMALL_COVER_MAX_DIMENSION {
        CoverTier::Small
    } else if max_dimension <= MEDIUM_COVER_MAX_DIMENSION {
        CoverTier::Medium
    } else {
        CoverTier::Large
    }
}

fn cover_access_timestamp() -> i64 {
    std::time::SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(i64::MAX as u128) as i64
}

fn prune_cover_thumbnail_tier(conn: &Connection, tier: CoverTier, batch_size: i64) -> Result<()> {
    let (condition, max_entries) = match tier {
        CoverTier::Small => ("width <= 128 AND height <= 128", MAX_PERSISTED_SMALL_COVERS),
        CoverTier::Medium => (
            "(width > 128 OR height > 128) AND width <= 320 AND height <= 320",
            MAX_PERSISTED_MEDIUM_COVERS,
        ),
        CoverTier::Large => ("width > 320 OR height > 320", MAX_PERSISTED_LARGE_COVERS),
    };
    let deleted = conn.execute(
        &format!(
            "DELETE FROM cover_thumbnails WHERE rowid IN (
               SELECT rowid FROM cover_thumbnails
               WHERE {condition}
               ORDER BY last_accessed DESC, rowid DESC
               LIMIT ?1 OFFSET ?2
             )"
        ),
        params![batch_size, max_entries],
    )?;
    if deleted > 0 {
        conn.execute_batch("PRAGMA incremental_vacuum(32);")?;
    }
    Ok(())
}

fn read_cover_thumbnail(
    conn: &Connection,
    path: &str,
    width: u32,
    height: u32,
    source_modified: i64,
    source_size: i64,
) -> Result<Option<Vec<u8>>> {
    let result: Option<(Vec<u8>, i64)> = conn
        .query_row(
            "SELECT png, last_accessed FROM cover_thumbnails
             WHERE path = ?1 AND width = ?2 AND height = ?3
               AND source_modified = ?4 AND source_size = ?5",
            params![
                path,
                width as i64,
                height as i64,
                source_modified,
                source_size
            ],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;
    let Some((png, last_accessed)) = result else {
        return Ok(None);
    };
    let accessed_at = cover_access_timestamp();
    if accessed_at.saturating_sub(last_accessed) >= COVER_ACCESS_REFRESH_INTERVAL_MS {
        conn.execute(
            "UPDATE cover_thumbnails SET last_accessed = ?4
             WHERE path = ?1 AND width = ?2 AND height = ?3",
            params![path, width as i64, height as i64, accessed_at],
        )?;
        prune_cover_thumbnail_tier(conn, cover_tier(width, height), COVER_PRUNE_READ_BATCH)?;
    }
    Ok(Some(png))
}

fn write_cover_thumbnail(
    conn: &Connection,
    path: &str,
    width: u32,
    height: u32,
    source_modified: i64,
    source_size: i64,
    png: &[u8],
) -> Result<()> {
    conn.execute(
        "INSERT INTO cover_thumbnails(
           path, width, height, source_modified, source_size, last_accessed, png
         ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)
         ON CONFLICT(path, width, height) DO UPDATE SET
           source_modified = excluded.source_modified,
           source_size = excluded.source_size,
           last_accessed = excluded.last_accessed,
           png = excluded.png",
        params![
            path,
            width as i64,
            height as i64,
            source_modified,
            source_size,
            cover_access_timestamp(),
            png
        ],
    )?;
    prune_cover_thumbnail_tier(conn, cover_tier(width, height), COVER_PRUNE_WRITE_BATCH)?;
    Ok(())
}

fn with_cover_connection<T>(
    access: &LibraryAccess,
    index_dir: &Path,
    operation: impl FnOnce(&Connection) -> Result<T>,
) -> Result<T> {
    let mut connection = access
        .cover
        .lock()
        .map_err(|_| anyhow!("cover database lock poisoned"))?;
    let conn = match connection.as_ref() {
        Some(conn) => conn,
        None => {
            let conn = open_connection(index_dir)?;
            init_schema(&conn)?;
            connection.insert(conn)
        }
    };
    operation(conn)
}

pub fn get_cached_cover(
    index_path: String,
    path: String,
    width: u32,
    height: u32,
) -> Result<Option<Vec<u8>>, String> {
    let (source_modified, source_size) = match cover_source_signature(Path::new(&path)) {
        Ok(signature) => signature,
        Err(_) => return Ok(None),
    };
    let index_dir = PathBuf::from(index_path);
    let access = library_access(&index_dir).map_err(|e| e.to_string())?;
    if let Some(png) = with_cover_connection(&access, &index_dir, |conn| {
        read_cover_thumbnail(conn, &path, width, height, source_modified, source_size)
    })
    .map_err(|e| e.to_string())?
    {
        return Ok(Some(png));
    }

    let Some(png) = crate::api::tag_reader::get_picture_from_path(path.clone(), width, height)
    else {
        return Ok(None);
    };
    with_cover_connection(&access, &index_dir, |conn| {
        write_cover_thumbnail(
            conn,
            &path,
            width,
            height,
            source_modified,
            source_size,
            &png,
        )
    })
    .map_err(|e| e.to_string())?;
    Ok(Some(png))
}

fn unique_play_count(candidates: &HashMap<String, Vec<i64>>, key: &str) -> Option<i64> {
    let counts = candidates.get(key)?;
    if counts.len() == 1 {
        Some(counts[0])
    } else {
        None
    }
}

fn optional_audio_text(audio: &serde_json::Value, key: &str) -> Option<String> {
    audio
        .get(key)
        .and_then(|value| value.as_str())
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(String::from)
}

struct ParsedAudioEntry {
    path: String,
    path_key: String,
    title: String,
    artist: String,
    album: String,
    album_artist: Option<String>,
    genre: Option<String>,
    year: Option<String>,
    composer: Option<String>,
    bpm: Option<String>,
    track: u64,
    disc: u64,
    duration: u64,
    bitrate: Option<u64>,
    sample_rate: Option<u64>,
    modified: u64,
    created: u64,
    by: Option<String>,
    file_size: u64,
    valid: bool,
}

struct ParsedFolder {
    path: String,
    modified: u64,
    latest: u64,
    audios: Vec<ParsedAudioEntry>,
}

fn parse_index_folders(folders: &[serde_json::Value]) -> Result<Vec<ParsedFolder>> {
    let mut result = Vec::new();
    let mut seen_paths = HashSet::new();
    for folder in folders {
        let folder_path = folder
            .get("path")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow!("folder.path missing"))?;
        if !seen_paths.insert(folder_path.to_string()) {
            return Err(anyhow!("duplicate folder path"));
        }
        let modified = folder.get("modified").and_then(|v| v.as_u64()).unwrap_or(0);
        let latest = folder.get("latest").and_then(|v| v.as_u64()).unwrap_or(0);
        let audios = folder
            .get("audios")
            .and_then(|v| v.as_array())
            .ok_or_else(|| anyhow!("folder.audios missing"))?;
        let mut parsed_audios = Vec::new();
        for audio in audios {
            let path = audio
                .get("path")
                .and_then(|v| v.as_str())
                .ok_or_else(|| anyhow!("audio.path missing"))?;
            parsed_audios.push(ParsedAudioEntry {
                path: path.to_string(),
                path_key: path_lookup_key(path),
                title: audio
                    .get("title")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                artist: audio
                    .get("artist")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                album: audio
                    .get("album")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                album_artist: audio
                    .get("album_artist")
                    .and_then(|v| v.as_str())
                    .map(String::from),
                genre: optional_audio_text(audio, "genre"),
                year: optional_audio_text(audio, "year"),
                composer: optional_audio_text(audio, "composer"),
                bpm: optional_audio_text(audio, "bpm"),
                track: audio.get("track").and_then(|v| v.as_u64()).unwrap_or(0),
                disc: audio.get("disc").and_then(|v| v.as_u64()).unwrap_or(0),
                duration: audio.get("duration").and_then(|v| v.as_u64()).unwrap_or(0),
                bitrate: audio.get("bitrate").and_then(|v| v.as_u64()),
                sample_rate: audio.get("sample_rate").and_then(|v| v.as_u64()),
                modified: audio.get("modified").and_then(|v| v.as_u64()).unwrap_or(0),
                created: audio.get("created").and_then(|v| v.as_u64()).unwrap_or(0),
                by: audio.get("by").and_then(|v| v.as_str()).map(String::from),
                file_size: audio.get("size").and_then(|v| v.as_u64()).unwrap_or(0),
                valid: audio.get("valid").and_then(|v| v.as_bool()).unwrap_or(true),
            });
        }
        result.push(ParsedFolder {
            path: folder_path.to_string(),
            modified,
            latest,
            audios: parsed_audios,
        });
    }
    Ok(result)
}

struct StoredAudioStats {
    path: String,
    media_id: Option<String>,
    metadata_key: Option<String>,
    play_count: i64,
    modified: i64,
}

fn load_stored_audio_stats(tx: &Transaction) -> Result<Vec<StoredAudioStats>> {
    let mut stmt =
        tx.prepare("SELECT path, media_id, metadata_key, play_count, modified FROM audios")?;
    let rows = stmt.query_map([], |row| {
        Ok(StoredAudioStats {
            path: row.get(0)?,
            media_id: row.get(1)?,
            metadata_key: row.get(2)?,
            play_count: row.get(3)?,
            modified: row.get(4)?,
        })
    })?;
    Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
}

fn write_index_value_to_sqlite(index_dir: &Path, index: &serde_json::Value) -> Result<()> {
    let stopwatch = Instant::now();
    let folders = index
        .get("folders")
        .and_then(|v| v.as_array())
        .ok_or_else(|| anyhow!("missing folders"))?;

    let version = index.get("version").and_then(|v| v.as_u64()).unwrap_or(0);
    let (index_modified, index_size) = index_source_signature(index_dir)?;

    let parsed_folders = parse_index_folders(folders)?;

    let mut current_audio_paths = HashSet::new();
    let mut current_audio_exact_paths = HashSet::new();
    let mut current_folder_paths = HashSet::new();
    for folder in &parsed_folders {
        current_folder_paths.insert(folder.path.clone());
        for audio in &folder.audios {
            if !current_audio_exact_paths.insert(audio.path.clone()) {
                return Err(anyhow!("duplicate audio path"));
            }
            current_audio_paths.insert(audio.path_key.clone());
        }
    }

    let mut conn = open_connection(index_dir)?;
    init_schema(&conn)?;

    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;

    let stored_folder_paths = {
        let mut stmt = tx.prepare("SELECT path FROM folders")?;
        let rows = stmt.query_map([], |row| row.get::<_, String>(0))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()?
    };

    let stored_stats = load_stored_audio_stats(&tx)?;

    let mut play_count_by_path = HashMap::<String, i64>::new();
    let mut orphan_counts_by_media_id = HashMap::<String, Vec<i64>>::new();
    let mut orphan_counts_by_metadata_key = HashMap::<String, Vec<i64>>::new();
    let mut stored_identities = HashMap::<String, (AudioIdentity, u64)>::new();
    let mut stale_audio_paths = Vec::new();
    for stat in &stored_stats {
        let path_key = path_lookup_key(&stat.path);
        play_count_by_path
            .entry(path_key.clone())
            .and_modify(|count: &mut i64| *count = (*count).max(stat.play_count))
            .or_insert(stat.play_count);
        if !current_audio_exact_paths.contains(&stat.path) {
            stale_audio_paths.push(stat.path.clone());
        }
        if !current_audio_paths.contains(&path_key) {
            if let Some(media_id) = stat.media_id.as_ref() {
                orphan_counts_by_media_id
                    .entry(media_id.clone())
                    .or_default()
                    .push(stat.play_count);
            }
            if let Some(metadata_key) = stat.metadata_key.as_ref() {
                orphan_counts_by_metadata_key
                    .entry(metadata_key.clone())
                    .or_default()
                    .push(stat.play_count);
            }
        }
        stored_identities.insert(
            stat.path.clone(),
            (
                AudioIdentity {
                    media_id: stat.media_id.clone(),
                    metadata_key: stat.metadata_key.clone(),
                },
                (stat.modified.max(0) as u64),
            ),
        );
    }
    let stale_folder_paths: Vec<String> = stored_folder_paths
        .into_iter()
        .filter(|path| !current_folder_paths.contains(path))
        .collect();

    let mut identities = HashMap::new();
    let mut current_media_id_counts = HashMap::new();
    let mut current_metadata_key_counts = HashMap::new();
    let mut reused_media_ids = 0_usize;
    let mut refreshed_media_ids = 0_usize;
    for folder in &parsed_folders {
        for audio in &folder.audios {
            let media_id = match stored_identities.get(&audio.path) {
                Some((identity, stored_modified)) if *stored_modified == audio.modified => {
                    reused_media_ids += 1;
                    identity.media_id.clone()
                }
                _ => {
                    refreshed_media_ids += 1;
                    stable_file_id(Path::new(&audio.path))
                }
            };
            let identity = AudioIdentity {
                media_id,
                metadata_key: Some(metadata_match_key(
                    Path::new(&audio.path),
                    &audio.title,
                    &audio.artist,
                    &audio.album,
                    audio.album_artist.as_deref(),
                    audio.track,
                    audio.duration,
                    audio.bitrate,
                    audio.sample_rate,
                )),
            };
            if let Some(media_id) = identity.media_id.as_ref() {
                *current_media_id_counts.entry(media_id.clone()).or_default() += 1;
            }
            if let Some(metadata_key) = identity.metadata_key.as_ref() {
                *current_metadata_key_counts
                    .entry(metadata_key.clone())
                    .or_default() += 1;
            }
            identities.insert(audio.path_key.clone(), identity);
        }
    }

    let mut meta_changes = 0_usize;
    let mut meta_stmt = tx.prepare(
        "INSERT INTO meta(key, value) VALUES(?1, ?2)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value
         WHERE meta.value IS NOT excluded.value",
    )?;
    meta_changes += meta_stmt.execute(params!["version", version.to_string()])?;
    meta_changes +=
        meta_stmt.execute(params!["index_source_modified", index_modified.to_string()])?;
    meta_changes += meta_stmt.execute(params!["index_source_size", index_size.to_string()])?;
    let roots_json = serde_json::to_string(index.get("roots").unwrap_or(&serde_json::Value::Null))?;
    meta_changes += meta_stmt.execute(params!["roots", roots_json])?;
    drop(meta_stmt);

    let mut folder_changes = 0_usize;
    let mut audio_changes = 0_usize;
    {
        let mut folder_stmt = tx.prepare(
            "INSERT INTO folders(path, modified, latest) VALUES(?1, ?2, ?3)
             ON CONFLICT(path) DO UPDATE SET
               modified = excluded.modified,
               latest = excluded.latest
             WHERE folders.modified IS NOT excluded.modified
                OR folders.latest IS NOT excluded.latest",
        )?;
        let mut audio_stmt = tx.prepare(
            "INSERT INTO audios(path, folder_path, title, artist, album, album_artist, genre, year, composer, bpm, track, disc, duration, bitrate, sample_rate, modified, created, by, play_count, media_id, metadata_key, file_size, valid, hidden)
             VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23, 0)
             ON CONFLICT(path) DO UPDATE SET
                folder_path = excluded.folder_path,
                title = excluded.title,
                artist = excluded.artist,
                album = excluded.album,
                album_artist = excluded.album_artist,
                genre = excluded.genre,
                year = excluded.year,
                composer = excluded.composer,
                bpm = excluded.bpm,
                track = excluded.track,
               disc = excluded.disc,
               duration = excluded.duration,
               bitrate = excluded.bitrate,
               sample_rate = excluded.sample_rate,
               modified = excluded.modified,
               created = excluded.created,
               by = excluded.by,
               play_count = excluded.play_count,
               media_id = excluded.media_id,
               metadata_key = excluded.metadata_key,
               file_size = excluded.file_size,
               valid = excluded.valid
             WHERE audios.folder_path IS NOT excluded.folder_path
                OR audios.title IS NOT excluded.title
                 OR audios.artist IS NOT excluded.artist
                 OR audios.album IS NOT excluded.album
                 OR audios.album_artist IS NOT excluded.album_artist
                 OR audios.genre IS NOT excluded.genre
                 OR audios.year IS NOT excluded.year
                 OR audios.composer IS NOT excluded.composer
                 OR audios.bpm IS NOT excluded.bpm
                 OR audios.track IS NOT excluded.track
                OR audios.disc IS NOT excluded.disc
                OR audios.duration IS NOT excluded.duration
                OR audios.bitrate IS NOT excluded.bitrate
                OR audios.sample_rate IS NOT excluded.sample_rate
                OR audios.modified IS NOT excluded.modified
                OR audios.created IS NOT excluded.created
                OR audios.by IS NOT excluded.by
                OR audios.play_count IS NOT excluded.play_count
                OR audios.media_id IS NOT excluded.media_id
                OR audios.metadata_key IS NOT excluded.metadata_key
                OR audios.file_size IS NOT excluded.file_size
                OR audios.valid IS NOT excluded.valid",
        )?;

        for folder in &parsed_folders {
            folder_changes += folder_stmt.execute(params![
                folder.path,
                folder.modified as i64,
                folder.latest as i64
            ])?;

            for audio in &folder.audios {
                let path_key = &audio.path_key;
                let identity = identities.get(path_key).cloned().unwrap_or_default();
                let play_count = play_count_by_path
                    .get(path_key)
                    .copied()
                    .or_else(|| {
                        identity.media_id.as_deref().and_then(|media_id| {
                            if current_media_id_counts.get(media_id) == Some(&1) {
                                unique_play_count(&orphan_counts_by_media_id, media_id)
                            } else {
                                None
                            }
                        })
                    })
                    .or_else(|| {
                        identity.metadata_key.as_deref().and_then(|metadata_key| {
                            if current_metadata_key_counts.get(metadata_key) == Some(&1) {
                                unique_play_count(&orphan_counts_by_metadata_key, metadata_key)
                            } else {
                                None
                            }
                        })
                    })
                    .unwrap_or(0);

                audio_changes += audio_stmt.execute(params![
                    audio.path,
                    folder.path,
                    audio.title,
                    audio.artist,
                    audio.album,
                    audio.album_artist,
                    audio.genre,
                    audio.year,
                    audio.composer,
                    audio.bpm,
                    audio.track as i64,
                    audio.disc as i64,
                    audio.duration as i64,
                    audio.bitrate.map(|v| v as i64),
                    audio.sample_rate.map(|v| v as i64),
                    audio.modified as i64,
                    audio.created as i64,
                    audio.by,
                    play_count,
                    identity.media_id,
                    identity.metadata_key,
                    audio.file_size as i64,
                    if audio.valid { 1 } else { 0 },
                ])?;
            }
        }
    }

    let mut removed_audios = 0_usize;
    {
        let mut stmt = tx.prepare("DELETE FROM audios WHERE path = ?1")?;
        for path in &stale_audio_paths {
            removed_audios += stmt.execute(params![path])?;
        }
    }
    let mut removed_folders = 0_usize;
    {
        let mut stmt = tx.prepare("DELETE FROM folders WHERE path = ?1")?;
        for path in &stale_folder_paths {
            removed_folders += stmt.execute(params![path])?;
        }
    }
    let removed_covers = tx.execute(
        "DELETE FROM cover_thumbnails WHERE path NOT IN (SELECT path FROM audios)",
        [],
    )?;

    tx.commit()?;

    conn.execute_batch("PRAGMA optimize;")?;
    log::info!(
        target: "library",
        "[perf] sqlite index sync audios={} changed={} removed={} folders={} changed={} removed={} meta={} coversRemoved={} mediaIdsReused={} mediaIdsRefreshed={} elapsed={}ms",
        current_audio_exact_paths.len(),
        audio_changes,
        removed_audios,
        current_folder_paths.len(),
        folder_changes,
        removed_folders,
        meta_changes,
        removed_covers,
        reused_media_ids,
        refreshed_media_ids,
        stopwatch.elapsed().as_millis(),
    );

    Ok(())
}

pub fn migrate_index_json_to_sqlite(index_path: String) -> Result<()> {
    let index_dir = PathBuf::from(index_path);
    with_index_write_lock(&index_dir, || {
        let index_json_path = index_dir.join("index.json");
        let bytes = std::fs::read(index_json_path)?;
        let index: serde_json::Value = serde_json::from_slice(&bytes)?;
        write_index_value_to_sqlite(&index_dir, &index)
    })
}

pub fn read_index_from_sqlite(index_path: String) -> Result<Vec<IndexFolder>> {
    let index_dir = PathBuf::from(index_path);
    let conn = open_connection(&index_dir)?;
    init_schema(&conn)?;
    ensure_index_source_current(&conn, &index_dir)?;

    let version: Option<String> = conn
        .query_row("SELECT value FROM meta WHERE key = 'version'", [], |row| {
            row.get(0)
        })
        .optional()?;
    if version.is_none() {
        return Err(anyhow!("sqlite index not initialized"));
    }

    let mut folders = Vec::new();
    {
        let mut stmt = conn.prepare("SELECT path, modified, latest FROM folders ORDER BY path")?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let path: String = row.get(0)?;
            let modified: i64 = row.get(1)?;
            let latest: i64 = row.get(2)?;
            folders.push(IndexFolder {
                path,
                modified: modified.max(0) as u64,
                latest: latest.max(0) as u64,
                audios: Vec::new(),
            });
        }
    }

    let mut folder_index = 0;
    {
        let mut stmt = conn.prepare(
            "SELECT folder_path, title, artist, album, album_artist, track, disc, duration, bitrate, sample_rate, path, modified, created, by, play_count
             FROM audios WHERE valid != 0 AND hidden = 0 ORDER BY folder_path, path",
        )?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let folder_path: String = row.get(0)?;
            let title: String = row.get(1)?;
            let artist: String = row.get(2)?;
            let album: String = row.get(3)?;
            let album_artist: Option<String> = row.get(4)?;
            let track: Option<i64> = row.get(5)?;
            let disc: Option<i64> = row.get(6)?;
            let duration: i64 = row.get(7)?;
            let bitrate: Option<i64> = row.get(8)?;
            let sample_rate: Option<i64> = row.get(9)?;
            let path: String = row.get(10)?;
            let modified: i64 = row.get(11)?;
            let created: i64 = row.get(12)?;
            let by: Option<String> = row.get(13)?;
            let play_count: i64 = row.get(14)?;

            let audio = IndexAudio {
                title,
                artist,
                album,
                album_artist,
                track: track.unwrap_or(0).max(0) as u32,
                disc: disc.unwrap_or(0).max(0) as u32,
                duration: duration.max(0) as u64,
                bitrate: bitrate.map(|v| v.max(0) as u32),
                sample_rate: sample_rate.map(|v| v.max(0) as u32),
                path,
                modified: modified.max(0) as u64,
                created: created.max(0) as u64,
                by,
                play_count,
            };

            while folder_index < folders.len()
                && folders[folder_index].path.as_str() < folder_path.as_str()
            {
                folder_index += 1;
            }
            if folder_index < folders.len() && folders[folder_index].path == folder_path {
                folders[folder_index].audios.push(audio);
            }
        }
    }

    Ok(folders)
}

/// 批量设置曲库条目的隐藏标记；被隐藏的路径不再出现在正常曲库读取中。
pub fn set_audios_hidden(
    index_path: String,
    paths: Vec<String>,
    hidden: bool,
) -> Result<(), String> {
    if paths.is_empty() {
        return Ok(());
    }
    let index_dir = PathBuf::from(index_path);
    let mut conn = open_connection(&index_dir).map_err(|e| e.to_string())?;
    init_schema(&conn).map_err(|e| e.to_string())?;
    let tx = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(|e| e.to_string())?;
    let mut stmt = tx
        .prepare("UPDATE audios SET hidden = ?1 WHERE path = ?2")
        .map_err(|e| e.to_string())?;
    for path in &paths {
        stmt.execute(params![hidden as i64, path])
            .map_err(|e| e.to_string())?;
    }
    drop(stmt);
    tx.commit().map_err(|e| e.to_string())?;
    Ok(())
}

/// 读取被隐藏的曲目，平铺返回，按文件夹与路径排序。
pub fn read_hidden_audios(index_path: String) -> Result<Vec<IndexAudio>, String> {
    let index_dir = PathBuf::from(index_path);
    let conn = open_connection(&index_dir).map_err(|e| e.to_string())?;
    init_schema(&conn).map_err(|e| e.to_string())?;
    let mut stmt = conn
        .prepare(
            "SELECT folder_path, title, artist, album, album_artist, track, disc, duration, bitrate, sample_rate, path, modified, created, by, play_count
             FROM audios WHERE hidden != 0 ORDER BY folder_path, path",
        )
        .map_err(|e| e.to_string())?;
    let mut rows = stmt.query([]).map_err(|e| e.to_string())?;
    let mut result = Vec::new();
    while let Some(row) = rows.next().map_err(|e| e.to_string())? {
        let track: Option<i64> = row.get(5).map_err(|e| e.to_string())?;
        let disc: Option<i64> = row.get(6).map_err(|e| e.to_string())?;
        let _folder_path: String = row.get(0).map_err(|e| e.to_string())?;
        result.push(IndexAudio {
            title: row.get(1).map_err(|e| e.to_string())?,
            artist: row.get(2).map_err(|e| e.to_string())?,
            album: row.get(3).map_err(|e| e.to_string())?,
            album_artist: row.get(4).map_err(|e| e.to_string())?,
            track: track.unwrap_or(0).max(0) as u32,
            disc: disc.unwrap_or(0).max(0) as u32,
            duration: row.get::<_, i64>(7).map_err(|e| e.to_string())?.max(0) as u64,
            bitrate: row
                .get::<_, Option<i64>>(8)
                .map_err(|e| e.to_string())?
                .map(|v| v.max(0) as u32),
            sample_rate: row
                .get::<_, Option<i64>>(9)
                .map_err(|e| e.to_string())?
                .map(|v| v.max(0) as u32),
            path: row.get(10).map_err(|e| e.to_string())?,
            modified: row.get::<_, i64>(11).map_err(|e| e.to_string())?.max(0) as u64,
            created: row.get::<_, i64>(12).map_err(|e| e.to_string())?.max(0) as u64,
            by: row.get(13).map_err(|e| e.to_string())?,
            play_count: row.get(14).map_err(|e| e.to_string())?,
        });
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_dir(label: &str) -> PathBuf {
        let base = std::env::temp_dir().join(format!(
            "pure_music_{}_{}_{}",
            label,
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&base).unwrap();
        base
    }

    fn test_audio(path: &Path) -> serde_json::Value {
        serde_json::json!({
            "title": "Track",
            "artist": "Artist",
            "album": "Album",
            "album_artist": "Artist",
            "genre": "Rock",
            "year": "2024",
            "composer": "Composer",
            "bpm": "128",
            "track": 1,
            "disc": 1,
            "duration": 180,
            "bitrate": 320,
            "sample_rate": 44100,
            "path": path.to_string_lossy(),
            "modified": 4,
            "created": 5,
            "by": "Lofty"
        })
    }

    fn test_index(folder: &Path, audios: Vec<serde_json::Value>) -> serde_json::Value {
        serde_json::json!({
            "version": 110,
            "folders": [{
                "path": folder.to_string_lossy(),
                "modified": 1,
                "latest": 2,
                "audios": audios
            }]
        })
    }

    fn sync_test_index(base: &Path, index: &serde_json::Value) {
        write_index_snapshot(base, index).unwrap();
    }

    #[test]
    fn roundtrip_index() {
        let base = std::env::temp_dir().join(format!(
            "pure_music_test_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_millis()
        ));
        std::fs::create_dir_all(&base).unwrap();

        let index = serde_json::json!({
            "version": 110,
            "folders": [{
                "path": "C:\\\\Music",
                "modified": 1,
                "latest": 2,
                "audios": [{
                    "title": "t",
                    "artist": "a",
                    "album": "al",
                    "album_artist": null,
                    "genre": "Rock",
                    "year": "2024",
                    "composer": "Composer",
                    "bpm": "128",
                    "track": 0,
                    "disc": 2,
                    "duration": 3,
                    "bitrate": 320,
                    "sample_rate": 44100,
                    "path": "C:\\\\Music\\\\t.mp3",
                    "modified": 4,
                    "created": 5,
                    "by": "Lofty"
                }]
            }]
        });
        std::fs::write(base.join("index.json"), index.to_string()).unwrap();

        migrate_index_json_to_sqlite(base.to_string_lossy().to_string()).unwrap();
        let folders = read_index_from_sqlite(base.to_string_lossy().to_string()).unwrap();

        assert_eq!(folders.len(), 1);
        assert_eq!(folders[0].audios.len(), 1);
        assert_eq!(folders[0].audios[0].title, "t");
        assert_eq!(folders[0].audios[0].disc, 2);
        let conn = open_raw_connection(&sqlite_path(&base)).unwrap();
        let catalog_tags = conn
            .query_row("SELECT genre, year, composer, bpm FROM audios", [], |row| {
                Ok((
                    row.get::<_, Option<String>>(0)?,
                    row.get::<_, Option<String>>(1)?,
                    row.get::<_, Option<String>>(2)?,
                    row.get::<_, Option<String>>(3)?,
                ))
            })
            .unwrap();
        assert_eq!(
            catalog_tags,
            (
                Some("Rock".to_string()),
                Some("2024".to_string()),
                Some("Composer".to_string()),
                Some("128".to_string()),
            )
        );
        drop(conn);
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn init_schema_adds_catalog_tag_columns_to_existing_database() {
        let base = test_dir("catalog_tag_schema_migration");
        let conn = open_raw_connection(&sqlite_path(&base)).unwrap();
        conn.execute_batch(
            "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
             CREATE TABLE audios (
               path TEXT PRIMARY KEY,
               folder_path TEXT NOT NULL,
               title TEXT NOT NULL,
               artist TEXT NOT NULL,
               album TEXT NOT NULL,
               album_artist TEXT,
               track INTEGER,
               disc INTEGER,
               duration INTEGER NOT NULL,
               bitrate INTEGER,
               sample_rate INTEGER,
               modified INTEGER NOT NULL,
               created INTEGER NOT NULL,
               by TEXT,
               play_count INTEGER NOT NULL DEFAULT 0,
               media_id TEXT,
               metadata_key TEXT,
               file_size INTEGER NOT NULL DEFAULT 0,
               valid INTEGER NOT NULL DEFAULT 1,
               hidden INTEGER NOT NULL DEFAULT 0
             );",
        )
        .unwrap();

        init_schema(&conn).unwrap();

        for column in ["genre", "year", "composer", "bpm"] {
            assert!(
                conn.prepare(&format!("SELECT {column} FROM audios LIMIT 1"))
                    .is_ok(),
                "missing migrated column {column}",
            );
            let index_name = format!("idx_audios_{column}");
            let exists: i64 = conn
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?1)",
                    params![index_name],
                    |row| row.get(0),
                )
                .unwrap();
            assert_eq!(exists, 1, "missing index for {column}");
        }

        drop(conn);
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn legacy_rebuild_accepts_database_without_catalog_tag_columns() {
        let base = test_dir("legacy_catalog_tag_rebuild");
        let legacy_path = legacy_sqlite_path(&base);
        let legacy = open_raw_connection(&legacy_path).unwrap();
        legacy
            .execute_batch(
                "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                 CREATE TABLE folders (
                   path TEXT PRIMARY KEY,
                   modified INTEGER NOT NULL,
                   latest INTEGER NOT NULL
                 );
                 CREATE TABLE audios (
                   path TEXT PRIMARY KEY,
                   folder_path TEXT NOT NULL,
                   title TEXT NOT NULL,
                   artist TEXT NOT NULL,
                   album TEXT NOT NULL,
                   album_artist TEXT,
                   track INTEGER,
                   disc INTEGER,
                   duration INTEGER NOT NULL,
                   bitrate INTEGER,
                   sample_rate INTEGER,
                   modified INTEGER NOT NULL,
                   created INTEGER NOT NULL,
                   by TEXT,
                   play_count INTEGER NOT NULL DEFAULT 0,
                   media_id TEXT,
                   metadata_key TEXT
                 );
                 INSERT INTO folders(path, modified, latest)
                   VALUES('C:/Music', 1, 2);
                 INSERT INTO audios(
                   path, folder_path, title, artist, album, album_artist, track, disc,
                   duration, bitrate, sample_rate, modified, created, by, play_count,
                   media_id, metadata_key
                 ) VALUES(
                   'C:/Music/track.flac', 'C:/Music', 'Track', 'Artist', 'Album', NULL, 1, 1,
                   180, 320, 44100, 4, 5, 'Lofty', 0, NULL, NULL
                 );",
            )
            .unwrap();
        drop(legacy);

        rebuild_database_from_legacy(&base).unwrap();

        let conn = open_raw_connection(&sqlite_path(&base)).unwrap();
        let catalog_tags = conn
            .query_row("SELECT genre, year, composer, bpm FROM audios", [], |row| {
                Ok((
                    row.get::<_, Option<String>>(0)?,
                    row.get::<_, Option<String>>(1)?,
                    row.get::<_, Option<String>>(2)?,
                    row.get::<_, Option<String>>(3)?,
                ))
            })
            .unwrap();
        assert_eq!(catalog_tags, (None, None, None, None));

        drop(conn);
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn current_index_snapshot_requires_matching_json_signature() {
        let base = test_dir("index_snapshot_signature");
        let index = test_index(&base, vec![test_audio(&base.join("track.flac"))]);
        std::fs::write(base.join("index.json"), index.to_string()).unwrap();
        migrate_index_json_to_sqlite(base.to_string_lossy().to_string()).unwrap();

        let snapshot = read_current_index_snapshot(&base).unwrap().unwrap();
        assert_eq!(snapshot.version, 110);
        assert_eq!(snapshot.folders.len(), 1);
        assert_eq!(snapshot.folders[0].path, base.to_string_lossy());

        let mut file = std::fs::OpenOptions::new()
            .append(true)
            .open(base.join("index.json"))
            .unwrap();
        std::io::Write::write_all(&mut file, b" ").unwrap();
        drop(file);
        assert!(read_current_index_snapshot(&base).unwrap().is_none());
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn sqlite_read_requires_matching_json_signature() {
        let base = test_dir("sqlite_read_signature");
        let index = test_index(&base, vec![test_audio(&base.join("track.flac"))]);
        sync_test_index(&base, &index);
        assert_eq!(
            read_index_from_sqlite(base.to_string_lossy().to_string())
                .unwrap()
                .len(),
            1
        );

        let mut changed = index;
        changed["folders"][0]["audios"][0]["title"] = serde_json::json!("Changed");
        write_index_json(&base, &changed).unwrap();
        assert!(read_index_from_sqlite(base.to_string_lossy().to_string()).is_err());
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn failed_atomic_replace_keeps_previous_index() {
        let base = test_dir("atomic_index_replace");
        let index_path = base.join("index.json");
        std::fs::write(&index_path, b"old index").unwrap();
        let error = atomic_write_with_replace(&index_path, b"new index", |_, _| {
            Err(io::Error::new(io::ErrorKind::PermissionDenied, "blocked"))
        })
        .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::PermissionDenied);
        assert_eq!(std::fs::read(&index_path).unwrap(), b"old index");
        assert_eq!(
            std::fs::read_dir(&base).unwrap().count(),
            1,
            "temporary index file should be removed"
        );
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn index_write_lock_covers_json_and_sqlite_sync() {
        let base = test_dir("serialized_index_write");
        let index = test_index(&base, vec![test_audio(&base.join("track.flac"))]);
        let (json_written_tx, json_written_rx) = std::sync::mpsc::channel();
        let (continue_tx, continue_rx) = std::sync::mpsc::channel();
        let writer_base = base.clone();
        let writer = std::thread::spawn(move || {
            write_index_snapshot_with(&writer_base, &index, || {
                json_written_tx.send(()).unwrap();
                continue_rx.recv().unwrap();
            })
            .unwrap();
        });

        json_written_rx.recv().unwrap();
        let lock_is_held = matches!(
            library_access(&base).unwrap().index_write.try_lock(),
            Err(std::sync::TryLockError::WouldBlock)
        );
        continue_tx.send(()).unwrap();
        writer.join().unwrap();

        assert!(lock_is_held);
        assert_eq!(
            read_index_from_sqlite(base.to_string_lossy().to_string())
                .unwrap()
                .len(),
            1
        );
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn sqlite_sync_requires_the_source_index() {
        let base = test_dir("sqlite_sync_source");
        let index = test_index(&base, Vec::new());
        assert!(write_index_value_to_sqlite(&base, &index).is_err());
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn failed_sqlite_sync_keeps_old_rows_hidden() {
        let base = test_dir("sqlite_sync_failure");
        let audio_path = base.join("track.flac");
        std::fs::write(&audio_path, [1, 2, 3, 4]).unwrap();
        let mut index = test_index(&base, vec![test_audio(&audio_path)]);
        sync_test_index(&base, &index);
        let conn = open_connection(&base).unwrap();
        conn.execute_batch(
            "CREATE TRIGGER reject_audio_update BEFORE UPDATE OF title ON audios
               BEGIN SELECT RAISE(FAIL, 'blocked'); END;",
        )
        .unwrap();
        drop(conn);

        index["folders"][0]["audios"][0]["title"] = serde_json::json!("Changed");
        write_index_json(&base, &index).unwrap();
        assert!(write_index_value_to_sqlite(&base, &index).is_err());
        let conn = open_raw_connection(&sqlite_path(&base)).unwrap();
        assert_eq!(
            conn.query_row("SELECT title FROM audios", [], |row| row
                .get::<_, String>(0))
                .unwrap(),
            "Track"
        );
        drop(conn);
        assert!(read_index_from_sqlite(base.to_string_lossy().to_string()).is_err());
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn cover_thumbnail_uses_source_signature() {
        let base = std::env::temp_dir().join(format!(
            "pure_music_cover_cache_test_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_millis()
        ));
        std::fs::create_dir_all(&base).unwrap();
        let conn = open_connection(&base).unwrap();
        init_schema(&conn).unwrap();

        write_cover_thumbnail(&conn, "track.flac", 48, 48, 10, 20, &[1, 2, 3]).unwrap();
        assert_eq!(
            read_cover_thumbnail(&conn, "track.flac", 48, 48, 10, 20).unwrap(),
            Some(vec![1, 2, 3])
        );
        assert_eq!(
            read_cover_thumbnail(&conn, "track.flac", 48, 48, 11, 20).unwrap(),
            None
        );
    }

    #[test]
    fn cover_thumbnail_cache_bounds_large_tier() {
        let base = test_dir("large_cover_cache_limit");
        let conn = open_connection(&base).unwrap();
        init_schema(&conn).unwrap();
        for index in 0..(MAX_PERSISTED_LARGE_COVERS + 5) {
            write_cover_thumbnail(
                &conn,
                &format!("track-{index}.flac"),
                630,
                630,
                10,
                20,
                &[1, 2, 3],
            )
            .unwrap();
        }

        let count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM cover_thumbnails WHERE width > 320 OR height > 320",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(count, MAX_PERSISTED_LARGE_COVERS);
        assert_eq!(
            read_cover_thumbnail(&conn, "track-0.flac", 630, 630, 10, 20).unwrap(),
            None
        );
        assert_eq!(
            read_cover_thumbnail(
                &conn,
                &format!("track-{}.flac", MAX_PERSISTED_LARGE_COVERS + 4),
                630,
                630,
                10,
                20,
            )
            .unwrap(),
            Some(vec![1, 2, 3])
        );
        drop(conn);
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn oversized_legacy_cover_cache_rebuilds_without_copying_covers() {
        let base = test_dir("legacy_cover_cache_migration");
        let db_path = sqlite_path(&base);
        let conn = open_raw_connection(&db_path).unwrap();
        conn.execute_batch(
            "PRAGMA auto_vacuum = NONE;
             CREATE TABLE legacy_layout_anchor(value INTEGER);",
        )
        .unwrap();
        init_schema(&conn).unwrap();
        assert_eq!(
            conn.pragma_query_value(None, "auto_vacuum", |row| row.get::<_, i64>(0))
                .unwrap(),
            0
        );
        conn.execute("INSERT INTO meta(key, value) VALUES('version', '110')", [])
            .unwrap();
        conn.execute(
            "INSERT INTO folders(path, modified, latest) VALUES('C:/Music', 1, 2)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO audios(
               path, folder_path, title, artist, album, duration, modified, created, play_count
             ) VALUES('C:/Music/track.flac', 'C:/Music', 'Track', 'Artist', 'Album', 180, 4, 5, 7)",
            [],
        )
        .unwrap();
        for index in 0..=MAX_PERSISTED_LARGE_COVERS {
            conn.execute(
                "INSERT INTO cover_thumbnails(
                   path, width, height, source_modified, source_size, last_accessed, png
                 ) VALUES(?1, 630, 630, 10, 20, ?2, ?3)",
                params![format!("track-{index}.flac"), index, [1_u8, 2, 3]],
            )
            .unwrap();
        }
        drop(conn);

        let conn = open_connection(&base).unwrap();
        assert_eq!(
            conn.pragma_query_value(None, "auto_vacuum", |row| row.get::<_, i64>(0))
                .unwrap(),
            2
        );
        assert!(has_database_layout_marker(&conn).unwrap());
        assert_eq!(
            conn.query_row("SELECT COUNT(*) FROM cover_thumbnails", [], |row| row
                .get::<_, i64>(0))
                .unwrap(),
            0
        );
        assert_eq!(
            conn.query_row(
                "SELECT play_count FROM audios WHERE path = 'C:/Music/track.flac'",
                [],
                |row| row.get::<_, i64>(0),
            )
            .unwrap(),
            7
        );
        drop(conn);
        assert!(!legacy_sqlite_path(&base).exists());
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn identical_index_sync_does_not_rewrite_library_rows() {
        let base = test_dir("incremental_index_sync");
        let audio_path = base.join("track.flac");
        std::fs::write(&audio_path, [1, 2, 3, 4]).unwrap();
        let index = test_index(&base, vec![test_audio(&audio_path)]);
        sync_test_index(&base, &index);
        std::fs::remove_file(&audio_path).unwrap();

        let conn = open_connection(&base).unwrap();
        conn.execute_batch(
            "CREATE TABLE sync_audit(kind TEXT NOT NULL);
             CREATE TRIGGER audit_folder_insert AFTER INSERT ON folders
               BEGIN INSERT INTO sync_audit(kind) VALUES('folder_insert'); END;
             CREATE TRIGGER audit_folder_update AFTER UPDATE ON folders
               BEGIN INSERT INTO sync_audit(kind) VALUES('folder_update'); END;
             CREATE TRIGGER audit_folder_delete AFTER DELETE ON folders
               BEGIN INSERT INTO sync_audit(kind) VALUES('folder_delete'); END;
             CREATE TRIGGER audit_audio_insert AFTER INSERT ON audios
               BEGIN INSERT INTO sync_audit(kind) VALUES('audio_insert'); END;
             CREATE TRIGGER audit_audio_update AFTER UPDATE ON audios
               BEGIN INSERT INTO sync_audit(kind) VALUES('audio_update'); END;
             CREATE TRIGGER audit_audio_delete AFTER DELETE ON audios
               BEGIN INSERT INTO sync_audit(kind) VALUES('audio_delete'); END;",
        )
        .unwrap();
        drop(conn);

        sync_test_index(&base, &index);
        let conn = open_connection(&base).unwrap();
        assert_eq!(
            conn.query_row("SELECT COUNT(*) FROM sync_audit", [], |row| {
                row.get::<_, i64>(0)
            })
            .unwrap(),
            0
        );
        drop(conn);

        let mut changed = index;
        changed["folders"][0]["audios"][0]["title"] = serde_json::json!("Changed");
        sync_test_index(&base, &changed);
        let conn = open_connection(&base).unwrap();
        assert_eq!(
            conn.query_row("SELECT COUNT(*) FROM sync_audit", [], |row| {
                row.get::<_, i64>(0)
            })
            .unwrap(),
            1
        );
        drop(conn);
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn play_count_survives_file_rename() {
        let base = test_dir("play_count_rename");
        let old_path = base.join("old.flac");
        let new_path = base.join("renamed.flac");
        std::fs::write(&old_path, [1, 2, 3, 4]).unwrap();
        sync_test_index(&base, &test_index(&base, vec![test_audio(&old_path)]));
        increment_play_count(
            base.to_string_lossy().to_string(),
            old_path.to_string_lossy().to_string(),
        )
        .unwrap();

        std::fs::rename(&old_path, &new_path).unwrap();
        sync_test_index(&base, &test_index(&base, vec![test_audio(&new_path)]));

        assert_eq!(
            get_play_count(
                base.to_string_lossy().to_string(),
                new_path.to_string_lossy().to_string(),
            )
            .unwrap(),
            1
        );
        assert!(get_play_count(
            base.to_string_lossy().to_string(),
            old_path.to_string_lossy().to_string(),
        )
        .is_err());
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn play_count_survives_unique_metadata_match() {
        let base = test_dir("play_count_metadata");
        let moved_dir = base.join("moved");
        std::fs::create_dir_all(&moved_dir).unwrap();
        let old_path = base.join("old.flac");
        let new_path = moved_dir.join("new.flac");
        std::fs::write(&old_path, [1, 2, 3, 4]).unwrap();
        std::fs::write(&new_path, [1, 2, 3, 4]).unwrap();
        sync_test_index(&base, &test_index(&base, vec![test_audio(&old_path)]));
        increment_play_count(
            base.to_string_lossy().to_string(),
            old_path.to_string_lossy().to_string(),
        )
        .unwrap();

        sync_test_index(&base, &test_index(&moved_dir, vec![test_audio(&new_path)]));

        assert_eq!(
            get_play_count(
                base.to_string_lossy().to_string(),
                new_path.to_string_lossy().to_string(),
            )
            .unwrap(),
            1
        );
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn ambiguous_metadata_does_not_duplicate_play_count() {
        let base = test_dir("play_count_ambiguous");
        let old_path = base.join("old.flac");
        let first_path = base.join("first.flac");
        let second_path = base.join("second.flac");
        for path in [&old_path, &first_path, &second_path] {
            std::fs::write(path, [1, 2, 3, 4]).unwrap();
        }
        sync_test_index(&base, &test_index(&base, vec![test_audio(&old_path)]));
        increment_play_count(
            base.to_string_lossy().to_string(),
            old_path.to_string_lossy().to_string(),
        )
        .unwrap();

        sync_test_index(
            &base,
            &test_index(
                &base,
                vec![test_audio(&first_path), test_audio(&second_path)],
            ),
        );

        assert_eq!(
            get_play_count(
                base.to_string_lossy().to_string(),
                first_path.to_string_lossy().to_string(),
            )
            .unwrap(),
            0
        );
        assert_eq!(
            get_play_count(
                base.to_string_lossy().to_string(),
                second_path.to_string_lossy().to_string(),
            )
            .unwrap(),
            0
        );
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn backup_play_count_import_matches_unique_metadata() {
        let base = test_dir("play_count_backup_metadata");
        let old_path = base.join("old.flac");
        let new_path = base.join("new.flac");
        std::fs::write(&new_path, [1, 2, 3, 4]).unwrap();
        sync_test_index(&base, &test_index(&base, vec![test_audio(&new_path)]));

        let imported = import_play_counts(
            base.to_string_lossy().to_string(),
            vec![PlayCountEntry {
                path: old_path.to_string_lossy().to_string(),
                title: "Track".to_string(),
                artist: "Artist".to_string(),
                album: "Album".to_string(),
                play_count: 4,
            }],
            true,
        )
        .unwrap();

        assert_eq!(imported, 1);
        assert_eq!(
            get_play_count(
                base.to_string_lossy().to_string(),
                new_path.to_string_lossy().to_string(),
            )
            .unwrap(),
            4
        );
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn backup_play_count_import_skips_ambiguous_metadata() {
        let base = test_dir("play_count_backup_ambiguous");
        let old_path = base.join("old.flac");
        let first_path = base.join("first.flac");
        let second_path = base.join("second.flac");
        for path in [&first_path, &second_path] {
            std::fs::write(path, [1, 2, 3, 4]).unwrap();
        }
        sync_test_index(
            &base,
            &test_index(
                &base,
                vec![test_audio(&first_path), test_audio(&second_path)],
            ),
        );

        let imported = import_play_counts(
            base.to_string_lossy().to_string(),
            vec![PlayCountEntry {
                path: old_path.to_string_lossy().to_string(),
                title: "Track".to_string(),
                artist: "Artist".to_string(),
                album: "Album".to_string(),
                play_count: 4,
            }],
            true,
        )
        .unwrap();

        assert_eq!(imported, 0);
        assert_eq!(
            get_play_count(
                base.to_string_lossy().to_string(),
                first_path.to_string_lossy().to_string(),
            )
            .unwrap(),
            0
        );
        assert_eq!(
            get_play_count(
                base.to_string_lossy().to_string(),
                second_path.to_string_lossy().to_string(),
            )
            .unwrap(),
            0
        );
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn listen_records_play_history() {
        let base = test_dir("play_history_record");
        let path = base.join("track.flac");
        std::fs::write(&path, [1, 2, 3, 4]).unwrap();
        sync_test_index(&base, &test_index(&base, vec![test_audio(&path)]));
        let index = base.to_string_lossy().to_string();

        increment_play_count(index.clone(), path.to_string_lossy().to_string()).unwrap();

        let history = export_play_history(index.clone()).unwrap();
        assert_eq!(history.len(), 1);
        assert_eq!(history[0].path, path.to_string_lossy().to_string());
        assert!(!history[0].played_at.is_empty());
        assert!(history[0].played_at[0] > 0);
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn play_history_import_merges_without_duplicates() {
        let base = test_dir("play_history_merge");
        let path = base.join("track.flac");
        std::fs::write(&path, [1, 2, 3, 4]).unwrap();
        sync_test_index(&base, &test_index(&base, vec![test_audio(&path)]));
        let index = base.to_string_lossy().to_string();
        increment_play_count(index.clone(), path.to_string_lossy().to_string()).unwrap();
        let exported = export_play_history(index.clone()).unwrap();

        let imported = import_play_history(index.clone(), exported.clone(), true).unwrap();
        assert_eq!(imported, 1);
        let imported_again = import_play_history(index.clone(), exported, false).unwrap();
        assert_eq!(imported_again, 0);
        let history = export_play_history(index.clone()).unwrap();
        assert_eq!(history.len(), 1);
        assert_eq!(history[0].played_at.len(), 1);
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn play_history_keeps_paths_outside_library() {
        let source = test_dir("play_history_src");
        let target = test_dir("play_history_dst");
        let path = source.join("track.flac");
        std::fs::write(&path, [1, 2, 3, 4]).unwrap();
        sync_test_index(&source, &test_index(&source, vec![test_audio(&path)]));
        let source_index = source.to_string_lossy().to_string();
        increment_play_count(source_index.clone(), path.to_string_lossy().to_string()).unwrap();
        let exported = export_play_history(source_index).unwrap();

        // 目标索引曲库里没有这首歌，流水仍应保留，等待同路径重新入库时复活
        let target_index = target.to_string_lossy().to_string();
        import_play_history(target_index.clone(), exported, false).unwrap();
        let history = export_play_history(target_index).unwrap();
        assert_eq!(history.len(), 1);
        assert_eq!(history[0].path, path.to_string_lossy().to_string());

        std::fs::remove_dir_all(source).unwrap();
        std::fs::remove_dir_all(target).unwrap();
    }

    #[test]
    fn play_history_stats_buckets_sum_to_total() {
        let base = test_dir("play_history_stats");
        let path = base.join("track.flac");
        std::fs::write(&path, [1, 2, 3, 4]).unwrap();
        sync_test_index(&base, &test_index(&base, vec![test_audio(&path)]));
        let index = base.to_string_lossy().to_string();

        // 三个固定时间戳：本地日期/小时落在哪里不影响求和断言
        let entries = vec![PlayHistoryEntry {
            path: path.to_string_lossy().to_string(),
            played_at: vec![1_700_000_000, 1_700_003_600, 1_700_086_400],
        }];
        import_play_history(index.clone(), entries, false).unwrap();

        let stats = get_play_history_stats(index.clone(), None, None).unwrap();
        assert_eq!(stats.total, 3);
        assert_eq!(stats.first_at, 1_700_000_000);
        assert_eq!(stats.last_at, 1_700_086_400);
        assert_eq!(stats.earliest_at, 1_700_000_000);
        assert_eq!(stats.hourly.len(), 24);
        assert_eq!(stats.weekday_hourly.len(), 168);
        assert_eq!(stats.hourly.iter().sum::<i64>(), 3);
        assert_eq!(stats.weekday_hourly.iter().sum::<i64>(), 3);
        assert_eq!(stats.daily.iter().map(|d| d.count).sum::<i64>(), 3);
        // daily 按日期升序
        assert!(stats.daily.windows(2).all(|w| w[0].day < w[1].day));

        // since/until 过滤：只统计窗口内的流水，until 不包含
        let windowed = get_play_history_stats(index.clone(), Some(1_700_003_600), None).unwrap();
        assert_eq!(windowed.total, 2);
        assert_eq!(windowed.first_at, 1_700_003_600);
        assert_eq!(windowed.earliest_at, 1_700_000_000);
        assert_eq!(windowed.hourly.iter().sum::<i64>(), 2);

        let bounded =
            get_play_history_stats(index.clone(), Some(1_700_000_000), Some(1_700_086_400))
                .unwrap();
        assert_eq!(bounded.total, 2);
        assert_eq!(bounded.last_at, 1_700_003_600);

        // 清空流水后全为 0 / 空
        let target = get_play_history_stats(index.clone(), None, None).unwrap();
        assert_eq!(target.total, stats.total);
        let _ = import_play_history(index.clone(), vec![], true);
        let empty = get_play_history_stats(index, None, None).unwrap();
        assert_eq!(empty.total, 0);
        assert_eq!(empty.first_at, 0);
        assert_eq!(empty.last_at, 0);
        assert_eq!(empty.earliest_at, 0);
        assert!(empty.daily.is_empty());
        assert_eq!(empty.hourly.iter().sum::<i64>(), 0);
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn invalid_audios_stay_in_sqlite_but_are_hidden_from_library_read() {
        let base = test_dir("soft_invalid_hidden");
        let missing = base.join("gone.flac");
        let present = base.join("keep.flac");
        std::fs::write(&present, [1, 2, 3, 4]).unwrap();
        let mut missing_audio = test_audio(&missing);
        missing_audio["valid"] = serde_json::json!(false);
        missing_audio["size"] = serde_json::json!(4);
        let mut present_audio = test_audio(&present);
        present_audio["valid"] = serde_json::json!(true);
        present_audio["size"] = serde_json::json!(4);
        sync_test_index(
            &base,
            &test_index(&base, vec![missing_audio, present_audio]),
        );

        increment_play_count(
            base.to_string_lossy().to_string(),
            missing.to_string_lossy().to_string(),
        )
        .unwrap();

        let folders = read_index_from_sqlite(base.to_string_lossy().to_string()).unwrap();
        assert_eq!(folders.len(), 1);
        assert_eq!(folders[0].audios.len(), 1);
        assert_eq!(folders[0].audios[0].path, present.to_string_lossy());

        let conn = open_connection(&base).unwrap();
        let stored: i64 = conn
            .query_row("SELECT COUNT(*) FROM audios", [], |row| row.get(0))
            .unwrap();
        let hidden_count: i64 = conn
            .query_row(
                "SELECT play_count FROM audios WHERE path = ?1",
                [missing.to_string_lossy().to_string()],
                |row| row.get(0),
            )
            .unwrap();
        drop(conn);
        assert_eq!(stored, 2);
        assert_eq!(hidden_count, 1);
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn file_size_roundtrips_through_sqlite() {
        let base = test_dir("file_size_roundtrip");
        let path = base.join("track.flac");
        std::fs::write(&path, [1, 2, 3, 4, 5]).unwrap();
        let mut audio = test_audio(&path);
        audio["size"] = serde_json::json!(5);
        sync_test_index(&base, &test_index(&base, vec![audio]));
        let conn = open_connection(&base).unwrap();
        let size: i64 = conn
            .query_row(
                "SELECT file_size FROM audios WHERE path = ?1",
                [path.to_string_lossy().to_string()],
                |row| row.get(0),
            )
            .unwrap();
        drop(conn);
        assert_eq!(size, 5);
        std::fs::remove_dir_all(base).unwrap();
    }
}
