#!/bin/zsh
# capture.sh — 采一枚指纹存成 PNG 放到桌面（运行后 30 秒内按手指）
set -u
HERE="${0:A:h}"
cd "$HERE" || exit 1

# ---- 定位可执行文件：优先 ./build，其次已安装位置，最后 PATH ----
find_bin() {
    local c
    for c in "${FPC_BIN:-}" "$HERE/build/$1" "$HERE/$1" /usr/local/bin/$1 /usr/local/sbin/$1; do
        [[ -n "$c" && -x "$c" ]] && { print -r -- "$c"; return 0; }
    done
    command -v "$1" 2>/dev/null
}
CAP=$(find_bin fpccap) || { print -u2 "找不到 fpccap：请先执行 ./build.sh"; exit 1; }

# 常驻会话占着 USB，先让它让出设备
PAUSE=/tmp/.fpc.pause
if ! : > "$PAUSE" 2>/dev/null; then
    print -u2 "无法创建 ${PAUSE}（可能被 root 占用）。请先执行：sudo rm -f $PAUSE"
    exit 1
fi
sleep 2
trap 'rm -f "$PAUSE"' EXIT INT TERM

"$CAP" /tmp/fp.pgm 30 "$@" || exit 1
python3 "$HERE/pgm2png.py" /tmp/fp.pgm "$HOME/Desktop/fingerprint.png" 6
open "$HOME/Desktop/fingerprint.png"
