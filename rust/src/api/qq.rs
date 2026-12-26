use aes_gcm::aead::{Aead, KeyInit};
use aes_gcm::{Aes128Gcm, Nonce};
use base64::{engine::general_purpose::STANDARD as BASE64, Engine};
use serde_json::Value;
use sha1::{Digest, Sha1};
use std::collections::HashMap;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const AG1_KEY: [u8; 16] = [
    0xbd, 0x30, 0x5f, 0x10, 0xd0, 0xff, 0x74, 0xb6, 0xef, 0x54, 0xda, 0xb8, 0x35, 0xb5, 0xe1, 0xcf,
];

const AG1_RESP_KEY: [u8; 21] = [
    122, 63, 140, 29, 94, 155, 47, 10, 108, 77, 126, 139, 31, 58, 92, 157, 14, 43, 111, 74, 129,
];

const ZZC_PART_1_INDEXES: [usize; 8] = [23, 14, 6, 36, 16, 40, 7, 19];
const ZZC_PART_2_INDEXES: [usize; 8] = [16, 1, 32, 12, 19, 27, 8, 5];
const ZZC_SCRAMBLE_VALUES: [u8; 20] = [
    89, 39, 179, 150, 218, 82, 58, 252, 177, 52, 186, 123, 120, 64, 242, 133, 143, 161, 121, 179,
];

const QM_BROWSER_UA: &str =
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/138.0.0.0 Safari/537.36";
const QM_BROWSER_REFERER: &str = "https://y.qq.com/";
const QM_DESKTOP_COOKIE: &str = "tmeLoginType=-1";

fn now_ms() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0)
}

/// QQ 音乐 ag-1 请求签名（zzc 方案），签名基于明文 payload。
///
/// 索引按 JS 字符串越界返回 undefined 的语义过滤：40 字符的哈希十六进制
/// 串中越界索引不产出字符。
pub fn zzc_sign(plain_text: &str) -> String {
    let mut hasher = Sha1::new();
    hasher.update(plain_text.as_bytes());
    let hash = hasher.finalize();
    let hash_hex: String = hash.iter().map(|b| format!("{:02X}", b)).collect();

    let part1: String = ZZC_PART_1_INDEXES
        .iter()
        .filter(|i| **i < hash_hex.len())
        .map(|i| hash_hex.chars().nth(*i).unwrap())
        .collect();
    let part2: String = ZZC_PART_2_INDEXES
        .iter()
        .filter(|i| **i < hash_hex.len())
        .map(|i| hash_hex.chars().nth(*i).unwrap())
        .collect();

    let mut part3 = [0u8; 20];
    for (i, v) in ZZC_SCRAMBLE_VALUES.iter().enumerate() {
        let hex_pair = &hash_hex[i * 2..i * 2 + 2];
        let val = v ^ u8::from_str_radix(hex_pair, 16).unwrap();
        part3[i] = val;
    }
    let b64_part = BASE64.encode(part3);
    let b64_part: String = b64_part
        .chars()
        .filter(|c| !matches!(c, '/' | '+' | '='))
        .collect();
    format!("zzc{}{}{}", part1, b64_part, part2).to_lowercase()
}

/// QQ 音乐 ag-1 请求加密：AES-128-GCM，返回 `iv(12) || ciphertext || tag(16)` 的 base64。
pub fn ag1_encrypt_base64(plain_text: String) -> Result<String, String> {
    let cipher = Aes128Gcm::new((&AG1_KEY).into());
    let iv: [u8; 12] = rand::random();
    let ct = cipher
        .encrypt(Nonce::from_slice(&iv), plain_text.as_bytes())
        .map_err(|e| format!("ag-1 encrypt failed: {}", e))?;
    let mut raw = Vec::with_capacity(12 + ct.len());
    raw.extend_from_slice(&iv);
    raw.extend_from_slice(&ct);
    Ok(BASE64.encode(&raw))
}

/// QQ 音乐 ag-1 响应解密：21 字节循环 XOR 后 UTF-8 解码。
pub fn ag1_decrypt_base64_to_text(b64_resp: &str) -> Result<String, String> {
    let raw = BASE64
        .decode(b64_resp.trim().as_bytes())
        .map_err(|e| format!("ag-1 base64 decode failed: {}", e))?;
    ag1_decrypt_bytes(&raw)
}

fn ag1_decrypt_bytes(raw: &[u8]) -> Result<String, String> {
    let xored: Vec<u8> = raw
        .iter()
        .enumerate()
        .map(|(i, &b)| b ^ AG1_RESP_KEY[i % 21])
        .collect();
    String::from_utf8(xored).map_err(|_| "ag-1 utf8 decode failed".to_string())
}

fn http_post(client: &reqwest::blocking::Client, url: &str, body: &str, extra_headers: &[(&str, &str)]) -> Result<String, String> {
    let mut request = client.post(url);
    request = request.header("User-Agent", QM_BROWSER_UA);
    request = request.header("Referer", QM_BROWSER_REFERER);
    request = request.header("Content-Type", "application/json");
    // 未启用解压，要求返回未压缩响应
    request = request.header("Accept-Encoding", "identity");
    for (k, v) in extra_headers {
        request = request.header(*k, *v);
    }
    request = request.body(body.to_string());
    let resp = request.send().map_err(|e| format!("POST {}: {}", url, e))?;
    let status = resp.status();
    let text = resp.text().map_err(|e| format!("read body: {}", e))?;
    if !status.is_success() {
        return Err(format!("POST {} -> {}: {}", url, status.as_u16(), text));
    }
    Ok(text)
}

fn http_post_bytes(client: &reqwest::blocking::Client, url: &str, body: &str, extra_headers: &[(&str, &str)]) -> Result<Vec<u8>, String> {
    let mut request = client.post(url);
    request = request.header("User-Agent", QM_BROWSER_UA);
    request = request.header("Referer", QM_BROWSER_REFERER);
    request = request.header("Content-Type", "text/plain");
    request = request.header("Accept-Encoding", "identity");
    for (k, v) in extra_headers {
        request = request.header(*k, *v);
    }
    request = request.body(body.to_string());
    let resp = request.send().map_err(|e| format!("POST {}: {}", url, e))?;
    let status = resp.status();
    if !status.is_success() {
        return Err(format!("POST {} -> {}", url, status.as_u16()));
    }
    resp.bytes()
        .map_err(|e| format!("read body: {}", e))
        .map(|b| b.to_vec())
}

fn parse_qq_songs(data: &Value) -> Vec<HashMap<String, String>> {
    let raw = find_raw_songs(data);
    let Some(raw) = raw else { return vec![]; };
    raw
        .iter()
        .filter_map(|item| {
            let singer_list = item.get("singer").and_then(|s| s.as_array());
            let singer = singer_list
                .map(|arr| {
                    arr.iter()
                        .filter_map(|s| s.get("name").and_then(|n| n.as_str()))
                        .collect::<Vec<_>>()
                        .join("、")
                })
                .unwrap_or_default();
            // album 为 {name, mid} 对象，兼容 albummid / albumname 扁平字段
            let album_obj = item.get("album");
            let album_mid = json_text(
                album_obj
                    .and_then(|a| a.get("mid"))
                    .or_else(|| item.get("albummid")),
            );
            let album_name = json_text(
                album_obj
                    .and_then(|a| a.get("name"))
                    .or_else(|| item.get("albumname")),
            );
            let pic_url = if album_mid.is_empty() {
                String::new()
            } else {
                format!("https://y.gtimg.cn/music/photo_new/T002R800x800M000{}.jpg", album_mid)
            };
            let title = item
                .get("title")
                .or_else(|| item.get("songname"))
                .and_then(|v| v.as_str())
                .unwrap_or("UNKNOWN")
                .to_string();
            let artist = if singer.is_empty() {
                "UNKNOWN".to_string()
            } else {
                singer
            };
            let mut map = HashMap::new();
            map.insert("id".to_string(), json_text(item.get("id").or_else(|| item.get("songid"))));
            map.insert("mid".to_string(), json_text(item.get("mid").or_else(|| item.get("songmid"))));
            map.insert("title".to_string(), title);
            map.insert("artist".to_string(), artist);
            map.insert("album".to_string(), album_name);
            let interval = json_text(item.get("interval"));
            map.insert(
                "interval".to_string(),
                if interval.is_empty() { "0".to_string() } else { interval },
            );
            map.insert("picUrl".to_string(), pic_url);
            Some(map)
        })
        .collect()
}

fn json_text(value: Option<&Value>) -> String {
    match value {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Number(n)) => n.to_string(),
        _ => String::new(),
    }
}

fn find_raw_songs(data: &Value) -> Option<&Vec<Value>> {
    for key in ["req_0", "req_1", "music.search.SearchCgiService"] {
        if let Some(body) = data.get(key).and_then(|d| d.get("data")).and_then(|d| d.get("body")) {
            if let Some(item_song) = body.get("item_song").and_then(|v| v.as_array()) {
                if !item_song.is_empty() {
                    return Some(item_song);
                }
            }
            if let Some(song) = body.get("song") {
                if let Some(list) = song.get("list").and_then(|v| v.as_array()) {
                    if !list.is_empty() {
                        return Some(list);
                    }
                }
            }
        }
    }
    if let Some(web_list) = data
        .get("data")
        .and_then(|d| d.get("song"))
        .and_then(|s| s.get("list"))
        .and_then(|v| v.as_array())
    {
        if !web_list.is_empty() {
            return Some(web_list);
        }
    }
    None
}

/// QQ 音乐搜索：ag-1 加密接口优先，降级 desktop / web / lite。
/// 返回歌曲列表，每首含 id / mid / title / artist / album / interval / picUrl。
#[flutter_rust_bridge::frb]
pub fn qq_search(keyword: String, offset: i32, limit: i32) -> Result<Vec<HashMap<String, String>>, String> {
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(20))
        .connect_timeout(Duration::from_secs(10))
        .build()
        .map_err(|e| format!("HTTP client init failed: {}", e))?;
    let mut last_err: Option<String> = None;

    // ag-1 加密接口
    if !keyword.is_empty() {
        let body = serde_json::json!({
            "comm": {"ct": "19", "cv": "1873", "uid": "0", "uin": "0", "tmeAppID": "qqmusic"},
            "req_0": {
                "module": "music.search.SearchCgiService",
                "method": "DoSearchForQQMusicDesktop",
                "param": {
                    "grp": 1,
                    "num_per_page": limit,
                    "page_num": offset,
                    "query": keyword,
                    "search_type": 0,
                },
            },
        });
        let body_str = body.to_string();
        let sign = zzc_sign(&body_str);
        let ts = now_ms();
        let enc = ag1_encrypt_base64(body_str)?;
        let url = format!("https://u.y.qq.com/cgi-bin/musics.fcg?_={}&encoding=ag-1&sign={}", ts, sign);
        // ag-1 失败不阻断降级链：解密或解析失败时跳到 desktop/web/lite
        if let Ok(raw) = http_post_bytes(&client, &url, &enc, &[]) {
            if let Ok(json_str) = ag1_decrypt_bytes(&raw) {
                if let Ok(data) = serde_json::from_str::<Value>(&json_str) {
                    let songs = parse_qq_songs(&data);
                    if !songs.is_empty() {
                        return Ok(songs);
                    }
                }
            }
        }
        last_err = Some("ag-1 no songs".to_string());
    }

    // 降级：desktop 接口（双 host）
    for host in ["u.y.qq.com", "shu6.y.qq.com"] {
        let body = serde_json::json!({
            "comm": {"ct": "19", "cv": "1873", "uin": "0"},
            "req_0": {
                "method": "DoSearchForQQMusicDesktop",
                "module": "music.search.SearchCgiService",
                "param": {
                    "grp": 1,
                    "num_per_page": limit,
                    "page_num": offset,
                    "query": keyword,
                    "search_type": 0,
                },
            },
        });
        let body_str = body.to_string();
        let signed_url = format!("https://{}/cgi-bin/musics.fcg?sign={}", host, zzc_sign(&body_str));
        if let Ok(text) = http_post(
            &client,
            &signed_url,
            &body_str,
            &[
                ("Origin", "https://y.qq.com"),
                ("Cookie", QM_DESKTOP_COOKIE),
            ],
        ) {
            if let Ok(data) = serde_json::from_str::<Value>(&text) {
                let songs = parse_qq_songs(&data);
                if !songs.is_empty() {
                    return Ok(songs);
                }
            }
        }
        last_err = Some("desktop no songs".to_string());
    }

    // 降级：web 接口（GET）
    let format = "json".to_string();
    let in_charset = "utf8".to_string();
    let out_charset = "utf8".to_string();
    let mut request = client.get("https://c.y.qq.com/soso/fcgi-bin/search_for_qq_cp");
    request = request.query(&[
        ("w", &keyword),
        ("format", &format),
        ("inCharset", &in_charset),
        ("outCharset", &out_charset),
        ("p", &offset.to_string()),
        ("n", &limit.to_string()),
    ]);
    request = request.header("User-Agent", QM_BROWSER_UA);
    request = request.header("Referer", QM_BROWSER_REFERER);
    if let Ok(resp) = request.send() {
        let status = resp.status();
        if let Ok(text) = resp.text() {
            if status.is_success() {
                if let Ok(data) = serde_json::from_str::<Value>(&text) {
                    let songs = parse_qq_songs(&data);
                    if !songs.is_empty() {
                        return Ok(songs);
                    }
                }
            }
        }
        last_err = Some("web no songs".to_string());
    }

    // 降级：lite 接口
    let ts = now_ms();
    let random = (ts * 123456789) % 1_000_000_000_000_000;
    let search_id = format!("10000000000000000{}", random);
    let body = serde_json::json!({
        "comm": {
            "ct": "11",
            "cv": "1003006",
            "v": "1003006",
            "os_ver": "15",
            "phonetype": "24122RKC7C",
            "tmeAppID": "qqmusiclight",
            "nettype": "NETWORK_WIFI",
        },
        "req_0": {
            "method": "DoSearchForQQMusicLite",
            "module": "music.search.SearchCgiService",
            "param": {
                "search_id": search_id,
                "remoteplace": "search.android.keyboard",
                "query": keyword,
                "search_type": 0,
                "num_per_page": limit,
                "page_num": offset,
            },
        },
    });
    let lite_body = body.to_string();
    let lite_url = format!("https://u.y.qq.com/cgi-bin/musics.fcg?sign={}", zzc_sign(&lite_body));
    if let Ok(text) = http_post(&client, &lite_url, &lite_body, &[]) {
        if let Ok(data) = serde_json::from_str::<Value>(&text) {
            let songs = parse_qq_songs(&data);
            if !songs.is_empty() {
                return Ok(songs);
            }
        }
        last_err = Some("lite no songs".to_string());
    }

    Err(last_err.unwrap_or_else(|| "QQ search failed".to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ag1_round_trip() {
        let plain = r#"{"comm":{"ct":"19","cv":"1873","uin":"0","tmeAppID":"qqmusic"},"req_0":{"module":"music.search.SearchCgiService","method":"DoSearchForQQMusicDesktop","param":{"grp":1,"num_per_page":20,"page_num":1,"query":"test","search_type":0}}}"#;
        let enc = ag1_encrypt_base64(plain.to_string()).unwrap();
        let raw = BASE64.decode(enc.as_bytes()).unwrap();
        assert!(raw.len() >= 12 + 16);
        let cipher = Aes128Gcm::new((&AG1_KEY).into());
        let nonce = Nonce::from_slice(&raw[..12]);
        let dec = cipher.decrypt(nonce, raw[12..].as_ref()).unwrap();
        assert_eq!(String::from_utf8(dec).unwrap(), plain);

        let xored: Vec<u8> = plain
            .as_bytes()
            .iter()
            .enumerate()
            .map(|(i, b)| b ^ AG1_RESP_KEY[i % 21])
            .collect();
        let resp = BASE64.encode(&xored);
        assert_eq!(ag1_decrypt_base64_to_text(&resp).unwrap(), plain);
    }

    #[test]
    fn zzc_sign_matches_fixture() {
        assert_eq!(zzc_sign("123"), "zzcec1b555gzqzg7laztguyjl2bu20r6x1w50c55f60");
        assert_eq!(zzc_sign("hello world"), "zzcfb3415bc4nfoxmd9uik71mkomtubjfjp141a1cbbcc");
    }
}
