#!/bin/sh
# uninstall.sh — 卸载（默认保留指纹模板与加密卷）
#
#   ./uninstall.sh            移除程序、守护进程、PAM 接入与解锁代理
#   ./uninstall.sh --purge    连模板、密码、加密卷、日志一起删掉
#
# 默认不清数据，是因为重新装回来就不用再录一次指纹。
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
PURGE=0
for a in "$@"; do
    case "$a" in
        --purge) PURGE=1 ;;
        -h|--help) sed -n '2,7p' "$0"; exit 0 ;;
        *) echo "未知参数：${a}" >&2; exit 2 ;;
    esac
done

[ "$(/usr/bin/id -u)" -eq 0 ] || exec sudo /bin/sh "$0" "$@"

say() { printf '%s\n' "$*"; }

ConsoleUser=$(/usr/bin/stat -f %Su /dev/console 2>/dev/null || echo "")
OWNER=""
for u in "${SUDO_USER:-}" "$ConsoleUser"; do
    case "$u" in ""|root|loginwindow|_mbsetupuser) continue ;; esac
    /usr/bin/id -u "$u" >/dev/null 2>&1 && { OWNER="$u"; break; }
done

if [ -n "$OWNER" ]; then
    UID_=$(/usr/bin/id -u "$OWNER")
    HOME_=$(/usr/bin/dscl . -read "/Users/$OWNER" NFSHomeDirectory 2>/dev/null | /usr/bin/awk '{print $2}')
    [ -n "$HOME_" ] || HOME_="/Users/$OWNER"
    say "== 1. 停止解锁代理 =="
    /bin/launchctl bootout "gui/$UID_/com.fpc.unlock" 2>/dev/null || true
    pkill -TERM -f "/Applications/FpcUnlock.app/Contents/MacOS/FpcUnlock" 2>/dev/null || true
    sleep 1
    pkill -KILL -f "/Applications/FpcUnlock.app/Contents/MacOS/FpcUnlock" 2>/dev/null || true
    /bin/rm -rf "/Applications/FpcUnlock.app"
    /bin/launchctl bootout system/com.fpc.loginwindow 2>/dev/null || true
    /bin/rm -f /Library/LaunchDaemons/com.fpc.loginwindow.plist
    /bin/rm -rf "/Applications/FpcEnroll.app"
    /bin/rm -f /usr/local/libexec/fpc/FpcUnlock
    /bin/rm -f "$HOME_/Library/LaunchAgents/com.fpc.unlock.plist"
    say "   ok"
fi

say "== 2. 停止守护进程 =="
/bin/launchctl bootout system/com.fpc.fpcd 2>/dev/null || true
sleep 1
pkill -f "/usr/local/sbin/fpcd" 2>/dev/null || true
pkill -f "fpccap .*--loop" 2>/dev/null || true
/bin/rm -f /Library/LaunchDaemons/com.fpc.fpcd.plist
say "   ok"

say "== 3. 移除 PAM 接入 =="
if [ -f /etc/pam.d/sudo_local ]; then
    BAK=$(ls -1t /etc/pam.d/sudo_local.bak.* 2>/dev/null | head -1)
    if [ -n "$BAK" ]; then
        /bin/cp -f "$BAK" /etc/pam.d/sudo_local
        say "   已从备份还原：$BAK"
    else
        # 没有备份说明这份文件是安装时新建的，直接删掉即可回到系统默认
        /bin/rm -f /etc/pam.d/sudo_local
        say "   已移除 /etc/pam.d/sudo_local（系统默认没有这个文件）"
    fi
fi
/bin/rm -f /usr/local/lib/pam/pam_fpc.so
say "   ok"

say "== 4. 移除程序 =="
/bin/rm -f /usr/local/bin/fpccap /usr/local/bin/fpcmatch /usr/local/bin/fpcauth \
           /usr/local/bin/fpctid /usr/local/sbin/fpcd
/bin/rm -rf /usr/local/libexec/fpc
say "   ok"

if [ "$PURGE" -eq 1 ]; then
    say "== 5. 清除数据（--purge）=="
    /bin/bash "$HERE/bin/fpcvault.sh" unmount >/dev/null 2>&1 || true
    /usr/bin/hdiutil detach /private/var/db/fpctid/store -force -quiet 2>/dev/null || true
    /bin/rm -rf /private/var/db/fpctid
    /bin/rm -rf /usr/local/etc/fpcprint
    /bin/rm -rf /var/log/fpccap
    /bin/rm -f /var/log/fpcd.log /var/log/pam_fpc.log
    /usr/bin/security delete-generic-password -a fpctid -s com.fpc.touchid.vault \
        /Library/Keychains/System.keychain >/dev/null 2>&1 || true
    say "   模板、密码、加密卷、日志已删除"
else
    say "== 5. 保留数据 =="
    say "   模板与密码仍在 /private/var/db/fpctid（重装后可继续用）"
    say "   要彻底删除：sudo ./uninstall.sh --purge"
fi

say ""
say "卸载完成。sudo 已回到系统默认（只认密码）。"
