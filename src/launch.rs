//! `rust-template --start` / `--stop`：等同原始碼目錄的 ./start.sh / ./stop.sh。
//! 兩支腳本編進執行檔，所以只裝了執行檔、在任何目錄都能用。

use std::ffi::OsString;

/// 第一個參數是 --start / --stop 時，其餘參數原封不動交給腳本（不經過 clap）；成功的話不會返回。
/// 不是這兩個就回 Ok(())。
pub fn dispatch() -> anyhow::Result<()> {
    let mut args = std::env::args_os().skip(1);
    let script = match args.next().as_ref().and_then(|a| a.to_str()) {
        Some("--start") => "start.sh",
        Some("--stop") => "stop.sh",
        _ => return Ok(()),
    };
    run(script, args.collect())
}

#[cfg(unix)]
fn run(script: &str, args: Vec<OsString>) -> anyhow::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    use std::os::unix::process::CommandExt;

    use anyhow::Context;

    // start.sh --restart 會呼叫同資料夾的 ./stop.sh，所以兩支都要寫出。
    // .start.env（上次的輸入）也存在這裡。
    let dir = dirs::data_local_dir().context("找不到使用者資料目錄")?.join(crate::auth::NAME).join("run");
    std::fs::create_dir_all(&dir).with_context(|| format!("無法建立 {}", dir.display()))?;
    for (name, body) in [("start.sh", include_str!("../start.sh")), ("stop.sh", include_str!("../stop.sh"))] {
        // 先寫暫存檔再改名：bash 是邊讀邊執行，不能原地覆寫正在跑的腳本
        let tmp = dir.join(format!(".{name}.{}", std::process::id()));
        std::fs::write(&tmp, body)?;
        std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o755))?;
        std::fs::rename(&tmp, dir.join(name))?;
    }
    let err = std::process::Command::new("bash")
        .arg(dir.join(script))
        .args(args)
        .env("RUST_TEMPLATE_BIN", std::env::current_exe()?)
        .exec();
    Err(err).context("無法執行 bash")
}

#[cfg(not(unix))]
fn run(_script: &str, _args: Vec<OsString>) -> anyhow::Result<()> {
    anyhow::bail!("--start / --stop 需要 bash 與 tmux，只支援 Linux / macOS；Windows 請直接執行 rust-template")
}
