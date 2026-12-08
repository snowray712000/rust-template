# rust-template 的設計背景

## 為什麼做模板

用 prompt 初始化一個 server-client 專案很花 token 與時間，而且每次大部分內容相同。
模板把重複的部分固定下來，新專案只需要改名，再加專案自己的功能。

## 選擇的做法

- **模板本身是可建置、可測試的專案**，不是一堆佔位符。CI 與本機都能直接驗證它；
  不會有「模板壞了卻沒人發現」的狀況。
- **用 `new-project.sh` 做字串替換**，而不是 cookiecutter 之類的工具：只需要 bash、sed、tar，
  不用額外安裝；只用 bash 3.2 相容語法，macOS 也能跑。
- **一組名稱衍生四種寫法**：`my-service` → `MY_SERVICE`（環境變數）、`My-Service`（HTTP 標頭）、
  `my_service`（cookie）。模板內只用 `rust-template` 這組，替換才不會漏。
- **port 用暫時記號替換**，避免新 port 剛好等於另一個舊 port 而被換兩次。
- **`.template-version`** 記錄建立時的模板 commit，之後模板修了 bug 可以用 `git diff` 比對再手動套用
  （換過名稱的檔案無法直接覆蓋）。
- **沒有「無網頁」選項**：每個專案都會有網頁當設定介面，背景服務只是多了 `tokio::spawn` 的工作。
  所以模板取名 `rust-template`，而不是 `rust-web-template`。
- **`web/dist` 要 commit**：CI 與安裝端都不需要 Node.js。

## 模板包含什麼

axum + tokio 後端、Vite + TypeScript 前端（rust-embed 嵌入成單一執行檔）、管理者權限（本機 / 遠端分級、
CSRF 標頭、登入鎖定）、區網 HTTPS（本機 CA）、GitHub Actions 發佈六個平台、`install.sh` / `install.ps1`、
線上自我更新、`start.sh` / `stop.sh`（tmux）、`script/e2e-update.sh` 端到端測試、`CLAUDE.md` 與 ai-log 規則。
各部分的使用方式見 README.md。

## 已知尚未驗證

shellcheck / actionlint、`install.ps1` 與 Windows 的重啟與 zip 路徑、macOS、CI workflow 實際執行、
瀏覽器裡的更新按鈕流程。
