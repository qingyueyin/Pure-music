// 隔离的 profile store。新增 transition_profiles 表，不接入现有 library_db.rs。
// SQL 与文档第 10 节逐项一致；上限由代码和测试保证，不依赖表约束自动保证。

use std::collections::{HashMap, HashSet};
use std::path::{Component, Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use rusqlite::{params, Connection, OptionalExtension, Transaction, TransactionBehavior};
use unicode_normalization::UnicodeNormalization;

use crate::smart_transition::config::PROFILE_SCHEMA_VERSION;
use crate::smart_transition::model::{validate_track_profile, TrackProfile};

pub const MAX_PROFILES: u64 = 10_000;
pub const MAX_PROFILE_BYTES: u64 = 256 * 1024 * 1024;
pub const BLOB_LIMIT_BYTES: usize = 8 * 1024 * 1024;
pub const ACCESS_FLUSH_THRESHOLD: usize = 32;
pub const ACCESS_FLUSH_INTERVAL_MS: u64 = 30_000;
const SCHEMA_SQL: &str = "
CREATE TABLE IF NOT EXISTS transition_profiles (
  profile_id INTEGER PRIMARY KEY,
  profile_key TEXT NOT NULL,
  media_id TEXT,
  path TEXT NOT NULL,
  source_modified_ns INTEGER NOT NULL,
  source_size INTEGER NOT NULL CHECK (source_size >= 0),
  analysis_version INTEGER NOT NULL,
  config_hash TEXT NOT NULL,
  profile_schema_version INTEGER NOT NULL,
  profile_blob BLOB NOT NULL CHECK (length(profile_blob) <= 8388608),
  profile_bytes INTEGER NOT NULL CHECK (profile_bytes = length(profile_blob)),
  last_accessed_ms INTEGER NOT NULL,
  UNIQUE (
    profile_key,
    source_modified_ns,
    source_size,
    analysis_version,
    profile_schema_version,
    config_hash
  )
);
CREATE INDEX IF NOT EXISTS idx_transition_profiles_lru
ON transition_profiles(last_accessed_ms, profile_id);
CREATE TABLE IF NOT EXISTS transition_profile_meta (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
);
";

/// profile_key 规范化迁移的版本号；写入 transition_profile_meta，避免触碰 user_version。
const PROFILE_KEY_MIGRATION_VERSION: u32 = 1;

#[derive(Debug, Clone, PartialEq)]
pub enum StoreError {
    Busy,
    ReadOnly,
    Corrupt,
    InvalidBlob(String),
    Other(String),
}

fn map_err(e: rusqlite::Error) -> StoreError {
    match e {
        rusqlite::Error::SqliteFailure(f, _) => map_error_code(f.code),
        other => StoreError::Other(other.to_string()),
    }
}

fn map_error_code(code: rusqlite::ErrorCode) -> StoreError {
    match code {
        rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked => StoreError::Busy,
        rusqlite::ErrorCode::ReadOnly => StoreError::ReadOnly,
        rusqlite::ErrorCode::DatabaseCorrupt | rusqlite::ErrorCode::NotADatabase => {
            StoreError::Corrupt
        }
        other => StoreError::Other(format!("sqlite error {other:?}")),
    }
}

/// 缓存键：完整 UNIQUE key 的字段，任一变化即缓存未命中。
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct CacheKey {
    pub profile_key: String,
    pub media_id: Option<String>,
    pub path: String,
    pub source_modified_ns: i64,
    pub source_size: i64,
    pub analysis_version: u32,
    pub config_hash: String,
}

/// profile_key：media:<exact media_id>；缺失时 path:<normalized>。
pub fn normalize_profile_key(media_id: Option<&str>, path: &str) -> String {
    match media_id {
        Some(id) if !id.is_empty() => format!("media:{id}"),
        _ => format!("path:{}", normalize_path(path)),
    }
}

/// 去掉 Windows verbatim（`\\?\`）前缀，不改变其余部分。
/// `fs::canonicalize` 在 Windows 上会加该前缀，同一文件因此出现两种写法；
/// UNC 形式 `\\?\UNC\server\share` 还原为 `\\server\share`。
pub fn strip_verbatim_prefix(path: &str) -> String {
    if let Some(rest) = path.strip_prefix(r"\\?\UNC\") {
        return format!(r"\\{rest}");
    }
    if let Some(rest) = path.strip_prefix(r"\\?\") {
        return rest.to_string();
    }
    if let Some(rest) = path.strip_prefix("//?/UNC/") {
        return format!("//{rest}");
    }
    if let Some(rest) = path.strip_prefix("//?/") {
        return rest.to_string();
    }
    path.to_string()
}

/// Windows 路径规范化：去 verbatim 前缀、绝对化、统一分隔符、去尾分隔符、大小写折叠、NFC。
/// 不解析不存在文件的 symlink。
fn normalize_path(path: &str) -> String {
    if path.is_empty() {
        return String::new();
    }
    let path = strip_verbatim_prefix(path);
    let absolute = if Path::new(&path).is_absolute() {
        PathBuf::from(&path)
    } else {
        std::env::current_dir()
            .map(|current| current.join(&path))
            .unwrap_or_else(|_| PathBuf::from(&path))
    };
    let mut lexical = PathBuf::new();
    for component in absolute.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                lexical.pop();
            }
            _ => lexical.push(component.as_os_str()),
        }
    }
    let unified = lexical.to_string_lossy().replace('\\', "/");
    let nfc: String = unified.nfc().collect();
    let folded: String = nfc.chars().flat_map(char::to_lowercase).collect();
    folded.nfc().collect()
}

pub struct ProfileStore {
    conn: Connection,
    access_set: HashMap<CacheKey, u64>,
    last_flush_ms: u64,
    max_profiles: u64,
    max_profile_bytes: u64,
}

pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

impl ProfileStore {
    pub fn open(path: impl AsRef<Path>) -> Result<Self, StoreError> {
        let conn = Connection::open(path).map_err(map_err)?;
        conn.busy_timeout(Duration::from_secs(5)).map_err(map_err)?;
        let mut store = ProfileStore {
            conn,
            access_set: HashMap::new(),
            last_flush_ms: now_ms(),
            max_profiles: MAX_PROFILES,
            max_profile_bytes: MAX_PROFILE_BYTES,
        };
        store.ensure_schema()?;
        Ok(store)
    }

    pub fn open_in_memory() -> Result<Self, StoreError> {
        let conn = Connection::open_in_memory().map_err(map_err)?;
        conn.busy_timeout(Duration::from_secs(5)).map_err(map_err)?;
        let mut store = ProfileStore {
            conn,
            access_set: HashMap::new(),
            last_flush_ms: now_ms(),
            max_profiles: MAX_PROFILES,
            max_profile_bytes: MAX_PROFILE_BYTES,
        };
        store.ensure_schema()?;
        Ok(store)
    }

    /// 测试专用：内存库 + 自定义淘汰上限。
    #[cfg(test)]
    pub fn open_in_memory_with_limits(
        max_profiles: u64,
        max_profile_bytes: u64,
    ) -> Result<Self, StoreError> {
        let mut store = Self::open_in_memory()?;
        store.max_profiles = max_profiles;
        store.max_profile_bytes = max_profile_bytes;
        Ok(store)
    }

    pub fn ensure_schema(&mut self) -> Result<(), StoreError> {
        // 只建表和索引，不触碰 user_version：主库版本策略属于 Codex 集成范围
        // （任务卡 13.8 停止条件），本模块是隔离的 profile 存储。
        let tx = self.conn.transaction().map_err(map_err)?;
        tx.execute_batch(SCHEMA_SQL).map_err(map_err)?;
        tx.commit().map_err(map_err)?;
        // 一次性键规范化迁移；失败只记日志，不影响启动。
        if let Err(error) = self.migrate_profile_keys() {
            log::warn!(
                target: "smart_transition",
                "profile key migration skipped: {error:?}"
            );
        }
        Ok(())
    }

    /// 按路径解析库内 audios.media_id：先精确匹配 audios.path，失败再按规范化路径扫描。
    /// 表不存在或查询失败返回 Err，由调用方忽略。
    pub fn lookup_media_id_by_path(&self, path: &str) -> Result<Option<String>, StoreError> {
        let exact: Option<String> = self
            .conn
            .query_row(
                "SELECT media_id FROM audios
                 WHERE path = ?1 AND media_id IS NOT NULL AND media_id <> ''",
                [path],
                |row| row.get(0),
            )
            .optional()
            .map_err(map_err)?;
        if exact.is_some() {
            return Ok(exact);
        }
        let target = normalize_path(path);
        let mut stmt = self
            .conn
            .prepare(
                "SELECT path, media_id FROM audios
                 WHERE media_id IS NOT NULL AND media_id <> ''",
            )
            .map_err(map_err)?;
        let mut rows = stmt.query([]).map_err(map_err)?;
        while let Some(row) = rows.next().map_err(map_err)? {
            let candidate: String = row.get(0).map_err(map_err)?;
            if normalize_path(&candidate) == target {
                let media_id: Option<String> = row.get(1).map_err(map_err)?;
                return Ok(media_id.filter(|id| !id.is_empty()));
            }
        }
        Ok(None)
    }

    /// 一次性迁移：把 profile_key/path 规范化到当前写法，UNIQUE 冲突保留最近访问的行。
    /// 版本记录在 transition_profile_meta，不触碰 user_version；成功后才写版本。
    fn migrate_profile_keys(&mut self) -> Result<(), StoreError> {
        let current: Option<String> = self
            .conn
            .query_row(
                "SELECT value FROM transition_profile_meta WHERE key = 'profile_key_migration'",
                [],
                |row| row.get(0),
            )
            .optional()
            .map_err(map_err)?;
        if current
            .as_deref()
            .and_then(|value| value.parse::<u32>().ok())
            .is_some_and(|version| version >= PROFILE_KEY_MIGRATION_VERSION)
        {
            return Ok(());
        }

        struct Row {
            id: i64,
            profile_key: String,
            media_id: Option<String>,
            path: String,
            source_modified_ns: i64,
            source_size: i64,
            analysis_version: i64,
            profile_schema_version: i64,
            config_hash: String,
            blob: Vec<u8>,
            last_accessed_ms: i64,
        }

        let rows = {
            let mut stmt = self
                .conn
                .prepare(
                    "SELECT profile_id, profile_key, media_id, path, source_modified_ns,
                            source_size, analysis_version, profile_schema_version, config_hash,
                            profile_blob, last_accessed_ms
                     FROM transition_profiles",
                )
                .map_err(map_err)?;
            let mapped = stmt
                .query_map([], |row| {
                    Ok(Row {
                        id: row.get(0)?,
                        profile_key: row.get(1)?,
                        media_id: row.get(2)?,
                        path: row.get(3)?,
                        source_modified_ns: row.get(4)?,
                        source_size: row.get(5)?,
                        analysis_version: row.get(6)?,
                        profile_schema_version: row.get(7)?,
                        config_hash: row.get(8)?,
                        blob: row.get(9)?,
                        last_accessed_ms: row.get(10)?,
                    })
                })
                .map_err(map_err)?;
            mapped.collect::<Result<Vec<_>, _>>().map_err(map_err)?
        };

        // 同一个 UNIQUE key 只保留 last_accessed_ms 最大的行；相同则保留 profile_id 较大的。
        let mut keep: HashMap<(String, i64, i64, i64, i64, String), usize> = HashMap::new();
        for (index, row) in rows.iter().enumerate() {
            let group = (
                normalize_profile_key(row.media_id.as_deref(), &row.path),
                row.source_modified_ns,
                row.source_size,
                row.analysis_version,
                row.profile_schema_version,
                row.config_hash.clone(),
            );
            match keep.get(&group).copied() {
                Some(existing)
                    if (rows[existing].last_accessed_ms, rows[existing].id)
                        >= (row.last_accessed_ms, row.id) => {}
                _ => {
                    keep.insert(group, index);
                }
            }
        }
        let winners: HashSet<usize> = keep.into_values().collect();

        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(map_err)?;
        for (index, row) in rows.iter().enumerate() {
            if !winners.contains(&index) {
                tx.execute(
                    "DELETE FROM transition_profiles WHERE profile_id = ?1",
                    [row.id],
                )
                .map_err(map_err)?;
            }
        }
        for index in winners {
            let row = &rows[index];
            let new_key = normalize_profile_key(row.media_id.as_deref(), &row.path);
            let new_path = strip_verbatim_prefix(&row.path);
            if new_key == row.profile_key && new_path == row.path {
                continue;
            }
            // key 变化时同步改写 blob 内的 profile_key，避免下次命中时被判为不匹配。
            let blob = if new_key == row.profile_key {
                row.blob.clone()
            } else {
                match decode_profile_blob(&row.blob) {
                    Ok(mut profile) => {
                        profile.profile_key = new_key.clone();
                        match encode_profile_blob(&profile) {
                            Ok(bytes) => bytes,
                            Err(_) => continue,
                        }
                    }
                    Err(_) => continue,
                }
            };
            tx.execute(
                "UPDATE transition_profiles
                 SET profile_key = ?1, path = ?2, profile_blob = ?3, profile_bytes = ?4
                 WHERE profile_id = ?5",
                params![new_key, new_path, blob, blob.len() as i64, row.id],
            )
            .map_err(map_err)?;
        }
        tx.execute(
            "INSERT INTO transition_profile_meta(key, value)
             VALUES ('profile_key_migration', ?1)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [PROFILE_KEY_MIGRATION_VERSION.to_string()],
        )
        .map_err(map_err)?;
        tx.commit().map_err(map_err)?;
        Ok(())
    }

    /// 严格 lookup：完整 UNIQUE key 匹配 + blob 校验。损坏/不兼容记录删除后返回 miss。
    /// 旧 schema 行只在这一行被读取时按需淘汰，不做全库批量重算。
    pub fn lookup_profile(&mut self, key: &CacheKey) -> Result<Option<TrackProfile>, StoreError> {
        let row: Option<(Vec<u8>, i64, i64)> = self
            .conn
            .query_row(
                "SELECT profile_blob, profile_bytes, profile_schema_version
                 FROM transition_profiles
                 WHERE profile_key = ?1 AND source_modified_ns = ?2 AND source_size = ?3
                   AND analysis_version = ?4 AND profile_schema_version <= ?5 AND config_hash = ?6
                 ORDER BY profile_schema_version DESC LIMIT 1",
                params![
                    key.profile_key,
                    key.source_modified_ns,
                    key.source_size,
                    key.analysis_version as i64,
                    PROFILE_SCHEMA_VERSION as i64,
                    key.config_hash
                ],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()
            .map_err(map_err)?;
        let Some((blob, stored_bytes, stored_schema)) = row else {
            return Ok(None);
        };
        if stored_schema != PROFILE_SCHEMA_VERSION as i64 {
            self.delete_profile_row(key, stored_schema)?;
            return Ok(None);
        }
        let decoded = decode_profile_blob(&blob);
        let ok = stored_bytes >= 0
            && blob.len() == stored_bytes as usize
            && blob.len() <= BLOB_LIMIT_BYTES
            && decoded
                .as_ref()
                .map(|profile| profile_matches_key(profile, key))
                .unwrap_or(false);
        if !ok {
            self.delete_profile(key)?;
            return Ok(None);
        }
        let profile = decoded.expect("checked above");
        let now = now_ms();
        self.access_set.insert(key.clone(), now);
        if self.access_set.len() >= ACCESS_FLUSH_THRESHOLD
            || now.saturating_sub(self.last_flush_ms) >= ACCESS_FLUSH_INTERVAL_MS
        {
            self.flush_accesses()?;
        }
        Ok(Some(profile))
    }

    /// 校验通过后 upsert：BEGIN IMMEDIATE + 完整 UNIQUE key + 事务内淘汰。
    pub fn upsert_profile(
        &mut self,
        key: &CacheKey,
        profile: &TrackProfile,
    ) -> Result<(), StoreError> {
        validate_track_profile(profile).map_err(|e| StoreError::InvalidBlob(e.to_string()))?;
        if profile.profile_key != key.profile_key {
            return Err(StoreError::InvalidBlob(
                "profile_key mismatch with cache key".to_string(),
            ));
        }
        if profile.analysis_version != key.analysis_version
            || profile.config_hash != key.config_hash
        {
            return Err(StoreError::InvalidBlob(
                "profile version or config hash mismatch with cache key".to_string(),
            ));
        }
        let blob = encode_profile_blob(profile)?;
        let (mp, mb) = (self.max_profiles, self.max_profile_bytes);
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(map_err)?;
        tx.execute(
            "INSERT INTO transition_profiles (
                profile_key, media_id, path, source_modified_ns, source_size,
                analysis_version, config_hash, profile_schema_version,
                profile_blob, profile_bytes, last_accessed_ms
             ) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)
             ON CONFLICT(profile_key, source_modified_ns, source_size,
                         analysis_version, profile_schema_version, config_hash)
             DO UPDATE SET media_id=excluded.media_id, path=excluded.path,
                           profile_blob=excluded.profile_blob,
                           profile_bytes=excluded.profile_bytes,
                           last_accessed_ms=excluded.last_accessed_ms",
            params![
                key.profile_key,
                key.media_id,
                key.path,
                key.source_modified_ns,
                key.source_size,
                key.analysis_version as i64,
                key.config_hash,
                PROFILE_SCHEMA_VERSION as i64,
                blob,
                blob.len() as i64,
                now_ms() as i64
            ],
        )
        .map_err(map_err)?;
        // upsert 后该 key 的 pending 访问已由行的 last_accessed 反映，清理内存 access set
        self.access_set.remove(key);
        evict_in_tx(&tx, mp, mb)?;
        tx.commit().map_err(map_err)?;
        Ok(())
    }

    /// 批量更新 last_accessed_ms = max(old, now)，时钟回退不倒退。
    pub fn flush_accesses(&mut self) -> Result<(), StoreError> {
        if self.access_set.is_empty() {
            return Ok(());
        }
        let now = now_ms();
        let pending = std::mem::take(&mut self.access_set);
        let result = (|| {
            let tx = self
                .conn
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(map_err)?;
            {
                let mut stmt = tx
                    .prepare(
                        "UPDATE transition_profiles SET last_accessed_ms = MAX(last_accessed_ms, ?1)
                         WHERE profile_key = ?2 AND source_modified_ns = ?3 AND source_size = ?4
                           AND analysis_version = ?5 AND profile_schema_version = ?6 AND config_hash = ?7",
                    )
                    .map_err(map_err)?;
                for (key, timestamp) in &pending {
                    stmt.execute(params![
                        now.max(*timestamp) as i64,
                        key.profile_key,
                        key.source_modified_ns,
                        key.source_size,
                        key.analysis_version as i64,
                        PROFILE_SCHEMA_VERSION as i64,
                        key.config_hash,
                    ])
                    .map_err(map_err)?;
                }
            }
            tx.commit().map_err(map_err)
        })();
        if let Err(error) = result {
            for (key, timestamp) in pending {
                self.access_set
                    .entry(key)
                    .and_modify(|current| *current = (*current).max(timestamp))
                    .or_insert(timestamp);
            }
            return Err(error);
        }
        self.last_flush_ms = now;
        Ok(())
    }

    /// 超出上限时按 (last_accessed_ms, profile_id) 确定性淘汰。
    pub fn evict_profiles(&mut self) -> Result<usize, StoreError> {
        let (mp, mb) = (self.max_profiles, self.max_profile_bytes);
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(map_err)?;
        let n = evict_in_tx(&tx, mp, mb)?;
        tx.commit().map_err(map_err)?;
        Ok(n)
    }
}

fn evict_in_tx(
    tx: &Transaction<'_>,
    max_profiles: u64,
    max_profile_bytes: u64,
) -> Result<usize, StoreError> {
    let mut evicted = 0usize;
    loop {
        let (count, total): (i64, i64) = tx
            .query_row(
                "SELECT count(*), COALESCE(sum(profile_bytes), 0) FROM transition_profiles",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .map_err(map_err)?;
        if (count as u64) <= max_profiles && (total as u64) <= max_profile_bytes {
            break;
        }
        let to_delete = ((count as u64).saturating_sub(max_profiles)).max(1).min(8) as i64;
        let removed = tx
            .execute(
                "DELETE FROM transition_profiles WHERE profile_id IN (
                    SELECT profile_id FROM transition_profiles
                    ORDER BY last_accessed_ms ASC, profile_id ASC LIMIT ?1
                 )",
                [to_delete],
            )
            .map_err(map_err)?;
        if removed == 0 {
            break;
        }
        evicted += removed;
    }
    Ok(evicted)
}

impl ProfileStore {
    fn delete_profile(&mut self, key: &CacheKey) -> Result<(), StoreError> {
        self.delete_profile_row(key, PROFILE_SCHEMA_VERSION as i64)
    }

    fn delete_profile_row(&mut self, key: &CacheKey, schema_version: i64) -> Result<(), StoreError> {
        self.access_set.remove(key);
        self.conn
            .execute(
                "DELETE FROM transition_profiles
                 WHERE profile_key = ?1 AND source_modified_ns = ?2 AND source_size = ?3
                   AND analysis_version = ?4 AND profile_schema_version = ?5 AND config_hash = ?6",
                params![
                    key.profile_key,
                    key.source_modified_ns,
                    key.source_size,
                    key.analysis_version as i64,
                    schema_version,
                    key.config_hash
                ],
            )
            .map_err(map_err)?;
        Ok(())
    }
}

fn encode_profile_blob(profile: &TrackProfile) -> Result<Vec<u8>, StoreError> {
    let value = serde_json::json!({
        "schemaVersion": PROFILE_SCHEMA_VERSION,
        "profile": profile,
    });
    let bytes = serde_json::to_vec(&value).map_err(|e| StoreError::InvalidBlob(e.to_string()))?;
    if bytes.len() > BLOB_LIMIT_BYTES {
        return Err(StoreError::InvalidBlob(format!(
            "blob {} bytes exceeds limit",
            bytes.len()
        )));
    }
    Ok(bytes)
}

fn decode_profile_blob(blob: &[u8]) -> Result<TrackProfile, StoreError> {
    let value: serde_json::Value =
        serde_json::from_slice(blob).map_err(|e| StoreError::InvalidBlob(format!("json: {e}")))?;
    let schema = value
        .get("schemaVersion")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);
    if schema == 0 || schema > PROFILE_SCHEMA_VERSION as u64 {
        return Err(StoreError::InvalidBlob(format!(
            "schemaVersion {schema} outside 1..={PROFILE_SCHEMA_VERSION}"
        )));
    }
    let profile: TrackProfile =
        serde_json::from_value(value.get("profile").cloned().unwrap_or_default())
            .map_err(|e| StoreError::InvalidBlob(format!("profile: {e}")))?;
    if profile.schema_version as u64 != schema {
        return Err(StoreError::InvalidBlob(format!(
            "profile schema {} != envelope {schema}",
            profile.schema_version
        )));
    }
    validate_track_profile(&profile).map_err(|e| StoreError::InvalidBlob(e.to_string()))?;
    Ok(profile)
}

fn profile_matches_key(profile: &TrackProfile, key: &CacheKey) -> bool {
    profile.profile_key == key.profile_key
        && profile.schema_version == PROFILE_SCHEMA_VERSION
        && profile.analysis_version == key.analysis_version
        && profile.config_hash == key.config_hash
}

impl Drop for ProfileStore {
    fn drop(&mut self) {
        let _ = self.flush_accesses();
    }
}

#[cfg(test)]
impl ProfileStore {
    /// 测试专用：直接执行 SQL。
    pub fn raw_exec(&self, sql: &str) -> Result<(), StoreError> {
        self.conn.execute_batch(sql).map_err(map_err)
    }

    /// 测试专用：查询单值。
    pub fn raw_query<T: rusqlite::types::FromSql>(&self, sql: &str) -> Result<T, StoreError> {
        self.conn.query_row(sql, [], |r| r.get(0)).map_err(map_err)
    }

    pub fn set_last_flush_ms_for_test(&mut self, value: u64) {
        self.last_flush_ms = value;
    }

    /// 测试专用：清掉迁移版本，下一次 ensure_schema 会重新跑迁移。
    pub fn reset_profile_key_migration_for_test(&mut self) {
        let _ = self
            .raw_exec("DELETE FROM transition_profile_meta WHERE key = 'profile_key_migration'");
    }

    pub fn classify_error_code_for_test(code: rusqlite::ErrorCode) -> StoreError {
        map_error_code(code)
    }
}
