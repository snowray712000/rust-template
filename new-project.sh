#!/usr/bin/env bash
# 用這個模板建立新專案：複製檔案 → 把 rust-template 換成新專案名稱 → git init。
#
#   ./new-project.sh                      互動模式：依序詢問名稱、port、owner（有預設值，Enter 採用）
#   ./new-project.sh <name> [選項]        有給的項目不再詢問；沒給的在終端機裡會詢問
#   ./new-project.sh <name> -y            全部用預設值，不詢問（沒有終端機時自動視為 -y）
#
#   <name>     專案名稱，小寫英文、數字、連字號，例：my-service（GitHub repo 也用這個名字）
#   --port     release 版預設 port，預設 8090；debug 版用 port-1（開發版與已安裝版可同時跑）
#   --owner    GitHub 帳號（就是 github.com/<帳號>/<name> 的那個帳號），預設 snowray712000。
#              會寫進 Cargo.toml 的 repository、install 腳本、線上更新查詢 release 的 owner/repo
#   --dest     新專案放哪裡，預設是模板旁邊的 ../<name>
#   --no-git   不要 git init
#   -y         不詢問，缺的用預設值
#
# 換掉的衍生名稱（以 my-service 為例）：
#   rust-template → my-service      RUST_TEMPLATE → MY_SERVICE（環境變數）
#   Rust-Template → My-Service（HTTP 標頭 X-My-Service-Requested）    rust_template → my_service（cookie）
# 新專案裡會多一個 .template-version，記錄是從模板的哪個版本建立的，之後要同步模板的修正時用來比對。
# 只用 bash 3.2 相容語法（macOS 內建 bash）。
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
die() { echo "錯誤: $*" >&2; exit 1; }

NAME=""
OWNER=snowray712000
PORT=8090
DEST=""
GIT=1
YES=0
SET_OWNER=0
SET_PORT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --owner) [ $# -ge 2 ] || die "--owner 需要值"; OWNER=$2; SET_OWNER=1; shift 2 ;;
    --port) [ $# -ge 2 ] || die "--port 需要值"; PORT=$2; SET_PORT=1; shift 2 ;;
    --dest) [ $# -ge 2 ] || die "--dest 需要值"; DEST=$2; shift 2 ;;
    --no-git) GIT=0; shift ;;
    -y|--yes) YES=1; shift ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "未知參數: $1" ;;
    *) [ -z "$NAME" ] || die "只能指定一個專案名稱"; NAME=$1; shift ;;
  esac
done
# 沒有終端機（管線、CI）時不詢問
if [ ! -t 0 ]; then YES=1; fi

# 驗證函式：合法回傳 0，否則印出原因並回傳 1
check_name() {
  case "$1" in
    '') echo "請輸入專案名稱"; return 1 ;;
    [a-z]*) ;;
    *) echo "名稱要以小寫英文開頭: $1"; return 1 ;;
  esac
  case "$1" in
    *[!a-z0-9-]*) echo "名稱只能有小寫英文、數字、連字號: $1"; return 1 ;;
    *-|*--*) echo "名稱不能以連字號結尾或連續兩個連字號: $1"; return 1 ;;
  esac
  [ "$1" != rust-template ] || { echo "名稱不能是 rust-template"; return 1; }
}
check_port() {
  case "$1" in ''|*[!0-9]*) echo "port 要是數字"; return 1 ;; esac
  if [ "$1" -ge 1025 ] && [ "$1" -le 65000 ]; then return 0; fi
  echo "port 範圍 1025–65000"; return 1
}
check_owner() {
  case "$1" in ''|*[!A-Za-z0-9-]*) echo "owner 只能有英數字與連字號"; return 1 ;; esac
}

# 詢問：ask <變數名> <檢查函式> <提示> [預設值]；不合法就重問
ask() {
  local var=$1 check=$2 prompt=$3 def=${4:-} ans msg
  while :; do
    if [ -n "$def" ]; then read -r -p "$prompt [$def]: " ans; else read -r -p "$prompt: " ans; fi
    [ -n "$ans" ] || ans=$def
    if msg=$($check "$ans"); then printf -v "$var" '%s' "$ans"; return 0; fi
    echo "  $msg"
  done
}

if [ $YES = 0 ]; then
  [ -n "$NAME" ] || ask NAME check_name "專案名稱（小寫英文、數字、連字號，也是 GitHub repo 名稱，例 my-service）"
  [ $SET_PORT = 1 ] || ask PORT check_port "release 版 port（debug 版會用 port-1）" "$PORT"
  [ $SET_OWNER = 1 ] || ask OWNER check_owner "GitHub 帳號（github.com/<帳號>/$NAME 的帳號）" "$OWNER"
  echo
fi

[ -n "$NAME" ] || die "請給專案名稱：./new-project.sh <name>（或在終端機直接執行進入互動模式）"
msg=$(check_name "$NAME") || die "$msg"
msg=$(check_port "$PORT") || die "--port：$msg"
msg=$(check_owner "$OWNER") || die "--owner：$msg"

[ -n "$DEST" ] || DEST=$(dirname "$HERE")/$NAME
[ ! -e "$DEST" ] || die "$DEST 已存在"

UPPER=$(printf '%s' "$NAME" | tr 'a-z-' 'A-Z_')
SNAKE=$(printf '%s' "$NAME" | tr '-' '_')
TITLE=$(printf '%s' "$NAME" | awk -F- '{ for (i = 1; i <= NF; i++) printf "%s%s%s", (i > 1 ? "-" : ""), toupper(substr($i, 1, 1)), substr($i, 2) }')
DEV_PORT=$((PORT - 1))
API_PORT=$((PORT + 1))

# 模板版本（沒有 git 或沒 commit 時寫 unknown）
if VER=$(git -C "$HERE" rev-parse --short HEAD 2>/dev/null); then
  if [ -n "$(git -C "$HERE" status --porcelain 2>/dev/null)" ]; then VER="$VER-dirty"; fi
else
  VER=unknown
fi

echo "建立 $DEST"
echo "  名稱 $NAME / $UPPER / $TITLE / ${SNAKE}，owner ${OWNER}，port ${PORT}（debug ${DEV_PORT}）"
mkdir -p "$DEST"

# 複製：有 git 就用「已追蹤 + 未被忽略」的檔案清單，不會帶到 target / node_modules / .git
if git -C "$HERE" rev-parse --git-dir >/dev/null 2>&1; then
  (cd "$HERE" && git ls-files -z -co --exclude-standard) | (cd "$HERE" && tar --null -T - -cf -) | tar xf - -C "$DEST"
else
  (cd "$HERE" && tar --exclude=./target --exclude=./web/node_modules --exclude=./.git -cf - .) | tar xf - -C "$DEST"
fi
rm -f "$DEST/new-project.sh" "$DEST/TEMPLATE.md" "$DEST/TEMPLATE-DESIGN.md" "$DEST/.start.env"
# README 開頭的「模板用」段落只屬於模板，新專案不要
sed -i.bak '/<!-- template-only:start -->/,/<!-- template-only:end -->/d' "$DEST/README.md"
rm -f "$DEST/README.md.bak"

cd "$DEST"

# 文字檔清單（testdata 是真實的 GitHub 回應，lock 檔裡有 hash，都不能亂換）
files=()
while IFS= read -r f; do files+=("$f"); done < <(
  grep -rIl . . --exclude-dir=testdata --exclude-dir=.git --exclude-dir=target --exclude-dir=node_modules --exclude=package-lock.json --exclude=Cargo.lock
)

# port：先換成暫時的記號，避免新 port 剛好等於另一個舊 port
sed -i.bak \
  -e "s/rust-template/$NAME/g" \
  -e "s/RUST_TEMPLATE/$UPPER/g" \
  -e "s/Rust-Template/$TITLE/g" \
  -e "s/rust_template/$SNAKE/g" \
  -e "s/8090/@@PORT@@/g" -e "s/8089/@@DEVPORT@@/g" -e "s/8091/@@APIPORT@@/g" \
  -e "s/@@PORT@@/$PORT/g" -e "s/@@DEVPORT@@/$DEV_PORT/g" -e "s/@@APIPORT@@/$API_PORT/g" \
  "${files[@]}"
# owner：install 測試用的是別人的真實資料（lobj-view），不換
for f in "${files[@]}"; do
  [ "$f" = ./script/test-install.sh ] && continue
  sed -i.bak "s/snowray712000/$OWNER/g" "$f"
done
# lock 檔只換專案自己的名稱
sed -i.bak "s/rust-template/$NAME/g" Cargo.lock web/package-lock.json
find . -name '*.bak' -not -path './.git/*' -delete

echo "$VER" >.template-version
chmod +x start.sh stop.sh install.sh script/*.sh

if [ "$GIT" = 1 ]; then
  git init -q -b main
  git remote add origin "https://github.com/$OWNER/$NAME.git"
fi

cat <<EOF

完成。接下來：
  cd $DEST
  cargo test && cargo build --release
  script/e2e-update.sh        # 端到端驗證（假 release server）
  ./start.sh -y               # 在 tmux 啟動，瀏覽器開 http://localhost:$PORT

寫專案自己的功能：在 src/ 新增 <feature>_api.rs，於 main.rs 的 Router 用 .merge(...) 掛上；
管理端點一定要呼叫 auth.guard(...)。前端改完要 cd web && npm run build 並一起 commit。
EOF
