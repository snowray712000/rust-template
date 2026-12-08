#!/usr/bin/env bash
# 用這個模板建立新專案：複製檔案 → 把 rust-template 換成新專案名稱 → git init。
#
#   ./new-project.sh <name> [--owner snowray712000] [--port 8090] [--dest DIR] [--no-git]
#
#   <name>     專案名稱，小寫英文、數字、連字號，例：my-service
#   --owner    GitHub 帳號（寫進 Cargo.toml repository、install 腳本、更新用的 owner/repo），預設 snowray712000
#   --port     release 版預設 port，預設 8090；debug 版用 port-1（開發版與已安裝版可同時跑）
#   --dest     新專案放哪裡，預設是模板旁邊的 ../<name>
#   --no-git   不要 git init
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
while [ $# -gt 0 ]; do
  case "$1" in
    --owner) [ $# -ge 2 ] || die "--owner 需要值"; OWNER=$2; shift 2 ;;
    --port) [ $# -ge 2 ] || die "--port 需要值"; PORT=$2; shift 2 ;;
    --dest) [ $# -ge 2 ] || die "--dest 需要值"; DEST=$2; shift 2 ;;
    --no-git) GIT=0; shift ;;
    -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "未知參數: $1" ;;
    *) [ -z "$NAME" ] || die "只能指定一個專案名稱"; NAME=$1; shift ;;
  esac
done

[ -n "$NAME" ] || die "請給專案名稱：./new-project.sh <name>"
case "$NAME" in
  [a-z]*) ;;
  *) die "名稱要以小寫英文開頭: $NAME" ;;
esac
case "$NAME" in
  *[!a-z0-9-]*) die "名稱只能有小寫英文、數字、連字號: $NAME" ;;
  *-|*--*) die "名稱不能以連字號結尾或連續兩個連字號: $NAME" ;;
esac
[ "$NAME" != rust-template ] || die "名稱不能是 rust-template"
case "$PORT" in ''|*[!0-9]*) die "--port 要是數字" ;; esac
[ "$PORT" -ge 1025 ] && [ "$PORT" -le 65000 ] || die "--port 範圍 1025–65000"
case "$OWNER" in ''|*[!A-Za-z0-9-]*) die "--owner 只能有英數字與連字號" ;; esac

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
echo "  名稱 $NAME / $UPPER / $TITLE / $SNAKE，owner $OWNER，port $PORT（debug $DEV_PORT）"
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
