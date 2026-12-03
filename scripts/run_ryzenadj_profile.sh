#!/bin/zsh
set -euo pipefail

BIN="$HOME/Documents/codex/RyzenAdj/ryzenadj-macos"
LOG_DIR="$HOME/Library/Logs"
LOG_FILE="$LOG_DIR/ryzenadj-macos-app.log"
STATE_DIR="$HOME/Library/Application Support/ryzenadj-macos"
STATE_FILE="$STATE_DIR/active-profile"
STATE_ARGS_FILE="$STATE_DIR/active-args"
PASSWORD_FILE="$HOME/.ryzen/password.txt"

mode="${1:-power-saving}"

mkdir -p "$LOG_DIR"
mkdir -p "$STATE_DIR"

if [[ ! -x "$BIN" ]]; then
  osascript -e 'display alert "未找到 ryzenadj-macos" message "请确认 $HOME/Documents/codex/RyzenAdj/ryzenadj-macos 存在。" as critical'
  exit 1
fi

if [[ ! -r "$PASSWORD_FILE" ]]; then
  osascript -e 'display alert "未找到密码文件" message "请确认 $HOME/.ryzen/password.txt 可读。" as critical'
  exit 1
fi

case "$mode" in
  power-saving)
    args=(--power-saving --tctl-temp=60)
    ;;
  max-performance)
    args=(--max-performance --tctl-temp=90)
    ;;
  custom)
    shift || true
    args=("$@")
    ;;
  *)
    osascript -e 'display alert "未知 RyzenAdj 模式" message "支持: power-saving / max-performance / custom" as critical'
    exit 1
    ;;
esac

{
  echo "[$(date '+%F %T')] mode=$mode args=${args[*]}"
  sudo -S "$BIN" "${args[@]}" < "$PASSWORD_FILE"
} >>"$LOG_FILE" 2>&1

printf '%s\n' "$mode" > "$STATE_FILE"
printf '%s\n' "${args[*]}" > "$STATE_ARGS_FILE"
