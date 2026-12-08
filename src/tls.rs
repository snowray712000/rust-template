//! 本機 HTTPS 憑證：自動建立一個本機 CA，再用它簽發伺服器憑證。
//!
//! 為什麼不是單純的自簽憑證：WebGPU、剪貼簿、相機等 API 只在 secure context（localhost 或 https）可用。
//! 只要使用者把 CA 匯入一次信任，之後 IP 變動、重簽伺服器憑證都不必再重做。
//! 檔案放在使用者資料目錄（`tls_dir()`），CA 私鑰不會離開這台機器，
//! 只有 `ca.crt`（公開憑證）會透過 `/ca.crt` 提供下載。

use std::collections::BTreeSet;
use std::fs;
use std::net::IpAddr;
use std::path::PathBuf;
use std::process::Command;
use std::time::{Duration, SystemTime};

use anyhow::{Context, Result};
use rcgen::{
    BasicConstraints, CertificateParams, DistinguishedName, DnType, ExtendedKeyUsagePurpose, IsCa,
    Issuer, KeyPair, KeyUsagePurpose,
};
use time::OffsetDateTime;

/// 伺服器憑證效期 1 年（Apple 等平台對超過 398 天的憑證會拒絕），超過 300 天就重簽。
const LEAF_DAYS: i64 = 365;
const LEAF_RENEW_AFTER: Duration = Duration::from_secs(300 * 24 * 3600);

pub struct Material {
    pub cert: PathBuf,
    pub key: PathBuf,
    /// 只有自動產生時才有；使用者自備 `--cert/--key` 時為 None。
    pub ca: Option<PathBuf>,
    pub sans: Vec<String>,
}

pub fn tls_dir() -> PathBuf {
    dirs::data_local_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join("rust-template")
        .join("tls")
}

const ORG: &str = "rust-template";
const CA_CN: &str = "rust-template local CA";
/// CA 的識別標記檔內容；改了 CA 主體（DN）就要換這個值，舊 CA 會被重建。
/// 不能只改 `ca_params()`：簽發伺服器憑證時 issuer DN 是用它重建的，
/// 與磁碟上舊 CA 的 DN 不一致會造成憑證鏈驗證失敗。
const CA_ID: &str = "O=rust-template;CN=rust-template local CA";

fn ca_params() -> Result<CertificateParams> {
    let mut p = CertificateParams::new(Vec::<String>::new())?;
    let mut dn = DistinguishedName::new();
    dn.push(DnType::CommonName, CA_CN);
    dn.push(DnType::OrganizationName, ORG);
    dn.push(DnType::OrganizationalUnitName, "rust-template");
    p.distinguished_name = dn;
    p.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    p.key_usages = vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::CrlSign];
    let now = OffsetDateTime::now_utc();
    p.not_before = now - time::Duration::days(1);
    p.not_after = now + time::Duration::days(3650);
    Ok(p)
}

/// 這台機器目前會用到的名稱與 IP，加上使用者額外指定的。
pub fn collect_sans(extra: &[String]) -> Vec<String> {
    let mut set: BTreeSet<String> = ["localhost", "127.0.0.1", "::1"]
        .into_iter()
        .map(String::from)
        .collect();
    if let Ok(name) = std::env::var("COMPUTERNAME").or_else(|_| std::env::var("HOSTNAME"))
        && !name.is_empty() {
            set.insert(name);
        }
    if let Ok(ifs) = local_ip_address::list_afinet_netifas() {
        for (_, ip) in ifs {
            // 只放 IPv4：IPv6 link-local 位址每次連線形式不同，放進去沒有意義
            if let IpAddr::V4(v4) = ip
                && !v4.is_loopback() && !v4.is_link_local() {
                    set.insert(v4.to_string());
                }
        }
    }
    set.extend(extra.iter().cloned());
    set.into_iter().collect()
}

/// 確保 CA 與伺服器憑證存在且涵蓋目前的 SAN；缺的才建立。
pub fn ensure(extra_sans: &[String]) -> Result<Material> {
    let dir = tls_dir();
    fs::create_dir_all(&dir).with_context(|| format!("無法建立 {}", dir.display()))?;
    let ca_crt = dir.join("ca.crt");
    let ca_key_path = dir.join("ca.key");
    let cert = dir.join("server.crt");
    let key = dir.join("server.key");
    let san_file = dir.join("server.san");

    // --- CA：已存在就重用，確保使用者匯入過的信任一直有效 ---
    // 舊版 CA（主體只有 "rust-template"）沒有標記檔，會被視為過期而重建；
    // 重建後使用者需重新匯入一次 CA。
    let ca_id_file = dir.join("ca.id");
    let ca_current = fs::read_to_string(&ca_id_file).is_ok_and(|s| s.trim() == CA_ID);
    let ca_key = if ca_crt.exists() && ca_key_path.exists() && ca_current {
        KeyPair::from_pem(&fs::read_to_string(&ca_key_path)?)?
    } else {
        let k = KeyPair::generate()?;
        let c = ca_params()?.self_signed(&k)?;
        fs::write(&ca_crt, c.pem())?;
        fs::write(&ca_key_path, k.serialize_pem())?;
        fs::write(&ca_id_file, CA_ID)?;
        restrict_permissions(&ca_key_path);
        // 換了 CA，舊的伺服器憑證就不能用了
        let _ = fs::remove_file(&cert);
        k
    };

    // --- 伺服器憑證：SAN 沒涵蓋目前的位址、或快到期才重簽 ---
    let sans = collect_sans(extra_sans);
    let want = sans.join("\n");
    let have = fs::read_to_string(&san_file).unwrap_or_default();
    let fresh = fs::metadata(&cert)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| SystemTime::now().duration_since(t).ok())
        .is_some_and(|age| age < LEAF_RENEW_AFTER);
    if !(cert.exists() && key.exists() && have == want && fresh) {
        let leaf_key = KeyPair::generate()?;
        let mut p = CertificateParams::new(sans.clone())?;
        let mut dn = DistinguishedName::new();
        dn.push(DnType::CommonName, "rust-template");
        dn.push(DnType::OrganizationName, ORG);
        p.distinguished_name = dn;
        p.is_ca = IsCa::NoCa;
        p.key_usages = vec![KeyUsagePurpose::DigitalSignature];
        p.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
        let now = OffsetDateTime::now_utc();
        p.not_before = now - time::Duration::days(1);
        p.not_after = now + time::Duration::days(LEAF_DAYS);
        // 簽發者只需要 DN 與金鑰；重建的參數與當初的 CA 在這兩點上一致
        let issuer = Issuer::new(ca_params()?, ca_key);
        let leaf = p.signed_by(&leaf_key, &issuer)?;
        fs::write(&cert, leaf.pem())?;
        fs::write(&key, leaf_key.serialize_pem())?;
        restrict_permissions(&key);
        fs::write(&san_file, want)?;
    }

    Ok(Material {
        cert,
        key,
        ca: Some(ca_crt),
        sans,
    })
}

#[cfg(unix)]
fn restrict_permissions(p: &std::path::Path) {
    use std::os::unix::fs::PermissionsExt;
    let _ = fs::set_permissions(p, fs::Permissions::from_mode(0o600));
}
#[cfg(not(unix))]
fn restrict_permissions(_: &std::path::Path) {}

/// 把 CA 匯入「這台機器」的信任清單（Windows / macOS）。其他系統回傳說明文字。
pub fn install_ca_locally(ca: &std::path::Path) -> Result<String> {
    if cfg!(windows) {
        // -user：只動目前使用者的存放區，不需要系統管理員，Windows 會跳出確認視窗
        let st = Command::new("certutil")
            .args(["-user", "-addstore", "Root"])
            .arg(ca)
            .status()
            .context("無法執行 certutil")?;
        anyhow::ensure!(st.success(), "certutil 失敗 ({st})");
        Ok("已匯入目前使用者的「受信任的根憑證授權單位」，請重新啟動瀏覽器。".into())
    } else if cfg!(target_os = "macos") {
        let keychain = dirs::home_dir()
            .context("找不到家目錄")?
            .join("Library/Keychains/login.keychain-db");
        let st = Command::new("security")
            .args(["add-trusted-cert", "-r", "trustRoot", "-k"])
            .arg(keychain)
            .arg(ca)
            .status()
            .context("無法執行 security")?;
        anyhow::ensure!(st.success(), "security 失敗 ({st})");
        Ok("已加入登入鑰匙圈並設為信任，請重新啟動瀏覽器。".into())
    } else {
        Ok(format!("Linux 不自動匯入，請依下列說明操作：\n\n{}", client_instructions("https://<這台的IP>:<port>", &fingerprint_file(ca)?)))
    }
}

/// 給「其他裝置」看的匯入說明（同時用在 `trust` 子命令與 `/trust` 頁面）。
/// `base` 例如 `https://192.168.1.5:8090`；`fp` 為 ca.crt 的 SHA-256 指紋。
pub fn client_instructions(base: &str, fp: &str) -> String {
    let n = crate::auth::NAME;
    format!(
        "\
CA 憑證 SHA-256 指紋（匯入前請比對）：
  {fp}

Windows : 下載 ca.crt → 雙擊 → 安裝憑證 → 目前使用者 → 「將所有憑證放入以下存放區」
          → 受信任的根憑證授權單位。（或：certutil -user -addstore Root ca.crt）
macOS   : 雙擊 ca.crt，鑰匙圈選「系統」（不要用預設的「登入」或「本機項目」），
          輸入本機登入密碼 → 開啟該憑證 → 信任 → 「永遠信任」。
          （或：sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain ca.crt）
Linux 桌面: Chrome/Edge 到 設定 → 隱私權和安全性 → 安全性 → 管理憑證 → 授權單位 → 匯入。
          Firefox 到 設定 → 隱私權與安全性 → 憑證 → 檢視憑證 → 授權單位 → 匯入。
Android : 設定 → 安全性 → 加密與憑證 → 安裝憑證 → CA 憑證。
iOS     : 開啟 ca.crt → 安裝描述檔，再到 設定 → 一般 → 關於 → 憑證信任設定 開啟完全信任。
匯入完成後請「完全」重新啟動瀏覽器，再重新整理頁面。

Linux（無畫面、ssh）上的程式要連這台：
  1. 下載 CA（-k 只用在抓這個公開憑證）：
       curl -k -o ~/{n}-ca.crt {base}/ca.crt
     或用本程式：{n} trust --from {base} --fingerprint <上面的指紋>
  2. 比對指紋（要與上面 / server 啟動時印出的一致）：
       openssl x509 -in ~/{n}-ca.crt -noout -fingerprint -sha256
  3. 只給單一程式用（不需 sudo）：
       curl --cacert ~/{n}-ca.crt {base}/api/health
       export REQUESTS_CA_BUNDLE=~/{n}-ca.crt     # Python requests
       export NODE_EXTRA_CA_CERTS=~/{n}-ca.crt    # Node.js
  4. 全系統信任（需要 sudo，請自行執行）：
       Debian/Ubuntu: sudo cp ~/{n}-ca.crt /usr/local/share/ca-certificates/{n}.crt && sudo update-ca-certificates
       RHEL/Fedora  : sudo cp ~/{n}-ca.crt /etc/pki/ca-trust/source/anchors/{n}.crt && sudo update-ca-trust"
    )
}

/// PEM 憑證的 SHA-256 指紋，格式同 `openssl x509 -fingerprint -sha256`（大寫、冒號分隔）。
pub fn fingerprint_pem(pem: &[u8]) -> Result<String> {
    use rustls::pki_types::{CertificateDer, pem::PemObject};
    use sha2::{Digest, Sha256};
    let der = CertificateDer::from_pem_slice(pem).map_err(|e| anyhow::anyhow!("不是有效的 PEM 憑證: {e:?}"))?;
    let d = Sha256::digest(der.as_ref());
    Ok(d.iter().map(|b| format!("{b:02X}")).collect::<Vec<_>>().join(":"))
}

pub fn fingerprint_file(p: &std::path::Path) -> Result<String> {
    fingerprint_pem(&fs::read(p).with_context(|| format!("無法讀取 {}", p.display()))?)
}

/// 比對指紋時忽略大小寫、冒號與空白，也接受 `SHA256 Fingerprint=` 前綴。
pub fn normalize_fp(s: &str) -> String {
    let s = s.rsplit('=').next().unwrap_or(s);
    s.chars().filter(|c| c.is_ascii_hexdigit()).map(|c| c.to_ascii_lowercase()).collect()
}

/// `trust --from <url>`：從另一台的服務下載 CA、顯示指紋（有給就比對），存到使用者目錄。
/// 不使用 sudo、不修改系統信任清單。
pub fn fetch_ca(from: &str, want_fp: Option<&str>, out: Option<PathBuf>) -> Result<()> {
    let base = from.trim_end_matches('/');
    let url = if base.ends_with("/ca.crt") { base.to_string() } else { format!("{base}/ca.crt") };
    // 還沒信任這個 CA，所以下載時不驗證憑證；改由指紋確認內容
    let tls = ureq::tls::TlsConfig::builder().disable_verification(true).build();
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .tls_config(tls)
        .timeout_global(Some(Duration::from_secs(30)))
        .build()
        .into();
    let pem = agent
        .get(&url)
        .call()
        .with_context(|| format!("下載 {url} 失敗"))?
        .body_mut()
        .read_to_vec()?;
    let fp = fingerprint_pem(&pem)?;
    println!("已下載: {url}");
    println!("SHA-256 指紋: {fp}");
    match want_fp {
        Some(w) if normalize_fp(w) != normalize_fp(&fp) => {
            anyhow::bail!("指紋不符！預期 {w}，可能遭到中間人攻擊，未儲存");
        }
        Some(_) => println!("指紋相符 ✓"),
        None => println!("（未提供 --fingerprint，請自行與 server 啟動時印出的指紋比對）"),
    }
    let out = match out {
        Some(p) => p,
        None => dirs::home_dir().context("找不到家目錄")?.join(format!("{}-ca.crt", crate::auth::NAME)),
    };
    fs::write(&out, &pem).with_context(|| format!("無法寫入 {}", out.display()))?;
    println!("已存到: {}", out.display());
    println!();
    println!("使用方式（不需 sudo）：");
    println!("  curl --cacert {} {base}/api/health", out.display());
    println!("  export REQUESTS_CA_BUNDLE={}", out.display());
    println!("  export NODE_EXTRA_CA_CERTS={}", out.display());
    println!("全系統信任需 sudo，請參考: {base}/trust");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fingerprint_normalize() {
        assert_eq!(normalize_fp("SHA256 Fingerprint=AB:cd:01"), "abcd01");
        assert_eq!(normalize_fp("abcd01"), "abcd01");
    }
}
