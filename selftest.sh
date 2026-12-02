#!/bin/sh
# selftest.sh — 门限标定：3 次本人按压 + 1 次未录入手指
#
# 注意：fpcd 常驻时会独占 USB 传感器，这里必须先让它让出设备，
#       否则 fpccap 一定打不开（表现为“取图失败”）。
set -u

DIR="${FPC_HOME:-/usr/local/etc/fpcprint}"
# 加密卷方案：系统目录里没有模板、而卷已挂载时，自动切到卷内
[ -d /private/var/db/fpctid/store/tpl ] && [ "$DIR" = "/usr/local/etc/fpcprint" ] \
    && DIR=/private/var/db/fpctid/store
HERE="$(cd "$(dirname "$0")" && pwd)"
RAW="$DIR/raw"
THR="${FPC_THRESHOLD:-0.52}"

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
    echo "模板库为空（$DIR/tpl）：请先运行 ./enroll.sh 5 完成录入" >&2
    exit 1
fi
mkdir -p "$RAW" 2>/dev/null || { echo "无法写入 ${RAW}（属主不对？重跑 install.sh）" >&2; exit 1; }

# ---- 让常驻会话让出设备 ----
PAUSE=/tmp/.fpc.pause
if ! : > "$PAUSE" 2>/dev/null; then
    echo "无法创建 ${PAUSE}（可能被 root 占用）。请先执行：sudo rm -f $PAUSE" >&2
    exit 1
fi
sleep 2
trap 'rm -f "$PAUSE"' EXIT INT TERM

beep() { /usr/bin/afplay /System/Library/Sounds/Tink.aiff >/dev/null 2>&1 & }

echo "================================================"
echo " 第一步：本人手指，连续按 3 次（同位置同角度）"
echo "================================================"
i=1
while [ "$i" -le 3 ]; do
    echo ""
    printf '[%d/3] 请按下手指（用录入时那根、那个位置）…' "$i"
    beep
    f="$RAW/selftest_$i.pgm"
    if "$CAP" "$f" 20 >/dev/null 2>&1; then
        echo " 已采"
        "$MATCH" verify "$DIR/tpl" "$f" "$THR" | sed 's/^/    /'
    else
        echo " 取图失败，跳过"
    fi
    i=$((i + 1))
done

echo ""
echo "================================================"
echo " 第二步：换一根【没有录入过】的手指，按 1 次"
echo " 这一帧用来测误accept，必须被拒绝"
echo "================================================"
printf '请用另一根手指按下…'
beep
imp="$RAW/impostor.pgm"
if "$CAP" "$imp" 20 >/dev/null 2>&1; then
    echo " 已采"
    "$MATCH" verify "$DIR/tpl" "$imp" "$THR" | sed 's/^/    /'
else
    echo " 取图失败"
fi
echo ""
echo "门限：${THR}（可用 FPC_THRESHOLD=0.55 ./selftest.sh 覆盖）"
echo "样本已存：$RAW/selftest_*.pgm  $RAW/impostor.pgm"
