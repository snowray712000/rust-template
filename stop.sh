#!/usr/bin/env bash
# 停止 ./start.sh 開的 tmux session：先送 Ctrl+C 讓程式正常結束，最多等 5 秒，再清掉 session。
# 只處理自己的 session，不依名稱殺 process。
#
#   ./stop.sh                 預設 session 名稱 rust-template
#   ./stop.sh --name other
set -euo pipefail
cd "$(dirname "$0")"

NAME=rust-template
while [ $# -gt 0 ]; do
  case "$1" in
    --name) [ $# -ge 2 ] || { echo "--name 需要值" >&2; exit 1; }; NAME=$2; shift 2 ;;
    -h|--help) sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "未知參數: $1" >&2; exit 1 ;;
  esac
done

if ! command -v tmux >/dev/null 2>&1 || ! tmux has-session -t "=$NAME" 2>/dev/null; then
  echo "「${NAME}」沒有在執行"
  exit 0
fi

tmux send-keys -t "=$NAME:" C-c
i=0
while [ $i -lt 50 ]; do
  dead=$(tmux display-message -p -t "=$NAME:" '#{pane_dead}' 2>/dev/null || echo gone)
  if [ "$dead" = 1 ] || [ "$dead" = gone ]; then break; fi
  sleep 0.1
  i=$((i + 1))
done
if [ $i -ge 50 ]; then echo "5 秒內沒有結束，強制關閉 session"; fi
tmux kill-session -t "=$NAME" 2>/dev/null || true
echo "已停止「${NAME}」"
