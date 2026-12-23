#!/usr/bin/env bash
# 在 tmux 的 detached session 裡啟動 rust-template。
#
#   ./start.sh                       互動模式（每項顯示預設值，直接 Enter 採用）
#   ./start.sh -y                    全部用預設或上次的值（沒有 TTY 時自動視為 -y）
#   ./start.sh --host 0.0.0.0 --port 8090 -y
#   ./start.sh --host 127.0.0.1,192.168.1.5 -y   監聽多個位址（互動模式可輸入編號 1,3）
#   START_HOST=0.0.0.0 ./start.sh -y 也可用環境變數
#   ./start.sh --restart             已在執行時直接重開，不詢問（互動模式才會詢問；-y 本來就重開）
#   ./start.sh --name other          自訂 tmux session 名稱（預設 rust-template）
#
# `rust-template --start` 執行的就是這支（編進執行檔，見 src/launch.rs）。
# 上次的輸入記在 .start.env（不含密碼）。只用 bash 3.2 相容語法（macOS 內建 bash）。
set -euo pipefail
cd "$(dirname "$0")"

APP=rust-template
PW_ENV=RUST_TEMPLATE_ADMIN_PASSWORD
STATE_FILE=.start.env

# `rust-template --start` 會給執行檔路徑；unset 是避免它傳進 tmux server，影響之後的 ./start.sh
BIN=${RUST_TEMPLATE_BIN:-}
unset RUST_TEMPLATE_BIN
if [ -n "$BIN" ]; then
  START_CMD="$APP --start"
  STOP_CMD="$APP --stop"
else
  START_CMD=./start.sh
  STOP_CMD=./stop.sh
fi

# ---------------------------------------------------------------- 選項清單
# 新增參數只改這張清單。欄位以 | 分隔：
#   變數名（也是環境變數名）| 提示文字 | 預設值 | 對應的命令列參數 | 固定選項（空白分隔；空 = 自由輸入；@hosts = 本機位址清單，可多選）
OPTIONS=(
  "START_HOST|監聽位址（127.0.0.1 以外會自動啟用 HTTPS）|127.0.0.1|--host|@hosts"
  "START_PORT|Port|8090|--port|"
  # 例："START_MODEL|LLM 模型名稱|qwen3:8b|--model|"
)

die() { echo "錯誤: $*" >&2; exit 1; }

usage() {
  sed -n '2,13p' "$0" | sed -e 's/^# \{0,1\}//' -e "s|\./start\.sh|$START_CMD|g"
  echo
  echo "選項："
  for opt in "${OPTIONS[@]}"; do
    IFS='|' read -r var prompt def flag choices <<<"$opt"
    printf '  %-10s %s（預設 %s；環境變數 %s）\n' "$flag" "$prompt" "$def" "$var"
  done
}

# ---------------------------------------------------------------- 本機位址
# 每行「IPv4 介面名稱」，不含 loopback 與 link-local（169.254）。Linux 用 ip，macOS 用 ifconfig。
list_ips() {
  if command -v ip >/dev/null 2>&1; then
    ip -4 -o addr show 2>/dev/null | awk '{ split($4, a, "/"); print a[1], $2 }'
  else
    ifconfig 2>/dev/null | awk '/^[^ \t]/ { sub(/:.*/, "", $1); dev = $1 } $1 == "inet" { print $2, dev }'
  fi | grep -v -e '^127\.' -e '^169\.254\.' || true
}

# 互動選擇監聽位址，可多選（1,3）。$1 = 提示，$2 = 目前的值（逗號分隔）。結果放在 PICKED。
pick_hosts() {
  local ips=() notes=() ip dev i n ans item picked bad
  ips=(127.0.0.1 0.0.0.0)
  notes=("只有本機" "全部介面")
  while read -r ip dev; do
    [ -n "$ip" ] || continue
    ips+=("$ip"); notes+=("$dev")
  done <<<"$(list_ips)"
  echo "$1："
  n=${#ips[@]}
  for ((i = 0; i < n; i++)); do
    mark=""; case ",$2," in *",${ips[$i]},"*) mark="  ← 目前" ;; esac
    printf '  %d) %-16s %s%s\n' $((i + 1)) "${ips[$i]}" "${notes[$i]}" "$mark"
  done
  while :; do
    read -r -p "選擇編號（可多選，如 1,3）或直接輸入位址 [$2]: " ans
    if [ -z "$ans" ]; then PICKED=$2; return; fi
    picked=""; bad=""
    for item in ${ans//,/ }; do
      case "$item" in
        *[!0-9]*) ;;
        *)
          if [ "$item" -ge 1 ] && [ "$item" -le "$n" ]; then item=${ips[$((item - 1))]}; else bad=$item; fi
          ;;
      esac
      case ",$picked," in *",$item,"*) ;; *) picked=${picked:+$picked,}$item ;; esac
    done
    if [ -n "$bad" ]; then echo "沒有編號 $bad"; continue; fi
    [ -n "$picked" ] || continue
    case ",$picked," in *,0.0.0.0,*) picked=0.0.0.0 ;; esac
    PICKED=$picked
    return
  done
}

# 位址已經不在這台機器上（例如 DHCP 換了 IP）就停在這裡，不要先把舊服務關掉
check_hosts() {
  local known h
  known=$(list_ips | awk '{ print $1 }')
  [ -n "$known" ] || return 0
  for h in ${1//,/ }; do
    case "$h" in 127.*|0.0.0.0|*:*) continue ;; esac
    printf '%s\n' "$known" | grep -qxF "$h" ||
      die "這台機器目前沒有位址 ${h}（可用: $(echo $known)）。請用互動模式重選，或用 --host 指定"
  done
}

# ---------------------------------------------------------------- 參數
NAME=$APP
RESTART=0
YES=0

# 1) 環境變數：有給就視為已指定
for opt in "${OPTIONS[@]}"; do
  IFS='|' read -r var prompt def flag choices <<<"$opt"
  if [ -n "${!var:-}" ]; then printf -v "SET_$var" '%s' 1; fi
done

# 2) 旗標
while [ $# -gt 0 ]; do
  case "$1" in
    --name) [ $# -ge 2 ] || die "--name 需要值"; NAME=$2; shift 2 ;;
    --restart) RESTART=1; shift ;;
    -y|--yes) YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      matched=0
      for opt in "${OPTIONS[@]}"; do
        IFS='|' read -r var prompt def flag choices <<<"$opt"
        if [ "$1" = "$flag" ]; then
          [ $# -ge 2 ] || die "$flag 需要值"
          printf -v "$var" '%s' "$2"
          printf -v "SET_$var" '%s' 1
          matched=1
          break
        fi
      done
      [ $matched = 1 ] || die "未知參數: $1（--help 看用法）"
      shift 2
      ;;
  esac
done

# 沒有 TTY（例如 ssh host ./start.sh）時自動視為 -y
if [ ! -t 0 ]; then YES=1; fi

# 3) 上次的值（.start.env），只填沒被指定的
if [ -f "$STATE_FILE" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    key=${line%%=*}
    val=${line#*=}
    for opt in "${OPTIONS[@]}"; do
      IFS='|' read -r var prompt def flag choices <<<"$opt"
      set_var="SET_$var"
      if [ "$key" = "$var" ] && [ -z "${!set_var:-}" ]; then printf -v "$var" '%s' "$val"; fi
    done
  done <"$STATE_FILE"
fi

# 4) 預設值
for opt in "${OPTIONS[@]}"; do
  IFS='|' read -r var prompt def flag choices <<<"$opt"
  if [ -z "${!var:-}" ]; then printf -v "$var" '%s' "$def"; fi
done

# ---------------------------------------------------------------- tmux
if ! command -v tmux >/dev/null 2>&1; then
  echo "需要 tmux，請先安裝：" >&2
  if [ "$(uname)" = Darwin ]; then echo "  brew install tmux" >&2; else echo "  sudo apt install tmux" >&2; fi
  exit 1
fi

# 已在執行：問要重開還是取消（預設重開；-y 或 --restart 不問）。
# 這裡只記下決定，等選項都問完才關舊的，中途 Ctrl+C 不會讓服務停掉。
RUNNING=0
if tmux has-session -t "=$NAME" 2>/dev/null; then
  RUNNING=1
  if [ $YES = 0 ] && [ $RESTART = 0 ]; then
    echo "tmux session「${NAME}」已在執行："
    echo "  1) 關閉再重開  ← 預設"
    echo "  2) 取消"
    while :; do
      read -r -p "選擇編號 [1]: " ans
      case "$ans" in
        ''|1) break ;;
        2) echo "已取消，原本的服務繼續執行（查看: tmux attach -t ${NAME}）"; exit 0 ;;
        *) echo "請輸入 1 或 2" ;;
      esac
    done
  fi
fi

# ---------------------------------------------------------------- 互動
PW=""
if [ $YES = 0 ]; then
  for opt in "${OPTIONS[@]}"; do
    IFS='|' read -r var prompt def flag choices <<<"$opt"
    set_var="SET_$var"
    [ -z "${!set_var:-}" ] || continue
    cur=${!var}
    if [ "$choices" = @hosts ]; then
      pick_hosts "$prompt" "$cur"
      cur=$PICKED
    elif [ -n "$choices" ]; then
      echo "${prompt}："
      i=0
      for c in $choices; do
        i=$((i + 1))
        mark=""; [ "$c" = "$cur" ] && mark="  ← 目前"
        echo "  $i) $c$mark"
      done
      read -r -p "選擇編號或直接輸入 [$cur]: " ans
      if [ -n "$ans" ]; then
        case "$ans" in
          *[!0-9]*) cur=$ans ;;
          *)
            i=0; picked=""
            for c in $choices; do i=$((i + 1)); [ "$i" = "$ans" ] && picked=$c; done
            if [ -n "$picked" ]; then cur=$picked; else cur=$ans; fi
            ;;
        esac
      fi
    else
      read -r -p "$prompt [$cur]: " ans
      [ -z "$ans" ] || cur=$ans
    fi
    printf -v "$var" '%s' "$cur"
  done

  # 管理密碼：不存進 .start.env 或任何檔案；有輸入才交給 server
  read -r -s -p "管理密碼（Enter 沿用目前的）: " PW; echo
  if [ -n "$PW" ]; then
    read -r -s -p "再輸入一次: " PW2; echo
    [ "$PW" = "$PW2" ] || die "兩次輸入的密碼不同"
  fi
fi

check_hosts "$START_HOST"

# 記住這次的輸入（不含密碼）
{
  echo "# ./start.sh 上次的輸入（自動產生，不含密碼）"
  for opt in "${OPTIONS[@]}"; do
    IFS='|' read -r var prompt def flag choices <<<"$opt"
    echo "$var=${!var}"
  done
} >"$STATE_FILE"

# ---------------------------------------------------------------- 啟動
ARGS=()
for opt in "${OPTIONS[@]}"; do
  IFS='|' read -r var prompt def flag choices <<<"$opt"
  ARGS+=("$flag" "${!var}")
done

if [ -n "$BIN" ]; then
  CMD=("$BIN")
  WAIT=10
elif [ -x "target/release/$APP" ]; then
  CMD=("target/release/$APP")
  WAIT=10
else
  echo "找不到 target/release/${APP}，改用 cargo run --release（第一次會先編譯）"
  CMD=(cargo run --release --)
  WAIT=900
fi
cmdline=$(printf '%q ' "${CMD[@]}" "${ARGS[@]}")

if [ $RUNNING = 1 ]; then ./stop.sh --name "$NAME"; fi

fifo_dir=""
writer=""
cleanup() {
  if [ -n "$writer" ]; then kill "$writer" 2>/dev/null || true; fi
  if [ -n "$fifo_dir" ]; then rm -rf "$fifo_dir"; fi
}
trap cleanup EXIT

if [ -n "$PW" ]; then
  # 密碼經由 FIFO 交給 session 裡的程式：不出現在命令列（ps）也不落地成檔案
  fifo_dir=$(mktemp -d)
  chmod 700 "$fifo_dir"
  mkfifo -m 600 "$fifo_dir/pw"
  inner="IFS= read -r $PW_ENV < $(printf '%q' "$fifo_dir/pw"); export $PW_ENV; exec $cmdline"
else
  inner="exec $cmdline"
fi

# 先開一個空 session、設好 remain-on-exit，再換成真正的程式（程式立刻當掉也能看到畫面）
tmux new-session -d -s "$NAME" -x 220 -y 50 -c "$PWD" -e "PATH=$PATH"
tmux set-window-option -t "=$NAME:" remain-on-exit on >/dev/null
tmux respawn-pane -k -t "=$NAME:" -c "$PWD" bash -c "$inner"

if [ -n "$PW" ]; then
  printf '%s\n' "$PW" >"$fifo_dir/pw" &
  writer=$!
fi

# ---------------------------------------------------------------- 確認啟動成功
fail() {
  echo "啟動失敗：$*" >&2
  echo "---- tmux 畫面最後 40 行 ----" >&2
  tmux capture-pane -p -t "=$NAME:" -S -40 2>/dev/null | grep -v "^$" >&2 || true
  echo "----" >&2
  echo "查看: tmux attach -t $NAME    清除: $STOP_CMD --name $NAME" >&2
  exit 1
}

url=""
deadline=$((SECONDS + WAIT))
health_deadline=""
while :; do
  pane=$(tmux capture-pane -p -t "=$NAME:" -S -200 2>/dev/null || true)
  dead=$(tmux display-message -p -t "=$NAME:" '#{pane_dead}' 2>/dev/null || echo 1)
  if [ -z "$url" ]; then
    url=$(printf '%s\n' "$pane" | sed -n 's/.* listening on \(https\{0,1\}:\/\/[^ ]*\).*/\1/p' | tail -1)
    if [ -n "$url" ]; then health_deadline=$((SECONDS + 10)); fi
  fi
  if [ -n "$url" ]; then
    if ! command -v curl >/dev/null 2>&1; then
      echo "（沒有 curl，略過 health check）"
      break
    fi
    if [ "$(curl -fsSk --max-time 2 "$url/api/health" 2>/dev/null || true)" = ok ]; then break; fi
    [ "$SECONDS" -lt "$health_deadline" ] || fail "$url/api/health 10 秒內沒有回 ok"
  fi
  [ "$dead" != 1 ] || fail "程式已結束"
  [ "$SECONDS" -lt "$deadline" ] || fail "等待 $WAIT 秒仍未啟動"
  sleep 0.3
done

echo "已啟動 $APP"
echo "  tmux session: $NAME"
echo "  查看畫面:     tmux attach -t $NAME   （離開按 Ctrl+b 再按 d）"
if [ "$NAME" = "$APP" ]; then echo "  停止:         $STOP_CMD"; else echo "  停止:         $STOP_CMD --name $NAME"; fi
printf '%s\n' "$pane" | grep -E 'listening on|區網:|CA 指紋|警告' | sed 's/^/  /' || true
