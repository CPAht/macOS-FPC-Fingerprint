#!/bin/sh
# enroll.sh [次数] — 引导式指纹录入
#
# 传感器只有 5.6x4.4mm，覆盖的只是指尖一小块。
# 所以每次必须按在【同一个位置、同一个角度】，脚本会在每次按压后
# 和第一帧比对，偏离太多就提示往哪边挪，不合格不进库。

set -u
DIR="${FPC_HOME:-/usr/local/etc/fpcprint}"
# 加密卷方案：系统目录里没有模板、而卷已挂载时，自动切到卷内
[ -d /private/var/db/fpctid/store/tpl ] && [ "$DIR" = "/usr/local/etc/fpcprint" ] \
    && DIR=/private/var/db/fpctid/store
TPL="$DIR/tpl"
RAW="$DIR/raw"
N="${1:-5}"
MAXTRY=6
GATE=0.42          # 与参考帧的最低相关度，低于此视为换了位置
QMIN=0.45          # 单帧质量下限
HERE="$(cd "$(dirname "$0")" && pwd)"

# ---- 定位可执行文件：优先 ./build，其次已安装位置，最后 PATH ----
find_bin() {
    for c in "${FPC_BIN:-}" "$HERE/build/$1" "$HERE/$1" "/usr/local/bin/$1" "/usr/local/sbin/$1"; do
        [ -n "$c" ] && [ -x "$c" ] && { printf '%s\n' "$c"; return 0; }
    done
    command -v "$1" 2>/dev/null
}
CAP=$(find_bin fpccap)     || { echo "找不到 fpccap：请先执行 ./build.sh" >&2; exit 1; }
MATCH=$(find_bin fpcmatch) || { echo "找不到 fpcmatch：请先执行 ./build.sh" >&2; exit 1; }

if ! mkdir -p "$TPL" "$RAW" 2>/dev/null; then
    echo "无法创建 $TPL / $RAW —— 属主不对，请先用 root 重跑 ./install.sh" >&2
    exit 1
fi
if [ ! -w "$TPL" ]; then
    echo "$TPL 不可写 —— 请用 root 重跑 ./install.sh 修正属主" >&2
    exit 1
fi
rm -f "$RAW"/enroll_*.pgm

# 常驻会话占着 USB，先让它让出设备，否则 fpccap 打不开
PAUSE=/tmp/.fpc.pause
: > "$PAUSE" 2>/dev/null
sleep 2
trap 'rm -f "$PAUSE"' EXIT INT TERM

# 入库会从 tpl_01 开始覆盖，先把现有模板归档
if ls "$TPL"/tpl_*.tpl >/dev/null 2>&1; then
    BAK="$DIR/tpl.bak.$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$BAK" && cp "$TPL"/tpl_*.tpl "$BAK"/ 2>/dev/null
    printf '已备份现有模板到 %s\n' "$BAK"
fi

say() { printf '%s\n' "$*"; }
beep() { /usr/bin/afplay /System/Library/Sounds/Tink.aiff >/dev/null 2>&1 & }
buzz() { /usr/bin/afplay /System/Library/Sounds/Basso.aiff >/dev/null 2>&1 & }

say "================================================================"
say " 指纹录入（引导式）：需要成功按 ${N} 次"
say ""
say " 传感器面积很小，只拍到指尖约 5.6x4.4mm 的一小块。"
say " 请始终用【同一根手指的同一个位置、同一个角度】垂直按下，"
say " 不要滑动、不要换角度。第一次按的地方就是基准。"
say "================================================================"

ok=0
i=0
ref=""
while [ "$ok" -lt "$N" ]; do
    i=$((i+1))
    if [ "$i" -gt $((N*MAXTRY)) ]; then
        say "重试次数过多，中止。已录入 $ok 帧。"
        break
    fi
    tmp="$RAW/enroll_$(printf '%02d' $((ok+1))).pgm"
    say ""
    if [ "$ok" -eq 0 ]; then
        say "[1/$N] 请按下手指（这一帧是基准，按在你最自然的位置）…"
    else
        say "[$((ok+1))/$N] 请按下手指（保持和刚才同一个位置）…"
    fi
    beep
    if ! "$CAP" "$tmp" 20 >/dev/null 2>&1; then
        say "      X 没检测到手指或取图失败，请重按"
        rm -f "$tmp"; buzz; continue
    fi

    q=$("$MATCH" quality "$tmp" 2>/dev/null | /usr/bin/awk '$1=="Q"{print $2}')
    [ -z "$q" ] && q=0
    if ! /usr/bin/awk -v q="${q:-0}" -v m="$QMIN" 'BEGIN{exit !(q>=m)}'; then
        say "      X 质量 ${q} 偏低（按偏/太干/太湿），请重按"
        rm -f "$tmp"; buzz; continue
    fi

    if [ "$ok" -eq 0 ]; then
        say "      OK 基准帧已记录，质量 ${q}"
        ref="$tmp"; ok=1; beep; continue
    fi

    # 与基准帧比对
    # fpcmatch 用 %+.1f 打印角度，正常一定带符号；这里仍兼容不带正号的情况，
    # 避免某些 locale / 版本下 rot=3.5 解析失败导致角度提示失效。
    line=$("$MATCH" compare "$ref" "$tmp" 2>/dev/null)
    sc=$(printf '%s' "$line" | sed -n 's/.*score=\([0-9.]*\).*/\1/p')
    rot=$(printf '%s' "$line" | sed -n 's/.*rot=\([-+0-9.]*\).*/\1/p')
    dx=$(printf '%s' "$line" | sed -n 's/.*shift=(\([-+0-9]*\),.*/\1/p')
    dy=$(printf '%s' "$line" | sed -n 's/.*shift=([-+0-9]*,\([-+0-9]*\)).*/\1/p')
    [ -z "$sc" ] && sc=0
    [ -z "$dx" ] && dx=0
    [ -z "$dy" ] && dy=0
    [ -z "$rot" ] && rot=0

    if /usr/bin/awk -v s="$sc" -v g="$GATE" 'BEGIN{exit !(s>=g)}'; then
        say "      OK 已采到，质量 ${q}，与基准一致度 ${sc}"
        ok=$((ok+1)); beep
    else
        # 方向提示：dx<0 说明这一次手指偏右（图像内容整体右移）
        hint=""
        case "$dx" in -*) [ "${dx#-}" -ge 6 ] && hint="${hint}左" ;; esac
        [ "$dx" -ge 6 ] && hint="${hint}右"
        case "$dy" in -*) [ "${dy#-}" -ge 6 ] && hint="${hint}上" ;; esac
        [ "$dy" -ge 6 ] && hint="${hint}下"
        if [ -n "$hint" ]; then
            say "      X 一致度只有 ${sc}，这次位置偏了：请往${hint}挪一点再按"
        elif /usr/bin/awk -v r="${rot#-}" 'BEGIN{exit !(r>=8)}'; then
            say "      X 一致度只有 ${sc}，手指角度转歪了（约 ${rot} 度），请按同一角度重按"
        else
            say "      X 一致度只有 ${sc}，纹路对不上，请重按（可能按到了不同位置）"
        fi
        rm -f "$tmp"; buzz
    fi
done

if [ "$ok" -eq 0 ]; then
    say "没有采到有效帧，退出。"; exit 1
fi

say ""
say "=== 入库 ==="
"$MATCH" enroll "$TPL" "$RAW"/enroll_*.pgm

say ""
say "=== 自一致性矩阵（同一位置同一角度，正常应 >= 0.55）==="
set -- "$RAW"/enroll_*.pgm
first=$1
shift
for f in "$@"; do
    printf '  %-14s vs %-14s ' "$(basename "$first")" "$(basename "$f")"
    "$MATCH" compare "$first" "$f" | /usr/bin/awk '{print $1, $2}'
done

say ""
say "模板目录：$TPL"
"$MATCH" list "$TPL"
