#!/bin/sh
# upgrade-daemon.sh — 只升级 root 守护进程 fpcd（GUI 已是新版，无需重装）
#
# 用法：在「终端」里执行（按指纹即可，图形授权框不行）：
#   sudo /Users/ht/WorkBuddy/2026-11-29-22-38-18/macos-fpc-fingerprint/upgrade-daemon.sh
#
# 做完不用重启电脑：脚本会 bootout + bootstrap 直接重启守护进程，
# 然后控制台界面立即能拿到 MON / ACPI / ESP 等全部数据。
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
if [ "$(/usr/bin/id -u)" -ne 0 ]; then
    echo "请用 sudo 运行：sudo $0" >&2
    exit 1
fi

SRC="$HERE/build/fpcd"
if [ ! -x "$SRC" ]; then
    echo "错误：找不到 $SRC，请先 ./build.sh" >&2
    exit 1
fi

echo "== 备份旧 fpcd =="
/bin/cp -f /usr/local/sbin/fpcd /usr/local/sbin/fpcd.bak 2>/dev/null || true

echo "== 安装新 fpcd =="
/bin/cp -f "$SRC" /usr/local/sbin/fpcd
/usr/sbin/chown root:wheel /usr/local/sbin/fpcd
/bin/chmod 755 /usr/local/sbin/fpcd

echo "== 重启守护进程 =="
/bin/launchctl bootout system/com.fpc.fpcd 2>/dev/null || true
i=0
while [ "$i" -lt 25 ] && /bin/launchctl print system/com.fpc.fpcd >/dev/null 2>&1; do
    /bin/sleep 0.2
    i=$((i + 1))
done
/bin/launchctl bootstrap system /Library/LaunchDaemons/com.fpc.fpcd.plist
/bin/launchctl enable system/com.fpc.fpcd 2>/dev/null || true

i=0
while [ "$i" -lt 25 ]; do
    /bin/launchctl print system/com.fpc.fpcd 2>/dev/null | /usr/bin/grep -q 'state = running' && break
    /bin/sleep 0.2
    i=$((i + 1))
done

echo "== 验证新命令 =="
/bin/sleep 1
if [ -S /var/run/fpcd.sock ]; then
    for c in "SYS MON" "SYS ACPI" "SYS ESP" "SYS STATUS"; do
        r=$(printf '%s\n' "$c" | /usr/bin/nc -U /var/run/fpcd.sock 2>/dev/null | /usr/bin/head -c 60)
        case "$r" in
            OK*)   echo "  $c -> OK" ;;
            *)     echo "  $c -> $r" ;;
        esac
    done
else
    echo "  警告：/var/run/fpcd.sock 还没出现"
fi

echo "完成。回到控制台点任意导航页即可看到完整数据。"
echo "如需回滚：sudo cp /usr/local/sbin/fpcd.bak /usr/local/sbin/fpcd && sudo launchctl kickstart -k system/com.fpc.fpcd"
