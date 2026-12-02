#!/bin/bash
#
# fpcvault.sh —— 加密模板库（AES-256 sparsebundle）
#
# 设计来源：hack-touchid 的 vol/*.sh（加密卷 + System keychain 存口令 +
# root:wheel 700 + 默认不挂载）。改动一处：用 sparsebundle 而不是在启动
# APFS 容器里新建卷——黑苹果的磁盘布局比白苹果脆弱，多一个容器卷会进
# 磁盘工具、影响备份与双系统识别，而 sparsebundle 只是一个文件，AES-256
# 强度相同，可整包备份/搬移。
#
# 口令：32 字节随机数，base64 后存 System keychain（root 可读，用户态不可读）。
# 挂载点：/private/var/db/fpctid/store（root:wheel 700）
#
# 只允许 root 调用。
#
set -u

PREFIX="/private/var/db/fpctid"
VAULT="$PREFIX/FpcStore.sparsebundle"
MNT="$PREFIX/store"
KSVC="com.fpc.touchid.vault"
KACCT="fpctid"
VOLNAME="FpcTouchIDStore"
SIZE="64m"

die() { echo "错误：$*" >&2; exit 1; }
need_root() { [ "$(id -u)" -eq 0 ] || die "需要 root（sudo $0 $*）"; }

is_mounted() { mount | grep -q " on $MNT "; }

do_init() {
    need_root "$@"
    [ -e "$VAULT" ] && die "加密卷已存在：$VAULT"

    mkdir -p "$PREFIX" || die "无法创建 $PREFIX"
    chown root:wheel "$PREFIX"; chmod 700 "$PREFIX"

    local pass
    pass="$(openssl rand -base64 32 | tr -d '\n')"
    [ ${#pass} -ge 32 ] || die "随机口令生成失败"

    echo "== 创建 AES-256 加密卷（${SIZE}）=="
    printf '%s' "$pass" | hdiutil create -type SPARSEBUNDLE -fs APFS \
        -size "$SIZE" -volname "$VOLNAME" -encryption AES-256 -stdinpass \
        "$VAULT" >/dev/null || die "hdiutil create 失败"

    echo "== 口令写入 System keychain =="
    security add-generic-password -U -a "$KACCT" -s "$KSVC" \
        -w "$pass" -l "FPC 模板库口令" \
        /Library/Keychains/System.keychain >/dev/null || die "写入 System keychain 失败"
    unset pass

    mount_store || die "首次挂载失败"
    mkdir -p "$MNT/tpl" "$MNT/raw"
    chown -R root:wheel "$MNT/tpl" "$MNT/raw"
    chmod 700 "$MNT/tpl" "$MNT/raw"
    echo "完成：$VAULT"
    echo "挂载点：$MNT"
}

mount_store() {
    need_root "$@"
    if is_mounted; then echo "已挂载：$MNT"; return 0; fi
    [ -e "$VAULT" ] || { echo "加密卷不存在，先执行 $0 init" >&2; return 1; }

    mkdir -p "$MNT" || return 1
    local pass
    pass="$(security find-generic-password -a "$KACCT" -s "$KSVC" -w \
        /Library/Keychains/System.keychain 2>/dev/null)" || {
        echo "System keychain 里没有口令；卷可能是别的机器建的" >&2; return 1; }

    printf '%s' "$pass" | hdiutil attach -stdinpass -nobrowse -owners on \
        -mountpoint "$MNT" "$VAULT" >/dev/null 2>&1
    local rc=$?
    unset pass
    [ $rc -eq 0 ] || { echo "挂载失败（hdiutil rc=${rc}）" >&2; return 1; }

    chown root:wheel "$MNT" 2>/dev/null
    chmod 700 "$MNT" 2>/dev/null
    echo "已挂载：$MNT"
    return 0
}

do_unmount() {
    need_root "$@"
    if ! is_mounted; then echo "未挂载"; return 0; fi
    hdiutil detach "$MNT" -quiet 2>/dev/null || hdiutil detach "$MNT" -force -quiet 2>/dev/null
    is_mounted && { echo "卸载失败" >&2; return 1; }
    echo "已卸载"
}

do_status() {
    local mounted="否" n=0 pw="无" sz="-"
    is_mounted && mounted="是"
    if is_mounted; then
        n=$(ls -1 "$MNT/tpl"/*.tpl 2>/dev/null | wc -l | tr -d ' ')
        [ -f "$MNT/password.txt" ] && pw="有（本机未用）"
        sz=$(du -sh "$VAULT" 2>/dev/null | awk '{print $1}')
    fi
    local ks="无"
    security find-generic-password -a "$KACCT" -s "$KSVC" \
        /Library/Keychains/System.keychain >/dev/null 2>&1 && ks="有"
    printf '加密卷 : %s\n' "$VAULT"
    printf '挂载点 : %s（%s）\n' "$MNT" "$mounted"
    printf '模板数 : %s\n' "$n"
    printf '卷体积 : %s\n' "$sz"
    printf '口令项 : System keychain %s\n' "$ks"
    printf '密码副本: %s\n' "$pw"
}

case "${1:-status}" in
    init)     do_init "$@" ;;
    mount)    mount_store "$@" ;;
    unmount)  do_unmount "$@" ;;
    status)   do_status ;;
    path)     echo "$MNT" ;;
    *) echo "用法：$0 {init|mount|unmount|status|path}" >&2; exit 2 ;;
esac
