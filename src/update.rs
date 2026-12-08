//! 線上更新：查 GitHub 最新 Release → 下載這個平台的壓縮檔 → 驗證 → 替換執行檔 → 重新啟動。
//!
//! - 檔名契約（三處一致）：`.github/workflows/release.yml`、`Cargo.toml` 的 `[package.metadata.binstall]`、
//!   這裡的 [`asset_name`]（`install.sh` / `install.ps1` 也用同一規則）：
//!   `rust-template-v{版本}-{target}.zip`（Windows）或 `.tar.gz`，內含資料夾 `rust-template-v{版本}-{target}/`。
//! - owner/repo 取自 `Cargo.toml` 的 `repository`；API 基底可用 `RUST_TEMPLATE_UPDATE_API` 覆寫（測試用）。
//! - sha256：GitHub 有 `digest` 就用，否則用同名 `.sha256` 檔。下載後先跑 `新檔 --version` 確認，
//!   才用 `self_replace` 換檔（Windows 不能直接覆蓋執行中的 exe）。任何一步失敗都不動原檔。
//! - 重新啟動：先回應 HTTP，約 500ms 後停伺服器，以同樣參數啟動新版，並設 `RUST_TEMPLATE_RESTART=<pid>:<port>`。
//!   Unix 用 `exec`（pid 不變，傳 0 表示不用等）；Windows 啟動子程序後舊程序立即 `exit(0)`。

use std::collections::HashMap;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, Mutex, OnceLock};
use std::time::{Duration, Instant};

use axum::{
    Json, Router,
    extract::{Query, State},
    http::StatusCode,
    response::{IntoResponse, Response},
    routing::get,
};
use serde_json::json;
use sha2::{Digest, Sha256};
use tokio::sync::Notify;

use crate::auth::{Auth, Level, NAME, ReqInfo};
use crate::error::err;

pub const CURRENT: &str = env!("CARGO_PKG_VERSION");
const REPOSITORY: &str = env!("CARGO_PKG_REPOSITORY");
const BUILD_TARGET: &str = env!("RUST_TEMPLATE_TARGET");
const API_ENV: &str = "RUST_TEMPLATE_UPDATE_API";
const RESTART_ENV: &str = "RUST_TEMPLATE_RESTART";
/// 查 GitHub 的結果快取多久（未登入的 GitHub API 每小時只有 60 次）。
const CACHE_TTL: Duration = Duration::from_secs(600);
const MAX_DOWNLOAD: u64 = 300 * 1024 * 1024;

#[derive(Clone, Debug)]
pub struct Release {
    pub version: String,
    pub url: String,
    pub asset: Option<Asset>,
}

#[derive(Clone, Debug)]
pub struct Asset {
    pub name: String,
    pub url: String,
    pub size: u64,
    /// GitHub 的 `digest`（sha256:...）。
    pub sha256: Option<String>,
    /// 同名 `.sha256` 檔的下載網址（沒有 digest 時用）。
    pub sha256_url: Option<String>,
}

/// `https://github.com/<owner>/<repo>` → `<owner>/<repo>`。
pub fn owner_repo() -> &'static str {
    REPOSITORY
        .trim_end_matches('/')
        .trim_end_matches(".git")
        .trim_start_matches("https://github.com/")
}

/// 這個執行檔對應的 Release target。linux-gnu（本機自己編的）也用 musl 版（靜態連結）。
pub fn asset_target() -> Option<&'static str> {
    map_target(BUILD_TARGET)
}

pub fn map_target(t: &str) -> Option<&'static str> {
    let arch = t.split('-').next()?;
    Some(match arch {
        "x86_64" if t.contains("windows") => "x86_64-pc-windows-msvc",
        "aarch64" if t.contains("windows") => "aarch64-pc-windows-msvc",
        "x86_64" if t.contains("linux") => "x86_64-unknown-linux-musl",
        "aarch64" if t.contains("linux") => "aarch64-unknown-linux-musl",
        "x86_64" if t.contains("apple-darwin") => "x86_64-apple-darwin",
        "aarch64" if t.contains("apple-darwin") => "aarch64-apple-darwin",
        _ => return None,
    })
}

/// 檔名契約。改這裡就要同步改 release.yml、Cargo.toml binstall、install.sh、install.ps1。
pub fn asset_name(version: &str, target: &str) -> String {
    let ext = if target.contains("windows") { "zip" } else { "tar.gz" };
    format!("{NAME}-v{version}-{target}.{ext}")
}

/// `v1.8.1` / `1.8.1` → (1, 8, 1)。解析失敗回 None（視為沒有新版）。
pub fn parse_ver(s: &str) -> Option<(u64, u64, u64)> {
    let s = s.trim().trim_start_matches('v');
    let s = s.split(['-', '+']).next()?;
    let mut it = s.split('.').map(|p| p.parse::<u64>().ok());
    let v = (it.next()??, it.next()??, it.next()??);
    it.next().is_none().then_some(v)
}

pub fn is_newer(latest: &str) -> bool {
    matches!((parse_ver(latest), parse_ver(CURRENT)), (Some(l), Some(c)) if l > c)
}

fn agent() -> ureq::Agent {
    ureq::Agent::config_builder()
        .timeout_connect(Some(Duration::from_secs(10)))
        .timeout_global(Some(Duration::from_secs(600)))
        .user_agent(concat!(env!("CARGO_PKG_NAME"), "/", env!("CARGO_PKG_VERSION")))
        .build()
        .into()
}

fn api_base() -> String {
    std::env::var(API_ENV)
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "https://api.github.com".into())
        .trim_end_matches('/')
        .to_string()
}

/// 查最新的正式 Release（`/releases/latest` 本來就不含 draft 與 prerelease）。會阻塞。
pub fn fetch_latest() -> Result<Release, String> {
    let url = format!("{}/repos/{}/releases/latest", api_base(), owner_repo());
    let mut resp = agent()
        .get(&url)
        .header("Accept", "application/vnd.github+json")
        .call()
        .map_err(|e| match e {
            ureq::Error::StatusCode(403 | 429) => "GitHub API 達到次數限制，請稍後再試（約一小時 60 次）".to_string(),
            ureq::Error::StatusCode(404) => format!(
                "找不到 {} 的正式 Release（還沒發佈，或 repo 不是公開的；只支援公開 repo）",
                owner_repo()
            ),
            e => format!("無法連線到 GitHub：{e}"),
        })?;
    let text = resp
        .body_mut()
        .read_to_string()
        .map_err(|e| format!("讀取 GitHub 回應失敗：{e}"))?;
    parse_release(&text, asset_target())
}

pub fn parse_release(text: &str, target: Option<&str>) -> Result<Release, String> {
    let v: serde_json::Value = serde_json::from_str(text).map_err(|e| format!("GitHub 回應格式錯誤：{e}"))?;
    if v["draft"].as_bool() == Some(true) || v["prerelease"].as_bool() == Some(true) {
        return Err("最新的 Release 不是正式版".into());
    }
    let tag = v["tag_name"].as_str().ok_or("GitHub 回應沒有 tag_name")?;
    let version = tag.trim_start_matches('v').to_string();
    let url = v["html_url"].as_str().unwrap_or_default().to_string();
    let assets = v["assets"].as_array().cloned().unwrap_or_default();
    let find = |name: &str| assets.iter().find(|a| a["name"].as_str() == Some(name));
    let asset = target.and_then(|t| {
        let name = asset_name(&version, t);
        let a = find(&name)?;
        let url = a["browser_download_url"].as_str().filter(|s| !s.is_empty())?.to_string();
        Some(Asset {
            url,
            size: a["size"].as_u64().unwrap_or(0),
            sha256: a["digest"]
                .as_str()
                .and_then(|d| d.strip_prefix("sha256:"))
                .map(|d| d.to_ascii_lowercase()),
            sha256_url: find(&format!("{name}.sha256"))
                .and_then(|s| s["browser_download_url"].as_str())
                .map(String::from),
            name,
        })
    });
    Ok(Release { version, url, asset })
}

/// `.sha256` 檔內容（`<hex>  <檔名>` 或只有 hex）→ 小寫 hex。
pub fn parse_sha256_file(s: &str) -> Option<String> {
    let h = s.split_whitespace().next()?.to_ascii_lowercase();
    (h.len() == 64 && h.chars().all(|c| c.is_ascii_hexdigit())).then_some(h)
}

/// 下載、驗證、替換執行檔。成功回傳新版本號。會阻塞。任何一步失敗都不動原本的執行檔。
pub fn install(rel: &Release) -> Result<String, String> {
    let asset = rel.asset.as_ref().ok_or_else(|| no_asset_msg(&rel.version))?;
    let mut resp = agent()
        .get(&asset.url)
        .call()
        .map_err(|e| format!("下載 {} 失敗：{e}", asset.name))?;
    let data = resp
        .body_mut()
        .with_config()
        .limit(MAX_DOWNLOAD)
        .read_to_vec()
        .map_err(|e| format!("下載 {} 失敗：{e}", asset.name))?;
    if asset.size != 0 && data.len() as u64 != asset.size {
        return Err(format!("下載的檔案大小不符（{} / {} bytes）", data.len(), asset.size));
    }
    let want = match (&asset.sha256, &asset.sha256_url) {
        (Some(d), _) => d.clone(),
        (None, Some(u)) => {
            let text = agent()
                .get(u)
                .call()
                .and_then(|mut r| r.body_mut().read_to_string())
                .map_err(|e| format!("下載 sha256 檔失敗：{e}"))?;
            parse_sha256_file(&text).ok_or("sha256 檔格式錯誤")?
        }
        (None, None) => return Err("Release 沒有 sha256 資訊（digest 或 .sha256 檔），不更新".into()),
    };
    let got: String = Sha256::digest(&data).iter().map(|b| format!("{b:02x}")).collect();
    if got != want {
        return Err("下載的檔案 sha256 不符，已放棄更新".into());
    }
    let exe = extract_exe(&asset.name, &data)?;

    let tmp = std::env::temp_dir().join(format!(
        "{NAME}-update-{}{}",
        std::process::id(),
        std::env::consts::EXE_SUFFIX
    ));
    std::fs::write(&tmp, &exe).map_err(|e| format!("寫入暫存檔失敗：{e}"))?;
    let result = verify_and_replace(&tmp, &rel.version);
    let _ = std::fs::remove_file(&tmp);
    result.map(|_| rel.version.clone())
}

fn verify_and_replace(tmp: &Path, version: &str) -> Result<(), String> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(tmp, std::fs::Permissions::from_mode(0o755)).map_err(|e| e.to_string())?;
    }
    let out = std::process::Command::new(tmp)
        .arg("--version")
        .env_remove(RESTART_ENV)
        .output()
        .map_err(|e| format!("新版無法執行：{e}"))?;
    let text = String::from_utf8_lossy(&out.stdout);
    if !out.status.success() || !text.contains(version) {
        return Err(format!("新版自我檢查失敗（--version 輸出：{}）", text.trim()));
    }
    self_replace::self_replace(tmp).map_err(|e| format!("替換執行檔失敗（可能沒有寫入權限）：{e}"))
}

fn extract_exe(name: &str, data: &[u8]) -> Result<Vec<u8>, String> {
    let want = format!("{NAME}{}", std::env::consts::EXE_SUFFIX);
    let is_want = |p: &str| p.rsplit(['/', '\\']).next() == Some(want.as_str());
    let mut out = Vec::new();
    if name.ends_with(".zip") {
        let mut z = zip::ZipArchive::new(std::io::Cursor::new(data)).map_err(|e| format!("壓縮檔損壞：{e}"))?;
        for i in 0..z.len() {
            let mut f = z.by_index(i).map_err(|e| format!("壓縮檔損壞：{e}"))?;
            if f.is_file() && f.name().is_ok_and(|n| is_want(&n)) {
                f.read_to_end(&mut out).map_err(|e| format!("解壓失敗：{e}"))?;
                return Ok(out);
            }
        }
    } else {
        let mut ar = tar::Archive::new(flate2::read::GzDecoder::new(data));
        for entry in ar.entries().map_err(|e| format!("壓縮檔損壞：{e}"))? {
            let mut entry = entry.map_err(|e| format!("壓縮檔損壞：{e}"))?;
            let path = entry.path().map_err(|e| e.to_string())?.to_string_lossy().into_owned();
            if entry.header().entry_type().is_file() && is_want(&path) {
                entry.read_to_end(&mut out).map_err(|e| format!("解壓失敗：{e}"))?;
                return Ok(out);
            }
        }
    }
    Err(format!("{name} 裡找不到 {want}"))
}

fn no_asset_msg(version: &str) -> String {
    match asset_target() {
        Some(t) => format!("v{version} 還沒有 {t} 的檔案（GitHub 可能還在建置，請過幾分鐘再試）"),
        None => format!("沒有這個平台（{BUILD_TARGET}）的預編譯檔，請用 cargo install 更新"),
    }
}

// ---------------------------------------------------------------- 重新啟動

static EXE: OnceLock<PathBuf> = OnceLock::new();
static RESTART: LazyLock<Notify> = LazyLock::new(Notify::new);

/// 啟動時記下執行檔路徑：換檔之後 Linux 的 `current_exe()` 會變成「… (deleted)」。
pub fn remember_exe() {
    if let Ok(p) = std::env::current_exe() {
        let _ = EXE.set(p);
    }
}

/// 更新後重新啟動時，舊程序傳來的 (pid, port)。讀完就清掉，避免再傳給之後的子程序。
pub fn restart_info() -> Option<(u32, u16)> {
    let v = std::env::var(RESTART_ENV).ok()?;
    // SAFETY: 啟動階段只有主執行緒在讀寫環境變數
    unsafe { std::env::remove_var(RESTART_ENV) };
    let (pid, port) = v.split_once(':')?;
    Some((pid.parse().ok()?, port.parse().ok()?))
}

/// 等舊程序結束（它要先放掉 port），最多 15 秒。
pub fn wait_pid_exit(pid: u32) {
    if pid == 0 || pid == std::process::id() {
        return;
    }
    use sysinfo::{Pid, ProcessesToUpdate, System};
    let pid = Pid::from_u32(pid);
    let Ok(mut sys) = System::new() else {
        std::thread::sleep(Duration::from_secs(2)); // 查不到行程時至少等一下
        return;
    };
    let end = Instant::now() + Duration::from_secs(15);
    while Instant::now() < end {
        sys.refresh_processes(ProcessesToUpdate::Some(&[pid]), true);
        if sys.process(pid).is_none() {
            return;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

/// 伺服器主迴圈等這個；網頁按下更新並成功換檔後觸發。
pub async fn restart_requested() {
    RESTART.notified().await
}

/// 以同樣的參數啟動新版並結束這個程序（呼叫前請先停掉伺服器）。
pub fn relaunch(port: u16) -> ! {
    let exe = EXE
        .get()
        .cloned()
        .or_else(|| std::env::current_exe().ok())
        .expect("找不到執行檔路徑");
    let mut cmd = std::process::Command::new(&exe);
    cmd.args(std::env::args_os().skip(1));
    println!("{NAME} 已更新，重新啟動中…");
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        cmd.env(RESTART_ENV, format!("0:{port}"));
        let e = cmd.exec(); // 成功就不會回來
        eprintln!("重新啟動失敗：{e}，請手動執行 {}", exe.display());
        std::process::exit(1);
    }
    #[cfg(not(unix))]
    {
        cmd.env(RESTART_ENV, format!("{}:{port}", std::process::id()));
        match cmd.spawn() {
            Ok(_) => std::process::exit(0),
            Err(e) => {
                eprintln!("重新啟動失敗：{e}，請手動執行 {}", exe.display());
                std::process::exit(1);
            }
        }
    }
}

// ---------------------------------------------------------------- 網頁端

/// `GET /api/update`（一般）：查詢有沒有新版，`?force=1` 略過快取。
/// `POST /api/update`（管理）：下載、替換、重新啟動。
pub fn router(auth: Arc<Auth>) -> Router {
    Router::new()
        .route("/api/update", get(get_check).post(post_apply))
        .with_state(auth)
}

static CACHE: Mutex<Option<(Instant, Release)>> = Mutex::new(None);
static BUSY: AtomicBool = AtomicBool::new(false);

async fn latest_cached(force: bool) -> Result<Release, String> {
    if !force
        && let Some((t, r)) = CACHE.lock().unwrap().as_ref()
        && t.elapsed() < CACHE_TTL
    {
        return Ok(r.clone());
    }
    let r = tokio::task::spawn_blocking(fetch_latest)
        .await
        .map_err(|e| e.to_string())??;
    *CACHE.lock().unwrap() = Some((Instant::now(), r.clone()));
    Ok(r)
}

async fn get_check(State(auth): State<Arc<Auth>>, req: ReqInfo, Query(q): Query<HashMap<String, String>>) -> Response {
    let force = q.get("force").is_some_and(|v| v == "1");
    match latest_cached(force).await {
        Ok(r) => {
            let has_update = is_newer(&r.version);
            let can_apply = has_update && r.asset.is_some() && auth.can_admin(&req).await;
            let reason = (has_update && r.asset.is_none()).then(|| no_asset_msg(&r.version));
            Json(json!({
                "current": CURRENT,
                "latest": r.version,
                "hasUpdate": has_update,
                "canApply": can_apply,
                "url": r.url,
                "reason": reason,
            }))
            .into_response()
        }
        // 查不到（限流、私有 repo、沒網路）不算伺服器壞掉：回友善訊息
        Err(e) => err(StatusCode::BAD_GATEWAY, e).into_response(),
    }
}

async fn post_apply(State(auth): State<Arc<Auth>>, req: ReqInfo) -> Response {
    if let Err(e) = auth.guard(&req, Level::Admin, true).await {
        return e.into_response();
    }
    if BUSY.swap(true, Ordering::SeqCst) {
        return err(StatusCode::CONFLICT, "已經在更新中").into_response();
    }
    let result = async {
        let rel = latest_cached(true).await?;
        if !is_newer(&rel.version) {
            return Err(format!("目前的 v{CURRENT} 已是最新版"));
        }
        tokio::task::spawn_blocking(move || install(&rel))
            .await
            .map_err(|e| e.to_string())?
    }
    .await;
    match result {
        Ok(v) => {
            // 先讓回應送出，約 500ms 後才停伺服器、重新啟動
            tokio::spawn(async {
                tokio::time::sleep(Duration::from_millis(500)).await;
                RESTART.notify_one();
            });
            Json(json!({ "version": v })).into_response()
        }
        Err(e) => {
            BUSY.store(false, Ordering::SeqCst);
            err(StatusCode::BAD_GATEWAY, e).into_response()
        }
    }
}

// ---------------------------------------------------------------- 命令列

/// `rust-template update [--check]`：給 SSH 到 server 的情境，不依賴網頁，不重啟。
pub fn run_cli(check_only: bool) -> anyhow::Result<()> {
    println!("目前版本: v{CURRENT}（{BUILD_TARGET}）");
    let rel = fetch_latest().map_err(anyhow::Error::msg)?;
    if !is_newer(&rel.version) {
        println!("已是最新版（GitHub 最新為 v{}）", rel.version);
        return Ok(());
    }
    println!("有新版: v{}  {}", rel.version, rel.url);
    if check_only {
        println!("執行 `{NAME} update` 進行更新");
        return Ok(());
    }
    println!("下載並替換中…");
    let v = install(&rel).map_err(anyhow::Error::msg)?;
    println!("已更新到 v{v}。執行中的 {NAME} 要重新啟動才會換成新版。");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn versions() {
        assert_eq!(parse_ver("v1.8.1"), Some((1, 8, 1)));
        assert_eq!(parse_ver("1.10.0-rc1"), Some((1, 10, 0)));
        assert_eq!(parse_ver("1.8"), None);
        assert_eq!(parse_ver("vX"), None);
        assert!(is_newer("v999.0.1"));
        assert!(!is_newer(CURRENT));
        assert!(!is_newer("0.0.0"));
        assert!(!is_newer("garbage"));
    }

    #[test]
    fn targets_and_names() {
        assert_eq!(map_target("x86_64-unknown-linux-gnu"), Some("x86_64-unknown-linux-musl"));
        assert_eq!(map_target("aarch64-unknown-linux-musl"), Some("aarch64-unknown-linux-musl"));
        assert_eq!(map_target("aarch64-pc-windows-msvc"), Some("aarch64-pc-windows-msvc"));
        assert_eq!(map_target("riscv64gc-unknown-linux-gnu"), None);
        assert_eq!(asset_name("1.2.3", "x86_64-pc-windows-msvc"), "rust-template-v1.2.3-x86_64-pc-windows-msvc.zip");
        assert_eq!(asset_name("1.2.3", "aarch64-apple-darwin"), "rust-template-v1.2.3-aarch64-apple-darwin.tar.gz");
        assert_eq!(owner_repo(), "snowray712000/rust-template");
    }

    #[test]
    fn release_json_with_digest_and_sha_file() {
        let t = "x86_64-unknown-linux-musl";
        let text = r#"{"tag_name":"v9.9.1","html_url":"https://example/r","draft":false,"prerelease":false,"assets":[
          {"name":"rust-template-v9.9.1-aarch64-unknown-linux-musl.tar.gz","browser_download_url":"x","size":1},
          {"name":"rust-template-v9.9.1-x86_64-unknown-linux-musl.tar.gz","browser_download_url":"https://example/a","size":42,"digest":"sha256:ABCD"},
          {"name":"rust-template-v9.9.1-x86_64-unknown-linux-musl.tar.gz.sha256","browser_download_url":"https://example/a.sha256","size":100}]}"#;
        let r = parse_release(text, Some(t)).unwrap();
        assert_eq!(r.version, "9.9.1");
        assert_eq!(r.url, "https://example/r");
        let a = r.asset.unwrap();
        assert_eq!(a.url, "https://example/a");
        assert_eq!(a.size, 42);
        assert_eq!(a.sha256.as_deref(), Some("abcd"));
        assert_eq!(a.sha256_url.as_deref(), Some("https://example/a.sha256"));

        // 沒有這個平台的檔
        let r = parse_release(text, Some("x86_64-apple-darwin")).unwrap();
        assert!(r.asset.is_none());
        // prerelease 不算
        assert!(parse_release(r#"{"tag_name":"v1.0.0","prerelease":true}"#, Some(t)).is_err());
    }

    #[test]
    fn sha256_file() {
        let h = "a".repeat(64);
        assert_eq!(parse_sha256_file(&format!("{h}  x.tar.gz\n")), Some(h.clone()));
        assert_eq!(parse_sha256_file(&h.to_uppercase()), Some(h));
        assert_eq!(parse_sha256_file("nothex"), None);
    }
}
