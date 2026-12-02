#!/bin/sh
# verify.sh [门限] — 采一帧并与已录模板比对（用于门限标定和日常验证）
set -u

DIR="${FPC_HOME:-/usr/local/etc/fpcprint}"
# 加密卷方案：系统目录里没有模板、而卷已挂载时，自动切到卷内
[ -d /private/var/db/fpctid/store/tpl ] && [ "$DIR" = "/usr/local/etc/fpcprint" ] \
    && DIR=/private/var/db/fpctid/store
HERE="$(cd "$(dirname "$0")" && pwd)"
THR="${1:-${FPC_THRESHOLD:-0.42}}"
OUT="$DIR/raw/verify_$$.pgm"

# ---- 定位可执行文件：优先 ./build，其次已安装位置，最后 PATH ----
find_bin() {
    for c in "${FPC_BIN:-}" "$HERE/build/$1" "$HERE/$1" "/usr/local/bin/$1" "/usr/local/sbin/$1"; do
        [ -n "$c" ] && [ -x "$c" ] && { printf '%s\n' "$c"; return 0; }
    done
    command -v "$1" 2>/dev/null
}
CAP=$(find_bin fpccap)     || { echo "找不到 fpccap：请先执行 ./build.sh" >&2; exit 1; }
MATCH=$(find_bin fpcmatch) || { echo "找不到 fpcmatch：请先执行 ./build.sh" >&2; exit 1; }

if ! ls "$DIR"/tpl/*.tpl >/dev/null 2>&1; then
    echo "模板库为空（$DIR/tpl）：请先运行 ./enroll.sh 5" >&2
    exit 1
fi
if ! mkdir -p "$DIR/raw" 2>/dev/null; then
    echo "无法写入 $DIR/raw —— 属主不对，请用 root 重跑 ./install.sh" >&2
    exit 1
fi

# ---- 常驻会话占着 USB，先让它让出设备 ----
PAUSE=/tmp/.fpc.pause
if ! : > "$PAUSE" 2>/dev/null; then
    echo "无法创建 ${PAUSE}（可能被 root 占用）。请先执行：sudo rm -f $PAUSE" >&2
    exit 1
fi
sleep 2
trap 'rm -f "$PAUSE"' EXIT INT TERM

printf '请按下手指…'
/usr/bin/afplay /System/Library/Sounds/Tink.aiff >/dev/null 2>&1 &
if ! "$CAP" "$OUT" 20 >/dev/null 2>&1; then
    echo " 取图失败"
    exit 1
fi
echo " 已采"
"$MATCH" verify "$DIR/tpl" "$OUT" "$THR"
rc=$?
[ "$rc" -eq 0 ] && /usr/bin/afplay /System/Library/Sounds/Glass.aiff >/dev/null 2>&1 &
[ "$rc" -ne 0 ] && /usr/bin/afplay /System/Library/Sounds/Basso.aiff >/dev/null 2>&1 &
exit "$rc"
