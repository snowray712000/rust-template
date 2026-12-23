#!/usr/bin/env bash
# 在 tmux 的 detached session 裡啟動 rust-template。
#
#   ./start.sh                       互動模式（每項顯示預設值，直接 Enter 採用）
#   ./start.sh -y                    全部用預設或上次的值（沒有 TTY 時自動視為 -y）
#   ./start.sh --host 0.0.0.0 --port 8090 -y
#   START_HOST=0.0.0.0 ./start.sh -y 也可用環境變數
#   ./start.sh --restart             已在執行時重啟
#   ./start.sh --name other          自訂 tmux session 名稱（預設 rust-template）
#
# 上次的輸入記在 .start.env（不含密碼）。只用 bash 3.2 相容語法（macOS 內建 bash）。
set -euo pipefail
cd "$(dirname "$0")"

APP=rust-template
PW_ENV=RUST_TEMPLATE_ADMIN_PASSWORD
STATE_FILE=.start.env

# ---------------------------------------------------------------- 選項清單
# 新增參數只改這張清單。欄位以 | 分隔：
#   變數名（也是環境變數名）| 提示文字 | 預設值 | 對應的命令列參數 | 固定選項（空白分隔；空 = 自由輸入）
OPTIONS=(
  "START_HOST|監聽位址（0.0.0.0 = 給區網用，會自動啟用 HTTPS）|127.0.0.1|--host|127.0.0.1 0.0.0.0"
  "START_PORT|Port|8090|--port|"
  # 例："START_MODEL|LLM 模型名稱|qwen3:8b|--model|"
)

die() { echo "錯誤: $*" >&2; exit 1; }

usage() {
  sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
  echo
  echo "選項："
  for opt in "${OPTIONS[@]}"; do
    IFS='|' read -r var prompt def flag choices <<<"$opt"
    printf '  %-10s %s（預設 %s；環境變數 %s）\n' "$flag" "$prompt" "$def" "$var"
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

if tmux has-session -t "=$NAME" 2>/dev/null; then
  if [ $RESTART = 1 ]; then
    ./stop.sh --name "$NAME"
  else
    echo "tmux session「${NAME}」已在執行。"
    echo "  查看: tmux attach -t $NAME"
    echo "  重啟: ./start.sh --restart"
    exit 0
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
    if [ -n "$choices" ]; then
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

if [ -x "target/release/$APP" ]; then
  CMD=("target/release/$APP")
  WAIT=10
else
  echo "找不到 target/release/${APP}，改用 cargo run --release（第一次會先編譯）"
  CMD=(cargo run --release --)
  WAIT=900
fi
cmdline=$(printf '%q ' "${CMD[@]}" "${ARGS[@]}")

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
  echo "查看: tmux attach -t $NAME    清除: ./stop.sh --name $NAME" >&2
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
if [ "$NAME" = "$APP" ]; then echo "  停止:         ./stop.sh"; else echo "  停止:         ./stop.sh --name $NAME"; fi
printf '%s\n' "$pane" | grep -E 'listening on|區網:|CA 指紋|警告' | sed 's/^/  /' || true
