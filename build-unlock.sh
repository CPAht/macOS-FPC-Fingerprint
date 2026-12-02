#!/bin/sh
# build-unlock.sh — 编译并安装 FpcUnlock.app（锁屏 / 系统认证框指纹代填）
#
#   ./build-unlock.sh              编译 → 提权安装 → 生成 LaunchAgent → 检查授权
#   ./build-unlock.sh --sync-tcc   同上，并把新 cdhash 直写进系统 TCC 库
#                                  （仅 SIP 已关闭的机器可用；默认不碰 TCC）
#
# 说明：adhoc 签名每重编译一次 cdhash 就变，TCC 里的旧记录随之失效，
#       表现为“设置里明明勾着，程序还说没权限”。默认流程改为走系统设置
#       正规授权，安装后会直接把你带到那个开关；--sync-tcc 仅作为
#       SIP 已关闭时的省事选项保留。
set -e

HERE="$(cd "$(dirname "$0")" && pwd)"
APP="$HERE/build/FpcUnlock.app"
BIN="$APP/Contents/MacOS/FpcUnlock"
PLIST="$HERE/src/FpcUnlock-Info.plist"
[ -f "$PLIST" ] || PLIST="$HERE/FpcUnlock.app/Contents/Info.plist"
TARGET="/Applications/FpcUnlock.app"

# ============================ root 阶段 ============================
# 由用户阶段通过 do shell script 同步调用：跑完才返回，不残留任何常驻作业。
if [ "${1:-}" = "--root" ]; then
    UID_="${2:-}"; UNAME_="${3:-}"; HOME_="${4:-}"; SYNC_TCC="${5:-0}"
    if [ -z "$UID_" ] || [ -z "$UNAME_" ] || [ -z "$HOME_" ]; then
        echo "内部参数缺失：--root <uid> <user> <home> [sync_tcc]" >&2
        exit 2
    fi
    GROUP_=$(/usr/bin/id -gn "$UNAME_" 2>/dev/null || echo staff)

    CDHASH=$(codesign -dvvv "$APP" 2>&1 | /usr/bin/awk -F= '/^CDHash=/{print $2; exit}')
    [ -n "$CDHASH" ] || { echo "取不到 cdhash，签名可能失败" >&2; exit 1; }

    # 停掉旧实例；bootout 是异步的，等它真的消失
    /bin/launchctl bootout "gui/$UID_/com.fpc.unlock" 2>/dev/null || true
    pkill -TERM -f "$TARGET/Contents/MacOS/FpcUnlock" 2>/dev/null || true
    i=0
    while pgrep -f "$TARGET/Contents/MacOS/FpcUnlock" >/dev/null 2>&1 && [ "$i" -lt 15 ]; do
        i=$((i + 1)); sleep 0.2
    done
    # 还在就上 KILL：留着旧进程会导致装了新包却仍跑旧二进制
    if pgrep -f "$TARGET/Contents/MacOS/FpcUnlock" >/dev/null 2>&1; then
        pkill -KILL -f "$TARGET/Contents/MacOS/FpcUnlock" 2>/dev/null || true
        sleep 0.5
    fi
    if pgrep -f "$TARGET/Contents/MacOS/FpcUnlock" >/dev/null 2>&1; then
        echo "错误：旧实例杀不掉，请手动结束该进程后再装" >&2
        exit 1
    fi

    /bin/rm -rf "$TARGET"
    /usr/bin/ditto "$APP" "$TARGET"
    /usr/sbin/chown -R root:wheel "$TARGET"
    /bin/chmod -R go-w "$TARGET"
    /usr/bin/xattr -cr "$TARGET" 2>/dev/null || true

    # ---- LaunchAgent：按当前用户动态生成，不再写死 gui/501 与 /Users/ht ----
    LA_DIR="$HOME_/Library/LaunchAgents"
    /bin/mkdir -p "$LA_DIR"
    cat > "$LA_DIR/com.fpc.unlock.plist" <<EOS
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.fpc.unlock</string>
    <key>ProgramArguments</key>
    <array>
        <string>$TARGET/Contents/MacOS/FpcUnlock</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ThrottleInterval</key>
    <integer>10</integer>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
    <key>StandardErrorPath</key>
    <string>$HOME_/Library/Logs/FpcUnlock.stderr.log</string>
    <key>StandardOutPath</key>
    <string>$HOME_/Library/Logs/FpcUnlock.stderr.log</string>
</dict>
</plist>
EOS
    /bin/chmod 644 "$LA_DIR/com.fpc.unlock.plist"
    /usr/sbin/chown "$UNAME_":"$GROUP_" "$LA_DIR/com.fpc.unlock.plist"

    i=0
    while ! /bin/launchctl bootstrap "gui/$UID_" "$LA_DIR/com.fpc.unlock.plist" 2>/dev/null; do
        i=$((i + 1))
        if [ "$i" -ge 10 ]; then
            echo "错误：LaunchAgent 加载失败" >&2
            /bin/launchctl print "gui/$UID_/com.fpc.unlock" 2>&1 | head -6 >&2 || true
            exit 1
        fi
        sleep 0.3
    done
    /bin/launchctl enable "gui/$UID_/com.fpc.unlock" 2>/dev/null || true
    # 兜底：即使上面的 bootstrap 因为"作业已存在"被当成空操作，
    # kickstart -k 也会强制重启，确保跑的是刚装进去的二进制。
    /bin/launchctl kickstart -k "gui/$UID_/com.fpc.unlock" 2>/dev/null || true

    # ---- 可选：直写 TCC（仅 SIP 已关闭时可行，默认不走）----
    TCC_NOTE="skipped"
    if [ "$SYNC_TCC" = "1" ]; then
        DB="/Library/Application Support/com.apple.TCC/TCC.db"
        CSREQ="FADE0C0000000028000000010000000800000014${CDHASH}"
        if [ -w "$DB" ]; then
            /bin/cp "$DB" "/tmp/TCC.db.bak.$(date +%s)"
            if sqlite3 "$DB" "update access set csreq=X'${CSREQ}', auth_value=2, auth_reason=4, flags=0, last_modified=strftime('%s','now') where service='kTCCServiceAccessibility' and client='com.fpc.unlock';" 2>/dev/null; then
                TCC_NOTE="written"
            fi
            killall tccd 2>/dev/null || true
        else
            TCC_NOTE="sip-locked"
        fi
    fi

    echo "installed $TARGET"
    echo "cdhash $CDHASH"
    echo "agent $LA_DIR/com.fpc.unlock.plist"
    echo "tcc $TCC_NOTE"
    exit 0
fi

# ============================ 用户阶段 ============================
# 三个身份变量：正常运行时取当前用户；由 install.sh 以 root 调用时，
# 通过 FPC_UID / FPC_USER / FPC_USER_HOME 传入目标用户（不能装到 /var/root）。
UID_="${FPC_UID:-$(/usr/bin/id -u)}"
UNAME_="${FPC_USER:-$(/usr/bin/id -un)}"
HOME_="${FPC_USER_HOME:-$HOME}"

SYNC_TCC=0
for a in "$@"; do
    case "$a" in
        --sync-tcc) SYNC_TCC=1 ;;
        -h|--help) sed -n '2,11p' "$0"; exit 0 ;;
        *) echo "未知参数：${a}（可用：--sync-tcc）" >&2; exit 2 ;;
    esac
done

echo "== 1. 编译 =="
# 只清这一个产物：build/ 下还有 build.sh 编译好的 fpcd / fpccap / pam_fpc.so，
# 以前这里 rm -rf build 会把它们一起删掉。
/bin/rm -rf "$APP"
/bin/mkdir -p "$APP/Contents/MacOS"
/bin/cp "$PLIST" "$APP/Contents/Info.plist"
mkdir -p "$HERE/build"
CC_LOG="$HERE/build/.compile.log"
if ! clang -fobjc-arc -O2 -mmacosx-version-min=12.0 -arch "$(uname -m)" \
        -framework Cocoa -framework Security -framework OpenDirectory \
        -framework ApplicationServices -framework IOKit \
        -o "$BIN" "$HERE/src/FpcUnlock.m" 2>"$CC_LOG"; then
    echo "编译失败：" >&2
    grep -v "^ *[0-9]* |" "$CC_LOG" | grep -v deprecated | head -20 >&2
    exit 1
fi
grep -v deprecated "$CC_LOG" | head -5 || true
codesign --force --deep --sign - "$APP"
NEW_HASH=$(codesign -dvvv "$APP" 2>&1 | /usr/bin/awk -F= '/^CDHash=/{print $2; exit}')
echo "   cdhash=$NEW_HASH"

echo "== 2. 提权安装 =="
LOG="$HOME_/Library/Logs/FpcUnlock.log"
BEFORE=$(wc -l < "$LOG" 2>/dev/null || echo 0)
case "$HOME_$UNAME_" in
    *" "*|*"'"*) echo "路径或用户名含空格/引号，无法自动提权，请手动以 root 执行 --root 阶段" >&2; exit 1 ;;
esac

# 清掉历史遗留的常驻安装作业（老版本用 launchctl submit，会反复重跑）
launchctl bootout system/fpcdep 2>/dev/null || true
launchctl remove fpcdep 2>/dev/null || true

set +e
# 已经是 root（install.sh 一键安装时）：直接进 --root 阶段，不再绕 sudo。
# 提权优先走 sudo：终端里可以直接用指纹（pam_fpc 已接入 sudo_local），
# 不用再弹那个必须先输密码的图形授权框。
# 只有在没有终端的环境（双击运行、被 GUI 调起）才退回 osascript。
if [ "$(/usr/bin/id -u)" -eq 0 ]; then
    INSTALL_OUT=$(/bin/sh "$HERE/build-unlock.sh" --root "$UID_" "$UNAME_" "$HOME_" "$SYNC_TCC" 2>&1)
elif [ -t 0 ] && command -v sudo >/dev/null 2>&1; then
    echo "   通过 sudo 提权（可直接按指纹）…"
    INSTALL_OUT=$(sudo /bin/sh "$HERE/build-unlock.sh" --root "$UID_" "$UNAME_" "$HOME_" "$SYNC_TCC" 2>&1)
else
    INSTALL_OUT=$(osascript -e "do shell script \"/bin/sh '$HERE/build-unlock.sh' --root $UID_ '$UNAME_' '$HOME_' $SYNC_TCC\" with administrator privileges" 2>&1)
fi
INSTALL_RC=$?
set -e
# do shell script 返回的文本用 CR 作行分隔，转回 LF 才能逐行判断
INSTALL_OUT=$(printf '%s' "$INSTALL_OUT" | tr '\r' '\n')
if [ "$INSTALL_RC" -ne 0 ]; then
    echo "安装失败：" >&2
    printf '%s\n' "$INSTALL_OUT" | sed 's/^/   /' >&2
    exit 1
fi
printf '%s\n' "$INSTALL_OUT" | sed 's/^/   /'
if ! printf '%s\n' "$INSTALL_OUT" | grep -q "^cdhash $NEW_HASH$"; then
    echo "错误：装上去的 cdhash 与刚编译出来的不一致" >&2
    exit 1
fi
TCC_STATE=$(printf '%s\n' "$INSTALL_OUT" | /usr/bin/awk '/^tcc /{print $2}')

echo "== 3. 辅助功能授权 =="
sleep 2

# 用客户端自己的日志判断，而不是在脚本里调 AX API ——
# 从终端里调用时权限归属可能被算到终端头上，得出假结果。
FRESH=$(tail -n +"$((BEFORE + 1))" "$LOG" 2>/dev/null || true)
case "$FRESH" in
    *"尚未授予辅助功能权限"*)
        echo "   检测到未授权，正在打开系统设置…"
        "$TARGET/Contents/MacOS/FpcUnlock" --request-ax >/dev/null 2>&1 || true
        open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility" 2>/dev/null || true
        echo "   请在「隐私与安全性 › 辅助功能」里勾上 FpcUnlock。"
        echo "   勾上后无需重启程序，2 秒内会自动生效。"
        if [ "$TCC_STATE" = "sip-locked" ]; then
            echo "   （--sync-tcc 未生效：SIP 开着，系统 TCC 库不可写，只能人工勾选）"
        fi
        ;;
    *"已启用"*|*"辅助功能权限已就绪"*)
        echo "   已授权，解锁引擎在跑"
        ;;
    *)
        echo "   无法从日志判断授权状态。请看菜单栏的指纹图标："
        echo "   图标正常＝已授权；窗口提示“尚未授予辅助功能权限”＝去系统设置勾选。"
        ;;
esac

echo "== 完成 =="
echo "  密码请用：sudo fpctid passwd   （写进加密卷，不落钥匙串）"
echo "  日志：$LOG"
