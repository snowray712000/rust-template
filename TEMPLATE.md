# rust-template：怎麼用

個人慣用的 Rust server-client 專案模板（axum + 內嵌 Vite 前端的單一執行檔、管理者權限、HTTPS、
GitHub Release 自動發佈、線上更新、tmux 啟動腳本、ai-log 規則）。模板本身就是一個可建置、可測試的專案，
CI 與本機都能直接驗證它。

## 建立新專案

```bash
git clone https://github.com/snowray712000/rust-template.git
rust-template/new-project.sh                                 # 互動：依序問名稱、port、GitHub 帳號，Enter 採用預設值
rust-template/new-project.sh my-service                      # 只問沒給的項目（-y 則全用預設值不問）
rust-template/new-project.sh my-service --owner someone --port 8100 --dest ~/coding/x
```

腳本會複製檔案、把名稱換成新專案（含環境變數、HTTP 標頭、cookie 名稱、port、GitHub owner/repo）、
`git init`，並寫入 `.template-version`（記錄模板的 commit，之後同步修正用）。接著在新專案：

```bash
cargo test && cargo build --release && script/e2e-update.sh
```

之後跟 AI 說需求時，只要描述專案獨有的功能，例如：「這個專案叫 my-service，功能是 …」。
模板裡的 `CLAUDE.md` 已經帶著專案慣例（權限 guard、檔名契約、ai-log 規則）。

## 背景服務型的專案

專案主要功能是背景執行也一樣用這個模板：網頁固定保留，當作設定與狀態的介面（登入、更新按鈕都已具備），
背景工作自己在 `main.rs` 用 `tokio::spawn` 啟動，設定頁用 `/api/...` 讀寫設定。

## 把模板的修正同步到既有專案

模板修了 bug 或加了功能後，在既有專案裡比對：

```bash
cat .template-version                                    # 專案建立時的模板版本
git -C ../rust-template diff <那個版本> HEAD -- src/auth.rs   # 看模板這段時間改了什麼，手動套用
```

換過名稱的檔案不能直接覆蓋，用 diff 看再套。新專案的 `.template-version` 在你同步後請手動更新。

## 改模板時

- 模板內一律用 `rust-template` 這組名稱（`RUST_TEMPLATE`、`Rust-Template`、`rust_template`），
  `new-project.sh` 靠它們做替換；不要在其他地方寫死專案名稱。
- README.md 開頭 `template-only` 註解之間的段落只屬於模板，`new-project.sh` 會刪掉；設計背景寫在 `TEMPLATE-DESIGN.md`。
- 改完跑：`cargo test`、`sh script/test-install.sh`、`script/e2e-update.sh`，並用 `new-project.sh`
  實際生成一個專案跑過一次。
- `script/testdata/` 是別的 repo 的真實 GitHub 回應，替換時會被略過。
