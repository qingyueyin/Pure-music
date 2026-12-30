use serde::{Deserialize, Deserializer};
use std::collections::HashSet;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};

// ──────────────────────────────────────────────
// 镜像源配置
// ──────────────────────────────────────────────

static GITHUB_INDEX_URL: &str =
    "https://raw.githubusercontent.com/amll-dev/amll-ttml-db/main/metadata/raw-lyrics-index.jsonl";
static GITHUB_RAW_BASE: &str =
    "https://raw.githubusercontent.com/amll-dev/amll-ttml-db/main/raw-lyrics";
static BIKONOO_INDEX_URL: &str = "https://amlldb.bikonoo.com/metadata/raw-lyrics-index.jsonl";
static BIKONOO_RAW_BASE: &str = "https://amlldb.bikonoo.com/raw-lyrics";
const INDEX_CACHE_MAX_AGE: Duration = Duration::from_secs(24 * 60 * 60);
const INDEX_RETRY_DELAY: Duration = Duration::from_secs(30);
const MAX_INDEX_BYTES: u64 = 64 * 1024 * 1024;
const MAX_TTML_BYTES: u64 = 8 * 1024 * 1024;
const INDEX_CACHE_FILE: &str = "amll/raw-lyrics-index.jsonl";

// ──────────────────────────────────────────────
// 索引解析：按标题、艺术家、专辑拆开保存
// ──────────────────────────────────────────────

#[derive(Debug, Clone)]
struct Metadata {
    titles: Vec<String>,
    artists: Vec<String>,
    albums: Vec<String>,
}

fn deserialize_metadata<'de, D>(deserializer: D) -> Result<Metadata, D::Error>
where
    D: Deserializer<'de>,
{
    let raw: Vec<(String, Vec<String>)> = Deserialize::deserialize(deserializer)?;
    let mut meta = Metadata {
        titles: Vec::new(),
        artists: Vec::new(),
        albums: Vec::new(),
    };
    for (key, val) in raw {
        match key.as_str() {
            "musicName" => meta.titles = val,
            "artists" => meta.artists = val,
            "album" => meta.albums = val,
            _ => {}
        }
    }
    Ok(meta)
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct IndexEntry {
    #[serde(deserialize_with = "deserialize_metadata")]
    metadata: Metadata,
    raw_lyric_file: String,
}

// ──────────────────────────────────────────────
// 内存缓存
// ──────────────────────────────────────────────

struct CachedIndex {
    path: PathBuf,
    entries: Result<Arc<Vec<IndexEntry>>, String>,
    retry_after: Option<Instant>,
}

fn cache() -> &'static Mutex<Option<CachedIndex>> {
    static CACHE: std::sync::OnceLock<Mutex<Option<CachedIndex>>> = std::sync::OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(None))
}

// ──────────────────────────────────────────────
// 搜索算法
// ──────────────────────────────────────────────

fn normalize_search_text(value: &str) -> String {
    let mut normalized = String::new();
    for ch in value.chars() {
        if ch == '.' {
            continue;
        }
        if ch.is_alphanumeric() {
            normalized.extend(ch.to_lowercase());
        } else if !normalized.ends_with(' ') {
            normalized.push(' ');
        }
    }
    normalized.trim().to_string()
}

fn search_terms(keyword: &str) -> Vec<String> {
    normalize_search_text(keyword)
        .split_whitespace()
        .map(str::to_string)
        .filter(|term| !term.is_empty())
        .collect()
}

fn is_common_english_term(term: &str) -> bool {
    matches!(
        term,
        "a" | "an"
            | "and"
            | "are"
            | "as"
            | "at"
            | "be"
            | "by"
            | "for"
            | "from"
            | "in"
            | "is"
            | "it"
            | "of"
            | "on"
            | "or"
            | "the"
            | "to"
            | "with"
    )
}

fn field_match_score(field: &str, term: &str, is_title: bool) -> i32 {
    if field.is_empty() {
        return 0;
    }
    if field == term {
        return if is_title { 300 } else { 100 };
    }

    let tokens: Vec<_> = field.split_whitespace().collect();
    if tokens.iter().any(|token| *token == term) {
        return if is_title { 100 } else { 80 };
    }

    let is_short_ascii_term = term.is_ascii() && term.len() < 3;
    if !is_short_ascii_term && field.contains(term) {
        return if is_title { 60 } else { 40 };
    }
    0
}

fn score_entry(entry: &IndexEntry, terms: &[String]) -> i32 {
    let normalized_titles: Vec<_> = entry
        .metadata
        .titles
        .iter()
        .map(|title| normalize_search_text(title))
        .collect();
    let normalized_artists: Vec<_> = entry
        .metadata
        .artists
        .iter()
        .map(|artist| normalize_search_text(artist))
        .collect();

    let mut active_terms: Vec<&String> = terms
        .iter()
        .filter(|term| !is_common_english_term(term))
        .collect();
    if active_terms.is_empty() {
        active_terms = terms.iter().collect();
    }

    let mut score = 0;
    for term in active_terms {
        let title_score = normalized_titles
            .iter()
            .map(|title| field_match_score(title, term, true))
            .max()
            .unwrap_or(0);
        let artist_score = normalized_artists
            .iter()
            .map(|artist| field_match_score(artist, term, false))
            .max()
            .unwrap_or(0);
        if title_score == 0 && artist_score == 0 {
            return 0;
        }
        score += title_score + artist_score;
    }

    let normalized_query = normalize_search_text(&terms.join(" "));
    if normalized_titles
        .iter()
        .any(|title| title == &normalized_query)
    {
        score += 300;
    }
    if normalized_artists
        .iter()
        .any(|artist| artist == &normalized_query)
    {
        score += 400;
    }
    score
}

// ──────────────────────────────────────────────
// FRB 导出
// ──────────────────────────────────────────────

#[derive(Clone)]
pub struct AmllSearchItem {
    pub id: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub score: f64,
}

fn parse_index(text: &str) -> Result<Vec<IndexEntry>, String> {
    let mut entries = Vec::new();
    let mut invalid_lines = 0;
    for line in text.trim_start_matches('\u{feff}').lines() {
        if line.trim().is_empty() {
            continue;
        }
        match serde_json::from_str::<IndexEntry>(line) {
            Ok(entry) => {
                if !entry.metadata.titles.is_empty() && !entry.raw_lyric_file.is_empty() {
                    entries.push(entry);
                }
            }
            Err(_) => invalid_lines += 1,
        }
    }
    if entries.is_empty() {
        Err(format!(
            "AMLL index contains no valid entries ({invalid_lines} invalid lines)"
        ))
    } else {
        Ok(entries)
    }
}

fn write_index_cache(path: &Path, text: &str) -> Result<(), String> {
    let parent = path
        .parent()
        .ok_or_else(|| "AMLL cache path has no parent".to_string())?;
    std::fs::create_dir_all(parent).map_err(|e| format!("create AMLL cache dir: {e}"))?;
    let temp = path.with_extension(format!("{}.tmp", std::process::id()));
    if let Err(error) = std::fs::write(&temp, text).and_then(|_| std::fs::rename(&temp, path)) {
        let _ = std::fs::remove_file(temp);
        return Err(format!("write AMLL index cache: {error}"));
    }
    Ok(())
}

fn read_bounded_text(reader: impl Read, limit: u64) -> Result<String, String> {
    let mut text = String::new();
    reader
        .take(limit + 1)
        .read_to_string(&mut text)
        .map_err(|e| format!("read AMLL data: {e}"))?;
    if text.len() as u64 > limit {
        return Err("AMLL data exceeds size limit".to_string());
    }
    Ok(text)
}

fn resolve_index<F>(cache_file: &Path, refresh: bool, fetch: F) -> Result<Vec<IndexEntry>, String>
where
    F: FnOnce() -> Result<String, String>,
{
    let read_cached = || {
        let file = std::fs::File::open(cache_file).ok()?;
        let text = read_bounded_text(file, MAX_INDEX_BYTES).ok()?;
        parse_index(&text).ok()
    };
    if !refresh {
        if let Some(entries) = read_cached() {
            return Ok(entries);
        }
    }

    match fetch().and_then(|text| parse_index(&text).map(|entries| (entries, text))) {
        Ok((entries, text)) => {
            let _ = write_index_cache(cache_file, &text);
            Ok(entries)
        }
        Err(error) if refresh => read_cached().ok_or(error),
        Err(error) => Err(error),
    }
}

fn should_refresh_index(path: &Path) -> bool {
    let Ok(modified) = std::fs::metadata(path).and_then(|metadata| metadata.modified()) else {
        return true;
    };
    SystemTime::now()
        .duration_since(modified)
        .map(|age| age > INDEX_CACHE_MAX_AGE)
        .unwrap_or(false)
}

fn best_display_title(entry: &IndexEntry, terms: &[String]) -> String {
    entry
        .metadata
        .titles
        .iter()
        .max_by_key(|title| {
            let normalized = normalize_search_text(title);
            terms
                .iter()
                .map(|term| field_match_score(&normalized, term, true))
                .sum::<i32>()
        })
        .cloned()
        .unwrap_or_default()
}

fn load_index_entries(cache_file: PathBuf) -> Result<Arc<Vec<IndexEntry>>, String> {
    // 各搜索词共用一个索引，刷新和发布在同一把锁内完成。
    let mut cache_guard = cache()
        .lock()
        .map_err(|_| "AMLL index cache lock poisoned".to_string())?;
    let refresh = should_refresh_index(&cache_file);
    let previous = cache_guard.as_ref().filter(|c| c.path == cache_file);
    if let Some(cached) = previous {
        if cached
            .retry_after
            .map_or(!refresh, |until| Instant::now() < until)
        {
            return cached.entries.clone();
        }
    }
    let loaded = resolve_index(&cache_file, refresh, download_index_text).map(Arc::new);
    let retry_after = (loaded.is_err() || should_refresh_index(&cache_file))
        .then(|| Instant::now() + INDEX_RETRY_DELAY);
    let entries = loaded.or_else(|error| {
        previous
            .and_then(|cache| cache.entries.as_ref().ok())
            .cloned()
            .ok_or(error)
    });
    *cache_guard = Some(CachedIndex {
        path: cache_file,
        entries: entries.clone(),
        retry_after,
    });
    entries
}

fn download_index_text() -> Result<String, String> {
    let mut errors = Vec::new();
    for url in [BIKONOO_INDEX_URL, GITHUB_INDEX_URL] {
        match http_get(url, 20, MAX_INDEX_BYTES) {
            Ok(text) => return Ok(text),
            Err(error) => errors.push(error),
        }
    }
    Err(format!("AMLL index download failed: {}", errors.join("; ")))
}

pub fn amll_search_lyrics(
    keyword: &str,
    page: u32,
    page_size: u32,
    cache_dir: &str,
) -> Result<Vec<AmllSearchItem>, String> {
    let terms = search_terms(keyword);
    if terms.is_empty() {
        return Ok(vec![]);
    }

    let cache_file = Path::new(cache_dir).join(INDEX_CACHE_FILE);
    let entries = load_index_entries(cache_file)?;

    let mut scored: Vec<_> = entries
        .iter()
        .map(|e| {
            let score = score_entry(e, &terms);
            (e, score)
        })
        .filter(|(_, s)| *s >= 50)
        .collect();

    scored.sort_by(|a, b| b.1.cmp(&a.1));

    let mut seen = HashSet::new();
    scored.retain(|(entry, _)| {
        let key = format!(
            "{}\u{1f}|{}\u{1f}|{}",
            entry
                .metadata
                .titles
                .iter()
                .map(|title| normalize_search_text(title))
                .collect::<Vec<_>>()
                .join("\u{1f}"),
            entry
                .metadata
                .artists
                .iter()
                .map(|artist| normalize_search_text(artist))
                .collect::<Vec<_>>()
                .join("\u{1f}"),
            entry
                .metadata
                .albums
                .iter()
                .map(|album| normalize_search_text(album))
                .collect::<Vec<_>>()
                .join("\u{1f}"),
        );
        seen.insert(key)
    });

    let start = ((page.max(1) - 1) * page_size) as usize;
    Ok(scored
        .into_iter()
        .skip(start)
        .take(page_size as usize)
        .map(|(e, s)| {
            let title = best_display_title(e, &terms);
            let artist = e.metadata.artists.join(", ");
            let album = e.metadata.albums.first().cloned().unwrap_or_default();
            AmllSearchItem {
                id: e.raw_lyric_file.clone(),
                title,
                artist,
                album,
                score: s as f64,
            }
        })
        .collect())
}

fn http_get(url: &str, timeout_secs: u64, limit: u64) -> Result<String, String> {
    let client = reqwest::blocking::Client::builder()
        .timeout(std::time::Duration::from_secs(timeout_secs))
        .connect_timeout(std::time::Duration::from_secs(15))
        .build()
        .map_err(|e| format!("client: {e}"))?;
    let resp = client.get(url).send().map_err(|e| format!("HTTP: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("status {}", resp.status()));
    }
    read_bounded_text(resp, limit)
}

fn is_safe_lyric_id(id: &str) -> bool {
    let trimmed = id.trim();
    !trimmed.is_empty() && !trimmed.contains(['/', '\\', '?', '#', '\0']) && !trimmed.contains("..")
}

pub fn amll_get_ttml(id: &str) -> Option<String> {
    if !is_safe_lyric_id(id) {
        return None;
    }
    let url = format!("{BIKONOO_RAW_BASE}/{id}");
    http_get(&url, 30, MAX_TTML_BYTES)
        .or_else(|_| {
            let url2 = format!("{GITHUB_RAW_BASE}/{id}");
            http_get(&url2, 30, MAX_TTML_BYTES)
        })
        .ok()
}

pub fn amll_clear_cache() {
    let mut cache_guard = match cache().lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    };
    *cache_guard = None;
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_cache_file(name: &str) -> std::path::PathBuf {
        let base = std::env::temp_dir().join(format!(
            "pure_music_amll_test_{}_{}_{}",
            name,
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        base.join("raw-lyrics-index.jsonl")
    }

    fn sample_index(title: &str, file: &str) -> String {
        format!(
            r#"{{"metadata":[["musicName",["{title}"]],["artists",["Artist"]],["album",["Album"]]],"rawLyricFile":"{file}"}}"#
        )
    }

    fn test_entry(title: &str, artist: &str) -> IndexEntry {
        serde_json::from_value(serde_json::json!({
            "metadata": [
                ["musicName", [title]],
                ["artists", [artist]],
                ["album", ["Album"]]
            ],
            "rawLyricFile": "test.ttml"
        }))
        .unwrap()
    }

    #[test]
    fn ranks_title_coverage_above_common_word_matches() {
        let terms = search_terms("Proud of Us (English Version) R.E.D");
        let accurate = test_entry("Proud of Us (English Version)", "R.E.D");
        let unrelated = test_entry("The Song of You and Me (Bubbles Solo)", "HoYoFair");

        assert!(score_entry(&accurate, &terms) > score_entry(&unrelated, &terms));
        assert_eq!(score_entry(&unrelated, &terms), 0);
    }

    #[test]
    fn keeps_exact_single_term_title_match_strong() {
        let terms = search_terms("不该");
        let entry = test_entry("不该", "周杰伦");

        assert!(score_entry(&entry, &terms) >= 300);
    }

    #[test]
    fn rejects_partial_multi_term_matches() {
        let terms = search_terms("Shawn Mendes");
        let matching = test_entry("Señorita", "Shawn Mendes, Camila Cabello");
        let partial = test_entry("Reminding Me", "Shawn Hook, Vanessa Hudgens");

        assert!(score_entry(&matching, &terms) > 0);
        assert_eq!(score_entry(&partial, &terms), 0);
    }

    #[test]
    fn uses_fresh_disk_cache_without_downloading() {
        let cache_file = temp_cache_file("fresh");
        std::fs::create_dir_all(cache_file.parent().unwrap()).unwrap();
        std::fs::write(&cache_file, sample_index("Cached", "cached.ttml")).unwrap();

        let entries = resolve_index(&cache_file, false, || {
            panic!("fresh cache must not trigger a download")
        })
        .unwrap();

        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].metadata.titles, ["Cached"]);
        std::fs::remove_dir_all(cache_file.parent().unwrap()).unwrap();
    }

    #[test]
    fn keeps_stale_disk_cache_when_refresh_fails() {
        let cache_file = temp_cache_file("stale");
        std::fs::create_dir_all(cache_file.parent().unwrap()).unwrap();
        std::fs::write(&cache_file, sample_index("Cached", "cached.ttml")).unwrap();

        let entries = resolve_index(&cache_file, true, || Err("offline".to_string())).unwrap();

        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].metadata.titles, ["Cached"]);
        assert_eq!(
            std::fs::read_to_string(&cache_file).unwrap(),
            sample_index("Cached", "cached.ttml")
        );
        std::fs::remove_dir_all(cache_file.parent().unwrap()).unwrap();
    }

    #[test]
    fn persists_first_successful_download() {
        let cache_file = temp_cache_file("download");
        let downloaded = sample_index("Downloaded", "downloaded.ttml");

        let entries = resolve_index(&cache_file, true, || Ok(downloaded.clone())).unwrap();

        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].metadata.titles, ["Downloaded"]);
        assert_eq!(std::fs::read_to_string(&cache_file).unwrap(), downloaded);
        std::fs::remove_dir_all(cache_file.parent().unwrap()).unwrap();
    }

    #[test]
    fn test_search_and_download() {
        let cache_file = temp_cache_file("network");
        let results =
            amll_search_lyrics("不该", 1, 5, cache_file.parent().unwrap().to_str().unwrap())
                .unwrap();
        assert!(!results.is_empty(), "搜索'不该'应返回结果");
        let best = &results[0];
        assert_eq!(best.title, "不该");
        assert!(best.artist.contains("周杰伦"));
        assert!(best.score >= 300.0);

        let ttml = amll_get_ttml(&best.id);
        assert!(ttml.is_some(), "应能下载TTML: {}", best.id);
        assert!(ttml.unwrap().starts_with("<tt"));
        std::fs::remove_dir_all(cache_file.parent().unwrap()).unwrap();
    }

    #[test]
    fn rejects_unsafe_lyric_ids() {
        assert!(is_safe_lyric_id("song.ttml"));
        assert!(!is_safe_lyric_id("../secret"));
        assert!(!is_safe_lyric_id("a/b.ttml"));
        assert!(!is_safe_lyric_id("a\\b.ttml"));
        assert!(!is_safe_lyric_id(""));
        assert!(!is_safe_lyric_id("x?y"));
        assert!(amll_get_ttml("../x").is_none());
    }
}
