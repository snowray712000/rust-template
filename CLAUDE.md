# rust-template — 給 AI 助手的專案慣例

## ai-log
- 使用者說「更新文件」時，才把這個 session 的內容寫成 log 放 `ai-log/`，並更新 `ai-log/index.md`；沒說不要自己寫。log 要 commit。
- 一個 session 多個主題（目標不同、改到的模組不同、中間有發版）→ 切成多份，每個主題一份。同一天依序 a, b, c…。
  這個 session 已寫過的 log 若後來又有進展，新增一份，不改寫舊的。
- 路徑：`ai-log/<年>/s<季>/<YYMMDD><a,b,c...>_<英文 slug>.md`（季 = 日曆季度，s1 = 1–3 月）。
  slug 小寫英文加底線，有發版就加版本號，例：`ai-log/2026/s4/261208a_project_init_v010.md`。
- 單份內容（簡短）：標題（日期、涉及的專案/檔案）、**User request**、**Decisions & rationale**（含被否決的方案）、
  **Results**（實測數字、驗證方式）、**Not done / not verified**（不要假裝完成）。
- index.md 每條：`- [路徑](路徑) — 一兩句摘要（含版本號）`，下一行縮排 `Keywords:`（檔名、函式、套件、錯誤訊息、平台）。路徑相對 index.md，新的加在最後。
- 開新 session 接續工作：先看 `ai-log/index.md`，用 Keywords 找相關 log 再讀。

## 技術選型（不要自己換）
- 後端 Rust + axum + tokio + clap(derive)；前端 .html + .ts + .css + Vite，不引入 React / Vue（需要先問）。
- 前端以 rust-embed 嵌入，單一執行檔；`web/dist` 要 commit（改前端後 `cd web && npm run build` 一起 commit）。
- 版本號只放 `Cargo.toml`（UI 與 `/api/version` 都讀它）。
- `doc/Versions.md`：`## x.y.z` 開一版，下面一行一條，反引號內顯示成 code，include_str! 編進執行檔。
  中間碼奇數（x.奇數.y）的版本在更新紀錄視窗預設顯示；偶數版本要勾「細節」才顯示。發版時要更新它。
- TLS 用 ring 後端，不用 aws-lc-rs。

## 規則
- 所有 API 在 `/api/` 下；錯誤回 JSON `{ "error": "..." }` + 適當 status。
- 新增會改變狀態的端點：一定要呼叫 `auth.guard(&req, Level::Admin | Level::LocalOnly, write)`，沒呼叫算 bug。
  寫入操作要求 `X-Rust-Template-Requested: 1`（Bearer 除外）。
- 檔名契約三處一致：`.github/workflows/release.yml`、`Cargo.toml` `[package.metadata.binstall]`、`src/update.rs::asset_name`（install.sh / install.ps1 同規則）。
- start.sh / stop.sh 只用 bash 3.2 相容語法（變數後面緊接中文或全形標點要寫 `${VAR}`，否則 macOS 會報 unbound variable）；不使用 sudo。
  兩支腳本用 include_str! 編進執行檔，`rust-template --start / --stop`（src/launch.rs）執行它們，所以改完腳本要重新編譯；Cargo.toml `include` 要有 start.sh、stop.sh。新增啟動參數只改 start.sh 的 `OPTIONS` 清單。
- 沒有使用者同意，不要 push tag 或建立 Release；不要自動執行 `trust --install`。

## 測試
- `cargo test`、`sh script/test-install.sh`、`script/e2e-update.sh`（假 release server 端到端）。
