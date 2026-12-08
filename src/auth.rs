//! 管理者權限。
//!
//! 原則：這是個人工具。本機使用者就是這台電腦的主人，不設限制；只有從別台機器連進來的人才分一般 / 管理。
//!
//! | 級別        | 誰可以                         |
//! |-------------|--------------------------------|
//! | 一般        | 任何人（唯讀，不呼叫 guard）   |
//! | `Admin`     | 本機，或已登入者               |
//! | `LocalOnly` | 只有本機，登入也不行           |
//!
//! - 「本機」= 連線來源是 loopback **且** Host 是 localhost / 127.0.0.1 / [::1]
//!   （反向代理後 peer 會變 127.0.0.1，所以 Host 檢查不能省）。`--no-trust-loopback` 關閉此判斷。
//! - 只有一組管理密碼，只存 argon2 雜湊（`dirs::config_dir()/rust-template/admin.json`）。
//! - 瀏覽器：`POST /api/login` → session cookie（HttpOnly、SameSite=Strict，閒置逾時）。
//!   指令稿：每次帶 `Authorization: Bearer <密碼>`。兩者共用 [`Auth::guard`]。
//! - 寫入操作一律要帶 `X-Rust-Template-Requested: 1`（防 CSRF）；Bearer 驗證的請求免帶。
//! - 連續失敗 5 次，該 IP 鎖 1 分鐘。
//!
//! **所有管理端點都必須呼叫 `guard`，沒呼叫算 bug。**

use std::collections::HashMap;
use std::convert::Infallible;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::Context;
use argon2::{
    Argon2, PasswordHash, PasswordHasher, PasswordVerifier,
    password_hash::SaltString,
};
use axum::{
    Json, Router,
    extract::{ConnectInfo, FromRequestParts, State},
    http::{HeaderMap, HeaderValue, StatusCode, header, request::Parts},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::error::{ApiError, err};

pub const NAME: &str = env!("CARGO_PKG_NAME");
/// 防 CSRF 的自訂標頭（全專案統一這個名稱）。
pub const REQUESTED_HEADER: &str = "x-rust-template-requested";
/// start.sh 用這個環境變數把新密碼交給 server（不放命令列，避免出現在 ps）。
pub const PASSWORD_ENV: &str = "RUST_TEMPLATE_ADMIN_PASSWORD";
const COOKIE: &str = "rust_template_session";
pub const DEFAULT_PASSWORD: &str = "admin";
/// session 閒置逾時。
const IDLE_TIMEOUT: Duration = Duration::from_secs(12 * 3600);
const MAX_FAILS: u32 = 5;
const LOCK_TIME: Duration = Duration::from_secs(60);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Level {
    /// 會改變狀態或資料的操作：本機，或已登入者。
    Admin,
    /// 會改這台機器系統設定的操作：只有本機，登入也不行。
    #[allow(dead_code)] // 目前還沒有這類端點；保留分級定義與測試
    LocalOnly,
}

/// 判斷權限需要的事實（從請求抽出，與網路無關，方便單元測試）。
#[derive(Clone, Copy, Debug, Default)]
pub struct Facts {
    pub local: bool,
    pub session: bool,
    /// None：沒帶 Bearer；Some(true/false)：帶了，密碼對 / 錯。
    pub bearer: Option<bool>,
    pub requested_header: bool,
}

/// guard 的核心規則。順序：先驗證身分（401/403），再檢查寫入標頭（403）。
pub fn decide(f: &Facts, level: Level, write: bool) -> Result<(), ApiError> {
    if f.bearer == Some(false) {
        return Err(err(StatusCode::UNAUTHORIZED, "密碼錯誤"));
    }
    let logged_in = f.session || f.bearer == Some(true);
    match level {
        Level::Admin if !(f.local || logged_in) => {
            return Err(err(StatusCode::UNAUTHORIZED, "需要登入"));
        }
        Level::LocalOnly if !f.local => {
            return Err(if logged_in {
                err(StatusCode::FORBIDDEN, "此操作只限本機")
            } else {
                err(StatusCode::UNAUTHORIZED, "此操作只限本機")
            });
        }
        _ => {}
    }
    if write && f.bearer != Some(true) && !f.requested_header {
        return Err(err(
            StatusCode::FORBIDDEN,
            "缺少 X-Rust-Template-Requested 標頭",
        ));
    }
    Ok(())
}

// ---------------------------------------------------------------- 請求資訊

/// 每個需要權限判斷的 handler 都取這個 extractor。
pub struct ReqInfo {
    pub peer: IpAddr,
    /// Host 標頭；HTTP/2 沒有 Host 時取 `:authority`。
    pub host: Option<String>,
    pub headers: HeaderMap,
}

impl<S: Send + Sync> FromRequestParts<S> for ReqInfo {
    type Rejection = Infallible;

    async fn from_request_parts(parts: &mut Parts, _: &S) -> Result<Self, Self::Rejection> {
        let peer = parts
            .extensions
            .get::<ConnectInfo<SocketAddr>>()
            .map(|c| c.0.ip().to_canonical())
            .unwrap_or(IpAddr::V4(Ipv4Addr::UNSPECIFIED));
        let host = parts
            .headers
            .get(header::HOST)
            .and_then(|h| h.to_str().ok())
            .map(String::from)
            .or_else(|| parts.uri.authority().map(|a| a.to_string()));
        Ok(Self { peer, host, headers: parts.headers.clone() })
    }
}

impl ReqInfo {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers.get(name).and_then(|h| h.to_str().ok())
    }
    fn requested_header(&self) -> bool {
        self.header(REQUESTED_HEADER).map(str::trim) == Some("1")
    }
    fn bearer(&self) -> Option<&str> {
        let v = self.header("authorization")?;
        let (scheme, rest) = v.split_once(' ')?;
        scheme.eq_ignore_ascii_case("bearer").then(|| rest.trim())
    }
    fn cookie(&self, name: &str) -> Option<String> {
        self.headers
            .get_all(header::COOKIE)
            .iter()
            .filter_map(|h| h.to_str().ok())
            .flat_map(|s| s.split(';'))
            .filter_map(|kv| kv.trim().split_once('='))
            .find(|(k, _)| *k == name)
            .map(|(_, v)| v.to_string())
    }
}

/// Host（可含 port）是否為 localhost / 127.0.0.1 / [::1]。
pub fn is_local_host(host: &str) -> bool {
    let h = host.trim().to_ascii_lowercase();
    let name = if h.starts_with('[') {
        h.split(']').next().map(|s| format!("{s}]")).unwrap_or_default()
    } else {
        h.rsplit_once(':').map(|(n, _)| n.to_string()).unwrap_or(h)
    };
    matches!(name.as_str(), "localhost" | "127.0.0.1" | "[::1]")
}

pub fn is_local(peer: IpAddr, host: Option<&str>) -> bool {
    peer.to_canonical().is_loopback() && host.is_some_and(is_local_host)
}

// ---------------------------------------------------------------- 密碼與 session

#[derive(Serialize, Deserialize)]
struct StoredConfig {
    password_hash: String,
}

fn config_path() -> PathBuf {
    dirs::config_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join(NAME)
        .join("admin.json")
}

pub fn hash_password(pw: &str) -> anyhow::Result<String> {
    let mut salt = [0u8; 16];
    getrandom::fill(&mut salt).map_err(|e| anyhow::anyhow!("無法取得亂數: {e}"))?;
    let salt = SaltString::encode_b64(&salt).map_err(|e| anyhow::anyhow!("{e}"))?;
    Ok(Argon2::default()
        .hash_password(pw.as_bytes(), &salt)
        .map_err(|e| anyhow::anyhow!("雜湊失敗: {e}"))?
        .to_string())
}

/// argon2 驗證（內部以常數時間比較雜湊結果）。
pub fn verify_password(hash: &str, pw: &str) -> bool {
    PasswordHash::new(hash)
        .is_ok_and(|h| Argon2::default().verify_password(pw.as_bytes(), &h).is_ok())
}

fn random_token() -> String {
    let mut b = [0u8; 32];
    getrandom::fill(&mut b).expect("無法取得亂數");
    b.iter().map(|x| format!("{x:02x}")).collect()
}

#[derive(Default)]
struct Fail {
    count: u32,
    locked_until: Option<Instant>,
}

pub struct Auth {
    hash: String,
    /// 目前用的是預設密碼 `admin`。
    pub is_default: bool,
    trust_loopback: bool,
    https: bool,
    sessions: Mutex<HashMap<String, Instant>>,
    fails: Mutex<HashMap<IpAddr, Fail>>,
}

impl Auth {
    /// 啟動時：收到環境變數 → 雜湊後覆寫設定檔；沒收到 → 沿用設定檔；都沒有 → 預設密碼 `admin`。
    pub fn init(trust_loopback: bool, https: bool) -> anyhow::Result<Self> {
        let path = config_path();
        let hash = if let Some(pw) = std::env::var(PASSWORD_ENV).ok().filter(|s| !s.is_empty()) {
            // 不要讓之後（例如線上更新重啟）的子程序繼承明文
            // SAFETY: 單執行緒的啟動階段（tokio runtime 尚未啟動其他工作）
            unsafe { std::env::remove_var(PASSWORD_ENV) };
            let h = hash_password(&pw)?;
            save_hash(&path, &h)?;
            println!("已更新管理密碼（雜湊存於 {}）", path.display());
            h
        } else if let Some(h) = std::fs::read_to_string(&path)
            .ok()
            .and_then(|s| serde_json::from_str::<StoredConfig>(&s).ok())
            .map(|c| c.password_hash)
        {
            h
        } else {
            hash_password(DEFAULT_PASSWORD)?
        };
        let is_default = verify_password(&hash, DEFAULT_PASSWORD);
        Ok(Self::with_hash(hash, is_default, trust_loopback, https))
    }

    pub fn with_hash(hash: String, is_default: bool, trust_loopback: bool, https: bool) -> Self {
        Self {
            hash,
            is_default,
            trust_loopback,
            https,
            sessions: Mutex::new(HashMap::new()),
            fails: Mutex::new(HashMap::new()),
        }
    }

    pub fn is_local(&self, req: &ReqInfo) -> bool {
        self.trust_loopback && is_local(req.peer, req.host.as_deref())
    }

    fn session_valid(&self, req: &ReqInfo) -> bool {
        let Some(tok) = req.cookie(COOKIE) else { return false };
        let mut s = self.sessions.lock().unwrap();
        let now = Instant::now();
        s.retain(|_, t| now.duration_since(*t) < IDLE_TIMEOUT);
        match s.get_mut(&tok) {
            Some(t) => {
                *t = now;
                true
            }
            None => false,
        }
    }

    fn check_locked(&self, ip: IpAddr) -> Result<(), ApiError> {
        let f = self.fails.lock().unwrap();
        if let Some(until) = f.get(&ip).and_then(|f| f.locked_until)
            && until > Instant::now()
        {
            let secs = until.duration_since(Instant::now()).as_secs() + 1;
            return Err(err(
                StatusCode::TOO_MANY_REQUESTS,
                format!("密碼錯誤次數過多，請 {secs} 秒後再試"),
            ));
        }
        Ok(())
    }

    fn record(&self, ip: IpAddr, ok: bool) {
        let mut f = self.fails.lock().unwrap();
        if ok {
            f.remove(&ip);
            return;
        }
        let e = f.entry(ip).or_default();
        if e.locked_until.is_some_and(|t| t <= Instant::now()) {
            *e = Fail::default();
        }
        e.count += 1;
        if e.count >= MAX_FAILS {
            e.locked_until = Some(Instant::now() + LOCK_TIME);
            e.count = 0;
        }
    }

    /// 驗證密碼（含失敗次數限制）。argon2 很花 CPU，放在 blocking 執行緒。
    async fn check_password(self: &Arc<Self>, req: &ReqInfo, pw: &str) -> Result<bool, ApiError> {
        if !self.is_local(req) && !self.https {
            return Err(err(StatusCode::FORBIDDEN, "遠端登入必須使用 HTTPS"));
        }
        self.check_locked(req.peer)?;
        let (me, pw) = (self.clone(), pw.to_string());
        let ok = tokio::task::spawn_blocking(move || verify_password(&me.hash, &pw))
            .await
            .unwrap_or(false);
        self.record(req.peer, ok);
        Ok(ok)
    }

    pub fn facts_without_bearer(&self, req: &ReqInfo) -> Facts {
        Facts {
            local: self.is_local(req),
            session: self.session_valid(req),
            bearer: None,
            requested_header: req.requested_header(),
        }
    }

    /// 所有管理端點共用。`write` = 會改變狀態的操作（POST 等），需要防 CSRF 標頭。
    pub async fn guard(self: &Arc<Self>, req: &ReqInfo, level: Level, write: bool) -> Result<(), ApiError> {
        let mut f = self.facts_without_bearer(req);
        if let Some(pw) = req.bearer() {
            f.bearer = Some(self.check_password(req, pw).await?);
        }
        decide(&f, level, write)
    }

    /// 不回錯誤，只回「這個請求能不能做管理操作」（給前端決定要不要顯示按鈕）。
    pub async fn can_admin(self: &Arc<Self>, req: &ReqInfo) -> bool {
        self.guard(req, Level::Admin, false).await.is_ok()
    }
}

fn save_hash(path: &std::path::Path, hash: &str) -> anyhow::Result<()> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).with_context(|| format!("無法建立 {}", dir.display()))?;
    }
    let body = serde_json::to_string_pretty(&StoredConfig { password_hash: hash.to_string() })?;
    std::fs::write(path, body).with_context(|| format!("無法寫入 {}", path.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
    }
    Ok(())
}

// ---------------------------------------------------------------- API

pub fn router(auth: Arc<Auth>) -> Router {
    Router::new()
        .route("/api/auth", get(get_auth))
        .route("/api/login", post(post_login))
        .route("/api/logout", post(post_logout))
        .with_state(auth)
}

/// 一般級別：任何人可查自己的狀態。
async fn get_auth(State(auth): State<Arc<Auth>>, req: ReqInfo) -> Response {
    let local = auth.is_local(&req);
    let logged_in = auth.session_valid(&req);
    Json(json!({
        "local": local,
        "loggedIn": logged_in,
        "admin": local || logged_in,
        "https": auth.https,
        "defaultPassword": (local || logged_in) && auth.is_default,
    }))
    .into_response()
}

#[derive(Deserialize)]
struct LoginBody {
    password: String,
}

async fn post_login(State(auth): State<Arc<Auth>>, req: ReqInfo, Json(body): Json<LoginBody>) -> Response {
    if !req.requested_header() {
        return err(StatusCode::FORBIDDEN, "缺少 X-Rust-Template-Requested 標頭").into_response();
    }
    match auth.check_password(&req, &body.password).await {
        Err(e) => e.into_response(),
        Ok(false) => err(StatusCode::UNAUTHORIZED, "密碼錯誤").into_response(),
        Ok(true) => {
            let tok = random_token();
            auth.sessions.lock().unwrap().insert(tok.clone(), Instant::now());
            let secure = if auth.https { "; Secure" } else { "" };
            let cookie = format!("{COOKIE}={tok}; Path=/; HttpOnly; SameSite=Strict{secure}");
            let mut resp = Json(json!({ "ok": true })).into_response();
            if let Ok(v) = HeaderValue::from_str(&cookie) {
                resp.headers_mut().insert(header::SET_COOKIE, v);
            }
            resp
        }
    }
}

async fn post_logout(State(auth): State<Arc<Auth>>, req: ReqInfo) -> Response {
    if !req.requested_header() {
        return err(StatusCode::FORBIDDEN, "缺少 X-Rust-Template-Requested 標頭").into_response();
    }
    if let Some(tok) = req.cookie(COOKIE) {
        auth.sessions.lock().unwrap().remove(&tok);
    }
    let mut resp = Json(json!({ "ok": true })).into_response();
    resp.headers_mut().insert(
        header::SET_COOKIE,
        HeaderValue::from_static("rust_template_session=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0"),
    );
    resp
}

// ---------------------------------------------------------------- 測試

#[cfg(test)]
mod tests {
    use super::*;

    fn facts(local: bool, session: bool, bearer: Option<bool>, hdr: bool) -> Facts {
        Facts { local, session, bearer, requested_header: hdr }
    }
    fn status(r: Result<(), ApiError>) -> u16 {
        r.err().map(|e| e.status.as_u16()).unwrap_or(200)
    }

    #[test]
    fn local_needs_no_login_but_needs_header_for_write() {
        assert_eq!(status(decide(&facts(true, false, None, true), Level::Admin, true)), 200);
        assert_eq!(status(decide(&facts(true, false, None, false), Level::Admin, true)), 403);
        assert_eq!(status(decide(&facts(true, false, None, false), Level::Admin, false)), 200);
    }

    #[test]
    fn remote_not_logged_in_is_401() {
        assert_eq!(status(decide(&facts(false, false, None, true), Level::Admin, true)), 401);
        assert_eq!(status(decide(&facts(false, false, None, false), Level::Admin, true)), 401);
        assert_eq!(status(decide(&facts(false, false, Some(false), false), Level::Admin, true)), 401);
    }

    #[test]
    fn remote_logged_in() {
        // session：寫入仍要標頭
        assert_eq!(status(decide(&facts(false, true, None, true), Level::Admin, true)), 200);
        assert_eq!(status(decide(&facts(false, true, None, false), Level::Admin, true)), 403);
        // Bearer：免標頭
        assert_eq!(status(decide(&facts(false, false, Some(true), false), Level::Admin, true)), 200);
    }

    #[test]
    fn local_only_level() {
        assert_eq!(status(decide(&facts(true, false, None, true), Level::LocalOnly, true)), 200);
        assert_eq!(status(decide(&facts(false, true, None, true), Level::LocalOnly, true)), 403);
        assert_eq!(status(decide(&facts(false, false, Some(true), true), Level::LocalOnly, true)), 403);
        assert_eq!(status(decide(&facts(false, false, None, true), Level::LocalOnly, true)), 401);
    }

    #[test]
    fn host_detection() {
        let lo: IpAddr = "127.0.0.1".parse().unwrap();
        let lan: IpAddr = "192.168.1.5".parse().unwrap();
        let mapped: IpAddr = "::ffff:127.0.0.1".parse().unwrap();
        assert!(is_local(lo, Some("localhost:8090")));
        assert!(is_local(lo, Some("127.0.0.1")));
        assert!(is_local("::1".parse().unwrap(), Some("[::1]:8090")));
        assert!(is_local(mapped, Some("LOCALHOST")));
        // 反向代理 / curl --resolve：peer 是 loopback 但 Host 是區網 IP → 遠端
        assert!(!is_local(lo, Some("192.168.1.5:8090")));
        assert!(!is_local(lo, None));
        assert!(!is_local(lan, Some("localhost")));
    }

    #[test]
    fn password_hash_roundtrip() {
        let h = hash_password("s3cret").unwrap();
        assert!(!h.contains("s3cret"));
        assert!(verify_password(&h, "s3cret"));
        assert!(!verify_password(&h, "wrong"));
    }

    #[test]
    fn lockout_after_five_failures() {
        let a = Auth::with_hash(String::new(), false, true, true);
        let ip: IpAddr = "10.0.0.9".parse().unwrap();
        for _ in 0..4 {
            a.record(ip, false);
        }
        assert!(a.check_locked(ip).is_ok());
        a.record(ip, false);
        assert_eq!(a.check_locked(ip).unwrap_err().status, StatusCode::TOO_MANY_REQUESTS);
    }
}
