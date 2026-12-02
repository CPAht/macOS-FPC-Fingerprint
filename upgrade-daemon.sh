#!/bin/sh
# upgrade-daemon.sh — 升级 fpcd + FpcUnlock，并修复 FPC 辅助功能授权
#
# 用法（终端里执行一次，指纹/密码只输这一次）：
#   sudo ./upgrade-daemon.sh
#
# 做了三件事：
#   1. 安装新版 fpcd（新增 SYS OCGET / OCSET 等）并重启守护进程；
#   2. 把同一份 FpcUnlock 同时装到 /Applications 和 /usr/local/libexec/fpc，
#      保证登录窗代理与用户态代理的代码哈希一致；
#   3. 把系统辅助功能(TCC)里 com.fpc.unlock 的 csreq 更新成当前二进制的 cdhash。
#      之前 TCC 记的是旧版 cdhash，导致 AXIsProcessTrusted()=0，
#      登录窗指纹通过后密码注入被系统丢弃 —— 这就是"开机用不了"的根因。
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
if [ "$(/usr/bin/id -u)" -ne 0 ]; then
    echo "请用 sudo 运行：sudo $0" >&2
    exit 1
fi

for f in "$HERE/build/fpcd" "$HERE/build/FpcUnlock.app/Contents/MacOS/FpcUnlock"; do
    if [ ! -x "$f" ]; then
        echo "错误：找不到 $f，请先 ./build.sh" >&2
        exit 1
    fi
done

UNLOCK_SRC="$HERE/build/FpcUnlock.app/Contents/MacOS/FpcUnlock"

echo "== 1/4 安装新版 fpcd =="
/bin/cp -f /usr/local/sbin/fpcd /usr/local/sbin/fpcd.bak 2>/dev/null || true
/bin/cp -f "$HERE/build/fpcd" /usr/local/sbin/fpcd
/usr/sbin/chown root:wheel /usr/local/sbin/fpcd
/bin/chmod 755 /usr/local/sbin/fpcd

echo "== 2/4 安装同一份 FpcUnlock（两处同源）=="
/bin/mkdir -p /usr/local/libexec/fpc
/bin/cp -f /usr/local/libexec/fpc/FpcUnlock /usr/local/libexec/fpc/FpcUnlock.bak 2>/dev/null || true
/bin/cp -f "$UNLOCK_SRC" /usr/local/libexec/fpc/FpcUnlock
/usr/sbin/chown root:wheel /usr/local/libexec/fpc/FpcUnlock
/bin/chmod 755 /usr/local/libexec/fpc/FpcUnlock

# /Applications 下的 App 也换成同一份可执行文件，保持 cdhash 一致
if [ -d /Applications/FpcUnlock.app/Contents/MacOS ]; then
    /bin/cp -f "$UNLOCK_SRC" /Applications/FpcUnlock.app/Contents/MacOS/FpcUnlock
    /usr/sbin/chown root:wheel /Applications/FpcUnlock.app/Contents/MacOS/FpcUnlock
    /bin/chmod 755 /Applications/FpcUnlock.app/Contents/MacOS/FpcUnlock
    /usr/bin/codesign --force --sign - /Applications/FpcUnlock.app >/dev/null 2>&1 || true
fi

echo "== 3/4 修复辅助功能授权（TCC csreq）=="
CDHASH=$(/usr/bin/codesign -dv --verbose=4 /usr/local/libexec/fpc/FpcUnlock 2>&1 | /usr/bin/awk -F= '/^CDHash=/{print $2; exit}')
if [ -n "$CDHASH" ]; then
    # csreq 的 -r 后面必须是"文件名"或 -r- 表示从 stdin 读 requirement；
    # 直接 -r "cdhash H..." 会当成文件名而失败，必须用管道喂给 -r-。
    printf 'cdhash H"%s"\n' "$CDHASH" | /usr/bin/csreq -r- -b /tmp/fpc-unlock.csreq || {
        echo "  错误：csreq 生成失败" >&2; exit 1;
    }
    HEX=$(/usr/bin/xxd -p /tmp/fpc-unlock.csreq | /usr/bin/tr -d '\n')
    [ -n "$HEX" ] || { echo "  错误：csreq blob 为空" >&2; exit 1; }
    /usr/bin/sqlite3 '/Library/Application Support/com.apple.TCC/TCC.db' \
        "UPDATE access SET csreq=X'$HEX', auth_value=2, auth_reason=4, last_modified=CAST(strftime('%s','now') AS INTEGER) WHERE service='kTCCServiceAccessibility' AND client='com.fpc.unlock';" || \
        echo "  警告：TCC 更新失败（SIP 完整开启时 root 也改不了），请到 系统设置 → 隐私与安全性 → 辅助功能 手动勾选 FpcUnlock。"
    NOW=$(/usr/bin/sqlite3 '/Library/Application Support/com.apple.TCC/TCC.db' \
        "select hex(csreq) from access where service='kTCCServiceAccessibility' and client='com.fpc.unlock';")
    if [ "$NOW" = "$HEX" ]; then
        echo "  TCC 授权已更新：cdhash $CDHASH"
    else
        echo "  警告：TCC 未生效，当前仍是 $NOW"
    fi
    /usr/bin/killall -HUP tccd 2>/dev/null || true
else
    echo "  警告：取不到 cdhash，跳过 TCC 修复"
fi

echo "== 4/4 重启守护进程 =="
for label in com.fpc.fpcd com.fpc.loginwindow; do
    /bin/launchctl bootout system/$label 2>/dev/null || true
done
/bin/sleep 1
/bin/launchctl bootstrap system /Library/LaunchDaemons/com.fpc.fpcd.plist 2>/dev/null || true
/bin/launchctl bootstrap system /Library/LaunchDaemons/com.fpc.loginwindow.plist 2>/dev/null || true
/bin/launchctl enable system/com.fpc.fpcd 2>/dev/null || true
/bin/launchctl enable system/com.fpc.loginwindow 2>/dev/null || true

/bin/sleep 2
echo "== 验证 =="
if [ -S /var/run/fpcd.sock ]; then
    for c in "SYS MON" "SYS ACPI" "SYS ESP" "SYS STATUS" "SYS OCGET"; do
        r=$(printf '%s\n' "$c" | /usr/bin/nc -U /var/run/fpcd.sock 2>/dev/null | /usr/bin/head -c 70)
        case "$r" in
            OK*)   echo "  $c -> OK" ;;
            *)     echo "  $c -> $r" ;;
        esac
    done
else
    echo "  警告：/var/run/fpcd.sock 还没出现"
fi

echo
echo "完成。若上次登录窗仍失败，重启一次让 TCC 缓存生效即可。"
echo "回滚：sudo cp /usr/local/sbin/fpcd.bak /usr/local/sbin/fpcd && sudo launchctl kickstart -k system/com.fpc.fpcd"
