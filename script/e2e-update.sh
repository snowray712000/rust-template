#!/usr/bin/env bash
# 端到端測試：線上更新 + 管理者權限 + install.sh，全部指向本機假的 release server（不依賴真的 GitHub）。
#
#   script/e2e-update.sh [工作目錄]
#
# 流程：
#   1. 目前的 target/release/rust-template 當「新版」，打包成 Release 檔（tar.gz + .sha256）。
#   2. 複製專案、把 Cargo.toml 版本降一版後重新編譯，當「舊版」。
#   3. python3 http.server 當假的 GitHub API（RUST_TEMPLATE_UPDATE_API 指向它）。
#   4. 舊版以 --https 啟動，用 curl --resolve <區網IP>:<port>:127.0.0.1 讓本機連線被當成遠端：
#        不帶憑證 POST /api/update → 401
#        session cookie 但缺 X-Rust-Template-Requested → 403
#        Bearer → 成功，約 2 秒內同一個 port 回報新版，複本 --version 為新版
#      再用 session cookie + 標頭跑一次、本機（https://localhost）不帶憑證跑一次。
#   5. install.sh 對同一個假 server 安裝到暫存目錄。
# 設定檔與憑證放在工作目錄（XDG_CONFIG_HOME / XDG_DATA_HOME），不動到使用者真正的設定。
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
APP=rust-template
HDR="X-Rust-Template-Requested: 1"
PW=e2e-test-password

WORK=${1:-$(mktemp -d)}
mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd)
echo "工作目錄: $WORK"

NEW_VER=$(sed -n 's/^version *= *"\(.*\)"/\1/p' Cargo.toml | head -1)
IFS=. read -r MA MI PA <<<"$NEW_VER"
if [ "$PA" -gt 0 ]; then OLD_VER="$MA.$MI.$((PA - 1))"; elif [ "$MI" -gt 0 ]; then OLD_VER="$MA.$((MI - 1)).99"; else OLD_VER="$((MA - 1)).99.99"; fi
echo "新版 ${NEW_VER}，舊版 $OLD_VER"

NEW_BIN=$ROOT/target/release/$APP
[ -x "$NEW_BIN" ] || { echo "請先 cargo build --release" >&2; exit 1; }
"$NEW_BIN" --version | grep -q "$NEW_VER" || { echo "target/release 的版本不是 ${NEW_VER}，請重新 build" >&2; exit 1; }

export XDG_CONFIG_HOME=$WORK/config
export XDG_DATA_HOME=$WORK/data
TARGET=x86_64-unknown-linux-musl
case "$(uname -m)" in aarch64 | arm64) TARGET=aarch64-unknown-linux-musl ;; esac

# ---------------------------------------------------------------- 1. 新版 Release 檔
REL=$WORK/release
rm -rf "$REL"
mkdir -p "$REL/dl" "$REL/repos/snowray712000/$APP/releases/tags"
pkg=$APP-v$NEW_VER-$TARGET
mkdir -p "$WORK/pkg/$pkg"
cp "$NEW_BIN" README.md "$WORK/pkg/$pkg/"
tar czf "$REL/dl/$pkg.tar.gz" -C "$WORK/pkg" "$pkg"
(cd "$REL/dl" && sha256sum "$pkg.tar.gz" >"$pkg.tar.gz.sha256")
size=$(wc -c <"$REL/dl/$pkg.tar.gz" | tr -d ' ')

# ---------------------------------------------------------------- 2. 舊版
OLD_SRC=$WORK/old-src
if [ ! -x "$OLD_SRC/target/release/$APP" ] || ! "$OLD_SRC/target/release/$APP" --version | grep -q "$OLD_VER"; then
  echo "編譯舊版 $OLD_VER …"
  mkdir -p "$OLD_SRC"
  tar cf - --exclude=./target --exclude=./web/node_modules --exclude=./.git . | tar xf - -C "$OLD_SRC"
  sed -i.bak "0,/^version = \"$NEW_VER\"/s//version = \"$OLD_VER\"/" "$OLD_SRC/Cargo.toml"
  (cd "$OLD_SRC" && cargo build --release --quiet)
fi
OLD_BUILD=$OLD_SRC/target/release/$APP

# ---------------------------------------------------------------- 3. 假 release server
FPORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
cat >"$REL/repos/snowray712000/$APP/releases/latest" <<EOF
{"tag_name":"v$NEW_VER","html_url":"http://127.0.0.1:$FPORT/release","draft":false,"prerelease":false,
 "body":"test, with commas, and {braces}",
 "assets":[
  {"name":"$pkg.tar.gz","size":$size,"browser_download_url":"http://127.0.0.1:$FPORT/dl/$pkg.tar.gz"},
  {"name":"$pkg.tar.gz.sha256","size":100,"browser_download_url":"http://127.0.0.1:$FPORT/dl/$pkg.tar.gz.sha256"}
 ]}
EOF
cp "$REL/repos/snowray712000/$APP/releases/latest" "$REL/repos/snowray712000/$APP/releases/tags/v$NEW_VER"
python3 -m http.server "$FPORT" --bind 127.0.0.1 --directory "$REL" >"$WORK/fake-server.log" 2>&1 &
FAKE_PID=$!
export RUST_TEMPLATE_UPDATE_API=http://127.0.0.1:$FPORT

SERVER_PID=""
cleanup() {
  [ -z "$SERVER_PID" ] || kill "$SERVER_PID" 2>/dev/null || true
  kill "$FAKE_PID" 2>/dev/null || true
}
trap cleanup EXIT

# ---------------------------------------------------------------- 4. 更新測試
COPY=$WORK/copy/$APP
mkdir -p "$WORK/copy"
PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
LANIP=$(hostname -I 2>/dev/null | awk '{print $1}')
[ -n "$LANIP" ] || LANIP=$(ipconfig getifaddr en0)
CA=$XDG_DATA_HOME/$APP/tls/ca.crt
REMOTE="https://$LANIP:$PORT"
RESOLVE=(--cacert "$CA" --resolve "$LANIP:$PORT:127.0.0.1")
pass=0
failn=0
ok() { echo "  ✓ $*"; pass=$((pass + 1)); }
bad() { echo "  ✗ $*"; failn=$((failn + 1)); }
expect() { # expect <說明> <預期 status> <實際 status>
  if [ "$2" = "$3" ]; then ok "$1 → $3"; else bad "$1 → $3（預期 $2）"; fi
}

start_old() { # start_old [環境變數...]
  cp "$OLD_BUILD" "$COPY"
  "$COPY" --version | grep -q "$OLD_VER" || { echo "複本版本錯誤" >&2; exit 1; }
  env "$@" "$COPY" --https --port "$PORT" >>"$WORK/server.log" 2>&1 &
  SERVER_PID=$!
  for _ in $(seq 50); do
    curl -fsS "${RESOLVE[@]}" "$REMOTE/api/health" >/dev/null 2>&1 && return 0
    sleep 0.2
  done
  echo "舊版沒有起來，log:" >&2
  tail -20 "$WORK/server.log" >&2
  exit 1
}

wait_new() { # 約 2 秒內同一個 port 回報新版
  local t0=$SECONDS v=""
  for _ in $(seq 50); do
    v=$(curl -fsS "${RESOLVE[@]}" "$REMOTE/api/version" 2>/dev/null || true)
    [ "$v" = "$NEW_VER" ] && break
    sleep 0.1
  done
  if [ "$v" = "$NEW_VER" ]; then ok "同一個 port 回報新版 ${v}（約 $((SECONDS - t0)) 秒）"; else bad "等不到新版（最後 /api/version = '$v'）"; fi
  if "$COPY" --version | grep -q "$NEW_VER"; then ok "複本 --version = $("$COPY" --version)"; else bad "複本 --version = $("$COPY" --version)"; fi
}

stop_server() {
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=""
}

code() { curl -s -o "$WORK/last-body" -w '%{http_code}' "$@"; }

echo "== 第 1 輪：遠端（curl --resolve $LANIP:$PORT:127.0.0.1）"
: >"$WORK/server.log"
start_old RUST_TEMPLATE_ADMIN_PASSWORD="$PW"
grep -q "已更新管理密碼" "$WORK/server.log" && ok "啟動時收到密碼環境變數並寫入雜湊" || bad "沒有寫入密碼雜湊"
grep -rq "$PW" "$XDG_CONFIG_HOME" && bad "設定檔裡有明文密碼" || ok "設定檔裡沒有明文密碼"

expect "GET /api/auth（遠端）" 200 "$(code "${RESOLVE[@]}" "$REMOTE/api/auth")"
grep -q '"local":false' "$WORK/last-body" && ok "被判定為遠端" || bad "沒被判定為遠端: $(cat "$WORK/last-body")"
expect "GET /api/update（訪客）" 200 "$(code "${RESOLVE[@]}" "$REMOTE/api/update")"
grep -q '"hasUpdate":true' "$WORK/last-body" && grep -q '"canApply":false' "$WORK/last-body" \
  && ok "訪客 hasUpdate=true、canApply=false" || bad "訪客 /api/update: $(cat "$WORK/last-body")"
expect "POST /api/update 不帶任何憑證" 401 "$(code "${RESOLVE[@]}" -X POST -H "$HDR" "$REMOTE/api/update")"
expect "POST /api/update 錯誤的 Bearer" 401 "$(code "${RESOLVE[@]}" -X POST -H "Authorization: Bearer wrong" "$REMOTE/api/update")"
expect "POST /api/login 錯誤密碼" 401 "$(code "${RESOLVE[@]}" -X POST -H "$HDR" -H 'Content-Type: application/json' -d '{"password":"nope"}' "$REMOTE/api/login")"
expect "POST /api/login 缺標頭" 403 "$(code "${RESOLVE[@]}" -X POST -H 'Content-Type: application/json' -d "{\"password\":\"$PW\"}" "$REMOTE/api/login")"
JAR=$WORK/cookies.txt
rm -f "$JAR"
expect "POST /api/login 正確密碼" 200 "$(code "${RESOLVE[@]}" -c "$JAR" -X POST -H "$HDR" -H 'Content-Type: application/json' -d "{\"password\":\"$PW\"}" "$REMOTE/api/login")"
grep -q rust_template_session "$JAR" && ok "拿到 session cookie" || bad "沒有 session cookie"
expect "GET /api/update（已登入）" 200 "$(code "${RESOLVE[@]}" -b "$JAR" "$REMOTE/api/update")"
grep -q '"canApply":true' "$WORK/last-body" && ok "已登入 canApply=true" || bad "已登入 /api/update: $(cat "$WORK/last-body")"
expect "POST /api/update session cookie 但缺標頭" 403 "$(code "${RESOLVE[@]}" -b "$JAR" -X POST "$REMOTE/api/update")"
expect "POST /api/update Bearer（不帶標頭）" 200 "$(code "${RESOLVE[@]}" -X POST -H "Authorization: Bearer $PW" "$REMOTE/api/update")"
echo "    回應: $(cat "$WORK/last-body")"
wait_new
stop_server

echo "== 第 2 輪：遠端 session cookie + 標頭"
start_old
rm -f "$JAR"
expect "POST /api/login" 200 "$(code "${RESOLVE[@]}" -c "$JAR" -X POST -H "$HDR" -H 'Content-Type: application/json' -d "{\"password\":\"$PW\"}" "$REMOTE/api/login")"
expect "POST /api/update cookie + 標頭" 200 "$(code "${RESOLVE[@]}" -b "$JAR" -X POST -H "$HDR" "$REMOTE/api/update")"
wait_new
stop_server

echo "== 第 3 輪：本機 https://localhost 不帶任何憑證"
start_old
LOCAL=(--cacert "$CA")
expect "GET /api/auth（本機）" 200 "$(code "${LOCAL[@]}" "https://localhost:$PORT/api/auth")"
grep -q '"local":true' "$WORK/last-body" && ok "被判定為本機" || bad "沒被判定為本機: $(cat "$WORK/last-body")"
expect "POST /api/update 本機不帶標頭" 403 "$(code "${LOCAL[@]}" -X POST "https://localhost:$PORT/api/update")"
expect "POST /api/update 本機帶標頭" 200 "$(code "${LOCAL[@]}" -X POST -H "$HDR" "https://localhost:$PORT/api/update")"
RESOLVE=("${LOCAL[@]}")
REMOTE="https://localhost:$PORT"
wait_new
stop_server

echo "== 其他端點"
"$NEW_BIN" --https --port "$PORT" >>"$WORK/server.log" 2>&1 &
SERVER_PID=$!
sleep 1
expect "GET /ca.crt" 200 "$(code --cacert "$CA" "https://localhost:$PORT/ca.crt")"
expect "GET /trust" 200 "$(code --cacert "$CA" "https://localhost:$PORT/trust")"
for os in Windows macOS Linux Android iOS update-ca-certificates update-ca-trust REQUESTS_CA_BUNDLE NODE_EXTRA_CA_CERTS SHA-256; do
  grep -q "$os" "$WORK/last-body" && ok "/trust 含 $os" || bad "/trust 缺 $os"
done
expect "GET /api/nope → JSON 404" 404 "$(code --cacert "$CA" "https://localhost:$PORT/api/nope")"
grep -q '"error"' "$WORK/last-body" && ok "錯誤回 JSON" || bad "錯誤不是 JSON"
stop_server

echo "== 5. install.sh（假 server，安裝到暫存目錄）"
rm -rf "$WORK/install-bin"
if INSTALL_DIR=$WORK/install-bin sh ./install.sh >"$WORK/install.log" 2>&1 \
  && "$WORK/install-bin/$APP" --version | grep -q "$NEW_VER"; then
  ok "install.sh latest → $("$WORK/install-bin/$APP" --version)"
else
  bad "install.sh 失敗"; cat "$WORK/install.log"
fi
rm -rf "$WORK/install-bin"
if VERSION=v$NEW_VER INSTALL_DIR=$WORK/install-bin sh ./install.sh >"$WORK/install.log" 2>&1; then
  ok "install.sh VERSION=v$NEW_VER"
else
  bad "install.sh VERSION 失敗"; cat "$WORK/install.log"
fi
echo "corrupt" >>"$REL/dl/$pkg.tar.gz"
if INSTALL_DIR=$WORK/install-bad sh ./install.sh >"$WORK/install.log" 2>&1; then
  bad "sha256 不符時 install.sh 應該失敗"
else
  grep -q "sha256 不符" "$WORK/install.log" && ok "sha256 不符時 install.sh 拒絕安裝" || bad "失敗訊息不對: $(tail -3 "$WORK/install.log")"
fi

echo
echo "通過 ${pass}，失敗 $failn"
[ "$failn" = 0 ]
