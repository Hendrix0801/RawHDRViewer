mod raw_extract;
mod scanner;

use axum::{
    body::Body,
    extract::{Path as AxumPath, Query, Request, State},
    http::{header, HeaderMap, HeaderValue, StatusCode},
    middleware::{self, Next},
    response::{IntoResponse, Response},
    routing::{get, post},
    Json, Router,
};
use lru::LruCache;
use parking_lot::{Mutex, RwLock};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use std::num::NonZeroUsize;
use std::path::PathBuf;
use std::sync::Arc;
use tokio::fs::File;
use tokio::io::{AsyncReadExt, AsyncSeekExt};
use tokio_util::io::ReaderStream;
use tower_http::compression::CompressionLayer;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct BridgeConfig {
    bind: String,
    host_name: String,
    token: String,
    roots: Vec<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct InfoResponse {
    host_name: String,
    version: &'static str,
    folder_count: usize,
    photo_count: usize,
    roots: Vec<String>,
}

#[derive(Deserialize)]
struct FolderQuery {
    #[serde(rename = "newestFirst")]
    newest_first: Option<bool>,
}

struct AppState {
    config: BridgeConfig,
    index: RwLock<scanner::PhotoLibraryIndex>,
    thumb_cache: Mutex<LruCache<String, raw_extract::ExtractedPreview>>,
    preview_cache: Mutex<LruCache<String, raw_extract::ExtractedPreview>>,
}

fn generate_token() -> String {
    let mut bytes = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut bytes);
    bytes.iter().map(|b| format!("{:02x}", b)).collect()
}

fn default_host_name() -> String {
    std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .unwrap_or_else(|_| "LAN-Bridge".to_string())
}

fn load_or_create_config(config_path: &PathBuf, cli_roots: Vec<String>, cli_bind: Option<String>) -> BridgeConfig {
    if let Ok(raw) = std::fs::read_to_string(config_path) {
        if let Ok(mut cfg) = serde_json::from_str::<BridgeConfig>(&raw) {
            if !cli_roots.is_empty() {
                cfg.roots = cli_roots;
            }
            if let Some(b) = cli_bind {
                cfg.bind = b;
            }
            return cfg;
        }
    }

    let default_roots = if !cli_roots.is_empty() {
        cli_roots
    } else if let Ok(profile) = std::env::var("USERPROFILE") {
        vec![format!("{}\\Pictures", profile)]
    } else if let Ok(home) = std::env::var("HOME") {
        vec![format!("{}/Pictures", home)]
    } else {
        vec![".".to_string()]
    };

    let cfg = BridgeConfig {
        bind: cli_bind.unwrap_or_else(|| "0.0.0.0:19470".to_string()),
        host_name: default_host_name(),
        token: generate_token(),
        roots: default_roots,
    };

    if let Ok(pretty) = serde_json::to_string_pretty(&cfg) {
        let _ = std::fs::write(config_path, pretty);
    }
    cfg
}

async fn bearer_auth_middleware(
    State(state): State<Arc<AppState>>,
    req: Request,
    next: Next,
) -> Response {
    let expected = format!("Bearer {}", state.config.token);
    let authorized = req
        .headers()
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .map(|s| constant_time_eq(s.as_bytes(), expected.as_bytes()))
        .unwrap_or(false);

    if !authorized {
        return (StatusCode::UNAUTHORIZED, "Unauthorized").into_response();
    }
    next.run(req).await
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

async fn info_handler(State(state): State<Arc<AppState>>) -> Json<InfoResponse> {
    let idx = state.index.read();
    Json(InfoResponse {
        host_name: state.config.host_name.clone(),
        version: env!("CARGO_PKG_VERSION"),
        folder_count: idx.folders.len(),
        photo_count: idx.total_photos,
        roots: state.config.roots.clone(),
    })
}

async fn folders_handler(
    State(state): State<Arc<AppState>>,
    Query(q): Query<FolderQuery>,
) -> Json<Vec<scanner::FolderDto>> {
    let idx = state.index.read();
    let mut list = idx.folders.clone();
    if q.newest_first == Some(false) {
        list.reverse();
    }
    Json(list)
}

async fn folder_photos_handler(
    State(state): State<Arc<AppState>>,
    AxumPath(folder_id): AxumPath<String>,
) -> Response {
    let idx = state.index.read();
    match idx.folder_photos.get(&folder_id) {
        Some(photos) => Json(photos.clone()).into_response(),
        None => StatusCode::NOT_FOUND.into_response(),
    }
}

async fn rescan_handler(State(state): State<Arc<AppState>>) -> Json<InfoResponse> {
    let roots: Vec<PathBuf> = state.config.roots.iter().map(PathBuf::from).collect();
    let new_idx = tokio::task::spawn_blocking(move || scanner::scan_roots(&roots, 8))
        .await
        .expect("rescan task failed");

    let folder_count = new_idx.folders.len();
    let photo_count = new_idx.total_photos;
    *state.index.write() = new_idx;
    state.thumb_cache.lock().clear();
    state.preview_cache.lock().clear();

    Json(InfoResponse {
        host_name: state.config.host_name.clone(),
        version: env!("CARGO_PKG_VERSION"),
        folder_count,
        photo_count,
        roots: state.config.roots.clone(),
    })
}

async fn thumb_handler(
    State(state): State<Arc<AppState>>,
    AxumPath(photo_id): AxumPath<String>,
) -> Response {
    serve_extracted_jpeg(state, photo_id, false).await
}

async fn preview_handler(
    State(state): State<Arc<AppState>>,
    AxumPath(photo_id): AxumPath<String>,
) -> Response {
    serve_extracted_jpeg(state, photo_id, true).await
}

async fn serve_extracted_jpeg(state: Arc<AppState>, photo_id: String, large: bool) -> Response {
    {
        let mut cache = if large {
            state.preview_cache.lock()
        } else {
            state.thumb_cache.lock()
        };
        if let Some(hit) = cache.get(&photo_id) {
            return build_jpeg_response(hit);
        }
    }

    let path = {
        let idx = state.index.read();
        match idx.photo_by_id.get(&photo_id) {
            Some(p) => p.full_path.clone(),
            None => return StatusCode::NOT_FOUND.into_response(),
        }
    };

    let extracted = tokio::task::spawn_blocking(move || raw_extract::extract_embedded_jpeg(&path, large))
        .await
        .ok()
        .flatten();

    match extracted {
        Some(res) => {
            let response = build_jpeg_response(&res);
            let mut cache = if large {
                state.preview_cache.lock()
            } else {
                state.thumb_cache.lock()
            };
            cache.put(photo_id, res);
            response
        }
        None => StatusCode::NOT_FOUND.into_response(),
    }
}

fn build_jpeg_response(p: &raw_extract::ExtractedPreview) -> Response {
    let mut headers = HeaderMap::new();
    headers.insert(header::CONTENT_TYPE, HeaderValue::from_static("image/jpeg"));
    headers.insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("private, max-age=3600"),
    );
    if let Ok(v) = HeaderValue::from_str(&p.orientation.to_string()) {
        headers.insert("x-exif-orientation", v);
    }
    if p.original_width > 0 {
        if let Ok(v) = HeaderValue::from_str(&p.original_width.to_string()) {
            headers.insert("x-original-width", v);
        }
    }
    if p.original_height > 0 {
        if let Ok(v) = HeaderValue::from_str(&p.original_height.to_string()) {
            headers.insert("x-original-height", v);
        }
    }
    (StatusCode::OK, headers, p.jpeg_bytes.clone()).into_response()
}

async fn raw_stream_handler(
    State(state): State<Arc<AppState>>,
    AxumPath(photo_id): AxumPath<String>,
    req_headers: HeaderMap,
) -> Response {
    let photo = {
        let idx = state.index.read();
        match idx.photo_by_id.get(&photo_id) {
            Some(p) => p.clone(),
            None => return StatusCode::NOT_FOUND.into_response(),
        }
    };

    let Ok(mut file) = File::open(&photo.full_path).await else {
        return StatusCode::NOT_FOUND.into_response();
    };
    let Ok(meta) = file.metadata().await else {
        return StatusCode::INTERNAL_SERVER_ERROR.into_response();
    };
    let total_len = meta.len();

    let mut headers = HeaderMap::new();
    headers.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/octet-stream"),
    );
    headers.insert(header::ACCEPT_RANGES, HeaderValue::from_static("bytes"));
    if let Ok(v) = HeaderValue::from_str(&format!("\"{}-{}\"", photo.dto.id, photo.dto.modified_unix)) {
        headers.insert(header::ETAG, v);
    }

    // Optional HTTP Range support for resumable streaming
    if let Some(range_val) = req_headers.get(header::RANGE).and_then(|v| v.to_str().ok()) {
        if let Some(spec) = range_val.strip_prefix("bytes=") {
            let mut parts = spec.split('-');
            if let (Some(start_s), Some(end_s)) = (parts.next(), parts.next()) {
                if let Ok(start) = start_s.parse::<u64>() {
                    let end = if end_s.is_empty() {
                        total_len.saturating_sub(1)
                    } else {
                        end_s.parse::<u64>().unwrap_or(total_len.saturating_sub(1)).min(total_len.saturating_sub(1))
                    };
                    if start <= end && start < total_len {
                        let chunk_len = end - start + 1;
                        if file.seek(std::io::SeekFrom::Start(start)).await.is_ok() {
                            if let Ok(v) = HeaderValue::from_str(&chunk_len.to_string()) {
                                headers.insert(header::CONTENT_LENGTH, v);
                            }
                            if let Ok(v) = HeaderValue::from_str(&format!("bytes {}-{}/{}", start, end, total_len)) {
                                headers.insert(header::CONTENT_RANGE, v);
                            }
                            let stream = ReaderStream::with_capacity(file.take(chunk_len), 256 * 1024);
                            return (StatusCode::PARTIAL_CONTENT, headers, Body::from_stream(stream)).into_response();
                        }
                    }
                }
            }
        }
    }

    if let Ok(v) = HeaderValue::from_str(&total_len.to_string()) {
        headers.insert(header::CONTENT_LENGTH, v);
    }
    let stream = ReaderStream::with_capacity(file, 256 * 1024);
    (StatusCode::OK, headers, Body::from_stream(stream)).into_response()
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mut cli_roots = Vec::new();
    let mut cli_bind = None;
    let mut cli_config = None;

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--root" if i + 1 < args.len() => {
                cli_roots.push(args[i + 1].clone());
                i += 2;
            }
            "--bind" if i + 1 < args.len() => {
                cli_bind = Some(args[i + 1].clone());
                i += 2;
            }
            "--config" if i + 1 < args.len() => {
                cli_config = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            _ => i += 1,
        }
    }

    let config_path = cli_config.unwrap_or_else(|| {
        std::env::current_exe()
            .ok()
            .and_then(|p| p.parent().map(|d| d.join("bridge-config.json")))
            .unwrap_or_else(|| PathBuf::from("bridge-config.json"))
    });

    let config = load_or_create_config(&config_path, cli_roots, cli_bind);
    let root_paths: Vec<PathBuf> = config.roots.iter().map(PathBuf::from).collect();

    let t0 = std::time::Instant::now();
    let initial_index = scanner::scan_roots(&root_paths, 8);
    let scan_ms = t0.elapsed().as_secs_f64() * 1000.0;

    println!(
        "RawHDRBridge v{} | host={} | bind={} | {} folders, {} photos indexed in {:.1} ms",
        env!("CARGO_PKG_VERSION"),
        config.host_name,
        config.bind,
        initial_index.folders.len(),
        initial_index.total_photos,
        scan_ms
    );

    let state = Arc::new(AppState {
        config: config.clone(),
        index: RwLock::new(initial_index),
        thumb_cache: Mutex::new(LruCache::new(NonZeroUsize::new(800).unwrap())),
        preview_cache: Mutex::new(LruCache::new(NonZeroUsize::new(64).unwrap())),
    });

    let api = Router::new()
        .route("/api/v1/info", get(info_handler))
        .route("/api/v1/folders", get(folders_handler))
        .route("/api/v1/folders/:folder_id/photos", get(folder_photos_handler))
        .route("/api/v1/thumb/:photo_id", get(thumb_handler))
        .route("/api/v1/preview/:photo_id", get(preview_handler))
        .route("/api/v1/raw/:photo_id", get(raw_stream_handler))
        .route("/api/v1/rescan", post(rescan_handler))
        .layer(middleware::from_fn_with_state(state.clone(), bearer_auth_middleware))
        .layer(CompressionLayer::new())
        .with_state(state);

    let listener = tokio::net::TcpListener::bind(&config.bind)
        .await
        .expect("Failed to bind TCP listener");
    axum::serve(listener, api).await.expect("Server exited with error");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scanner_discovers_nested_raw_and_ignores_junk() {
        let tmp = std::env::temp_dir().join(format!("bridge_test_{}", generate_token()));
        let sony_raw = tmp.join("2026/2026-05-01 Kyoto/RAW");
        let nikon = tmp.join("Nikon/DCIM/100NCZ_8");
        let junk = tmp.join("node_modules/pkg");
        std::fs::create_dir_all(&sony_raw).unwrap();
        std::fs::create_dir_all(&nikon).unwrap();
        std::fs::create_dir_all(&junk).unwrap();

        std::fs::write(sony_raw.join("DSC0002.ARW"), b"x").unwrap();
        std::fs::write(sony_raw.join("DSC0010.ARW"), b"x").unwrap();
        std::fs::write(nikon.join("DSC_0001.NEF"), b"x").unwrap();
        std::fs::write(junk.join("icon.png"), b"x").unwrap();

        let idx = scanner::scan_roots(&[tmp.clone()], 8);
        assert_eq!(idx.folders.len(), 2);
        assert_eq!(idx.total_photos, 3);
        let titles: Vec<&str> = idx.folders.iter().map(|f| f.display_title.as_str()).collect();
        assert!(titles.contains(&"2026-05-01 Kyoto / RAW"));
        assert!(titles.contains(&"100NCZ_8"));

        let kyoto_id = idx.folders.iter().find(|f| f.display_title.contains("Kyoto")).unwrap().id.clone();
        let photos = &idx.folder_photos[&kyoto_id];
        assert_eq!(photos[0].name, "DSC0002.ARW");
        assert_eq!(photos[1].name, "DSC0010.ARW");

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn constant_time_token_comparison() {
        assert!(constant_time_eq(b"Bearer abc123", b"Bearer abc123"));
        assert!(!constant_time_eq(b"Bearer abc123", b"Bearer abc124"));
        assert!(!constant_time_eq(b"Bearer abc", b"Bearer abc123"));
    }
}
