#!/bin/sh
# install.sh — 一键安装（从源码到可用，只跑这一个脚本）
#
#   ./install.sh                编译 → 安装 → 建加密卷 → 存密码 → 录入 → 解锁代理
#   ./install.sh --rebuild      强制重新编译
#   ./install.sh --no-enroll    跳过指纹录入（已有模板时本来就会跳过）
#   ./install.sh --no-unlock    不安装锁屏/认证框代理（只做 sudo 指纹）
#   ./install.sh --yes          全自动，不做任何交互确认
#   ./install.sh --dry-run      只检查环境并打印将要做什么，不改动系统
#
# 只支持 Fingerprint Cards 模组（USB 10a5:xxxx）。ELAN / Goodix / Synaptics
# 协议完全不同，跑不通。
#
# 建议：装之前先开一个 `sudo -s` 的终端窗口别关，万一 PAM 配错还能救回来
#       （见 docs/排障.md「救命三招」）。
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
REBUILD=0
DO_ENROLL=1
DO_UNLOCK=1
ASSUME_YES=0
DRY=0

for a in "$@"; do
    case "$a" in
        --rebuild)     REBUILD=1 ;;
        --no-enroll)   DO_ENROLL=0 ;;
        --no-unlock)   DO_UNLOCK=0 ;;
        --yes|-y)      ASSUME_YES=1 ;;
        --dry-run)     DRY=1 ;;
        -h|--help)     sed -n '2,15p' "$0"; exit 0 ;;
        *) echo "未知参数：${a}" >&2; exit 2 ;;
    esac
done

say()  { printf '%s\n' "$*"; }
step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }
warn() { printf '\033[33m!\033[0m %s\n' "$*"; }
die()  { printf '\033[31m✗\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- 0. 提权
if [ "$DRY" -eq 1 ]; then
    [ "$(/usr/bin/id -u)" -eq 0 ] || warn "dry-run：普通用户运行，PAM/TCC 相关检查会受限"
elif [ "$(/usr/bin/id -u)" -ne 0 ]; then
    if [ -t 0 ]; then
        exec sudo /bin/sh "$0" "$@"
    fi
    die "需要 root：sudo $0"
fi

# 目标用户：SUDO_USER → 控制台登录用户（不能把 LaunchAgent 装到 /var/root）
ConsoleUser=$(/usr/bin/stat -f %Su /dev/console 2>/dev/null || echo "")
OWNER=""
for u in "${SUDO_USER:-}" "$ConsoleUser" "$(/usr/bin/id -un)"; do
    case "$u" in ""|root|loginwindow|_mbsetupuser) continue ;; esac
    /usr/bin/id -u "$u" >/dev/null 2>&1 && { OWNER="$u"; break; }
done
[ -n "$OWNER" ] || die "识别不到普通用户，请用 FPC_OWNER=<用户名> ./install.sh 指定"
OWNER_UID=$(/usr/bin/id -u "$OWNER")
OWNER_HOME=$(/usr/bin/dscl . -read "/Users/$OWNER" NFSHomeDirectory 2>/dev/null | /usr/bin/awk '{print $2}')
[ -n "$OWNER_HOME" ] || OWNER_HOME="/Users/$OWNER"
say "目标用户：${OWNER}（uid ${OWNER_UID}，${OWNER_HOME}）"

VAULT_DIR="/private/var/db/fpctid"
VAULT="$VAULT_DIR/FpcStore.sparsebundle"
MNT="$VAULT_DIR/store"
TPL="$MNT/tpl"

# ---------------------------------------------------------------- 1. 前置检查
step "1/7 前置检查"
[ "$(/usr/bin/uname)" = "Darwin" ] || die "只能在 macOS 上运行"
OSVER=$(/usr/bin/sw_vers -productVersion | /usr/bin/awk -F. '{print $1}')
[ "${OSVER:-0}" -ge 12 ] || die "需要 macOS 12 或更高（当前 $(/usr/bin/sw_vers -productVersion)）"
say "  macOS $(/usr/bin/sw_vers -productVersion)"

command -v clang >/dev/null 2>&1 || die "找不到 clang，请先装 Xcode Command Line Tools：xcode-select --install"

USBINFO=$(system_profiler SPUSBDataType 2>/dev/null || true)
if printf '%s' "$USBINFO" | grep -qi "0x10a5"; then
    PID=$(printf '%s' "$USBINFO" | grep -o "0x9[0-9a-f]\{3\}" | head -1)
    if [ -n "$PID" ]; then say "  传感器：FPC 10a5:${PID#0x}"; else say "  传感器：FPC 10a5:xxxx"; fi
else
    warn "USB 总线上没看到 10a5:xxxx"
    warn "请确认：① 是 FPC 模组（不是 ELAN/Goodix）；② BIOS 里没禁用指纹；③ 用 ioreg -p IOUSB -l | grep -i 10a5 复核"
    if [ "$ASSUME_YES" -ne 1 ] && [ -t 0 ]; then
        printf '仍然继续？[y/N] '
        read -r ans
        case "$ans" in y|Y) ;; *) exit 1 ;; esac
    fi
fi

# ---------------------------------------------------------------- 2. 编译
step "2/7 编译"
if [ "$DRY" -eq 1 ]; then
    say "  [dry-run] 跳过编译"
elif [ "$REBUILD" -eq 1 ] || [ ! -x "$HERE/build/fpcd" ] || [ ! -x "$HERE/build/FpcUnlock.app/Contents/MacOS/FpcUnlock" ]; then
    /bin/sh "$HERE/build.sh"
else
    say "  已有编译产物（--rebuild 可强制重编）"
fi

# ---------------------------------------------------------------- dry-run 出口
if [ "$DRY" -eq 1 ]; then
    step "dry-run：将要执行"
    if [ -e "$VAULT" ]; then
        say "  加密卷：已存在，挂载 $MNT"
    else
        say "  加密卷：新建 ${VAULT}（64MB，AES-256）"
    fi
    say "  安装组件：fpcd + pam_fpc.so + fpctid，模板目录 ${VAULT_DIR}/store/tpl"
    say "  写入 PAM：/etc/pam.d/sudo_local（原文件会先备份）"
    if [ -f "$MNT/password.txt" ]; then
        say "  登录密码：卷内已有，跳过"
    else
        say "  登录密码：交互输入一次，写入卷内"
    fi
    N=$(ls -1 "$MNT"/tpl/*.tpl 2>/dev/null | wc -l | tr -d ' ')
    if [ "${N:-0}" -gt 0 ]; then
        say "  指纹录入：已有 ${N} 个模板，跳过"
    else
        say "  指纹录入：引导按 5 次"
    fi
    if [ "$DO_UNLOCK" -eq 1 ]; then
        say "  锁屏代理：安装 /Applications/FpcUnlock.app + LaunchAgent（用户 ${OWNER}）"
    else
        say "  锁屏代理：按 --no-unlock 跳过"
    fi
    say ""
    say "dry-run 结束，未改动任何东西。"
    exit 0
fi

# ---------------------------------------------------------------- 3. 加密模板库
step "3/7 加密模板库（AES-256 sparsebundle）"
/bin/mkdir -p "$VAULT_DIR"
/usr/sbin/chown root:wheel "$VAULT_DIR"
/bin/chmod 700 "$VAULT_DIR"
if [ ! -e "$VAULT" ]; then
    /bin/bash "$HERE/bin/fpcvault.sh" init >/dev/null || die "加密卷创建失败"
    say "  已创建：$VAULT"
else
    say "  已存在：$VAULT"
fi
if ! mount | grep -q " on $MNT "; then
    /bin/bash "$HERE/bin/fpcvault.sh" mount >/dev/null || die "加密卷挂载失败"
fi
say "  已挂载：$MNT"

# 旧布局迁移：/usr/local/etc/fpcprint/tpl 里有模板而卷内为空，先搬进卷
OLD_TPL="/usr/local/etc/fpcprint/tpl"
if [ -z "$(ls -1 "$TPL"/*.tpl 2>/dev/null)" ] && [ -n "$(ls -1 "$OLD_TPL"/*.tpl 2>/dev/null)" ]; then
    step "   迁移旧模板到加密卷"
    /bin/cp -p "$OLD_TPL"/*.tpl "$TPL"/ 2>/dev/null || true
    /usr/sbin/chown root:wheel "$TPL"/*.tpl 2>/dev/null || true
    /bin/chmod 600 "$TPL"/*.tpl 2>/dev/null || true
    say "   已迁移 $(ls -1 "$TPL"/*.tpl | wc -l | tr -d ' ') 个模板"
fi

# ---------------------------------------------------------------- 4. 安装组件
step "4/7 安装组件（守护进程 + PAM + sudo）"
FPC_TPL_DIR="$TPL" FPC_OWNER="$OWNER" /bin/sh "$HERE/install-core.sh" --pam

# ---------------------------------------------------------------- 5. 登录密码
step "5/7 登录密码（锁屏 / 认证框代填用）"
if [ -f "$MNT/password.txt" ]; then
    say "  卷内已有 password.txt，跳过（要改：sudo fpctid passwd）"
elif [ -t 0 ]; then
    say "  说明：密码只写进这块加密卷（root 600），不上钥匙串、不进日志。"
    /usr/local/bin/fpctid passwd || warn "密码未写入，锁屏代填将不可用（sudo 指纹不受影响）"
else
    warn "没有终端，跳过密码设置。稍后手动执行：sudo fpctid passwd"
fi

# ---------------------------------------------------------------- 6. 录入
step "6/7 指纹录入"
N_TPL=$(ls -1 "$TPL"/*.tpl 2>/dev/null | wc -l | tr -d ' ')
if [ "$N_TPL" -gt 0 ]; then
    say "  已有 $N_TPL 个模板，跳过（要重录：sudo rm -f $TPL/*.tpl && sudo fpctid enroll 5）"
elif [ "$DO_ENROLL" -eq 1 ]; then
    FPC_HOME="$MNT" /bin/sh "$HERE/enroll.sh" 5 || warn "录入未完成，可稍后重跑：sudo fpctid enroll 5"
else
    warn "已按 --no-enroll 跳过；不录入指纹则无法认证"
fi

# ---------------------------------------------------------------- 7. 解锁代理
step "7/7 锁屏 / 系统认证框代理"
if [ "$DO_UNLOCK" -eq 1 ]; then
    # macOS 13+ 的 App 管理保护可能拦住对已存在 App 包的替换；失败不算致命，
    # 后面照样把开机代理装上（它用的是 /usr/local/libexec 下的副本）。
    FPC_UID="$OWNER_UID" FPC_USER="$OWNER" FPC_USER_HOME="$OWNER_HOME" \
        /bin/sh "$HERE/build-unlock.sh" \
        || warn "锁屏代理更新未完成（App 包被系统保护），不影响 sudo 与开机代理"

    # 开机第一次解锁：登录窗没有用户会话，LaunchAgent 起不来，只能上
    # LaunchDaemon。仅在没有开 FileVault 的机器上有效（开了就是 EFI 阶段，
    # 用户态根本不存在）。二进制用 /usr/local/libexec 下的 root 副本，
    # 避免把用户可写的 App 包交给 root 执行。
    UAPP=/usr/local/libexec/fpc/FpcUnlock
    if [ -x "$UAPP" ]; then
        say "  开机登录窗代理：安装 /Library/LaunchDaemons/com.fpc.loginwindow.plist"
        /bin/cat > /Library/LaunchDaemons/com.fpc.loginwindow.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>com.fpc.loginwindow</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/local/libexec/fpc/FpcUnlock</string>
        <string>--loginwindow</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ThrottleInterval</key><integer>10</integer>
    <key>StandardErrorPath</key><string>/var/log/fpc-loginwindow.log</string>
    <key>StandardOutPath</key><string>/var/log/fpc-loginwindow.log</string>
</dict>
</plist>
PLIST
        /usr/sbin/chown root:wheel /Library/LaunchDaemons/com.fpc.loginwindow.plist
        /bin/chmod 644 /Library/LaunchDaemons/com.fpc.loginwindow.plist
        /bin/launchctl bootout system/com.fpc.loginwindow 2>/dev/null || true
        /bin/launchctl bootstrap system /Library/LaunchDaemons/com.fpc.loginwindow.plist 2>/dev/null \
            || warn "登录窗代理未能启动（可稍后 launchctl bootstrap 重试）"
    fi
else
    say "  已按 --no-unlock 跳过（sudo 指纹仍可用）"
fi

# ---------------------------------------------------------------- 收尾
step "体检"
/usr/local/bin/fpctid status || true

cat <<EOF

$(printf '\033[1m安装完成。\033[0m')

  立刻试一次 sudo（会先提示按指纹）：
      sudo -k; sudo -v

  锁屏解锁：按 Control+Command+Q 锁屏，轻触指纹即可
  系统设置上锁 / Finder 解锁 / 安装器：密码框里直接按指纹

  常用命令：
      sudo fpctid status     全链路体检
      sudo fpctid passwd     改登录密码
      sudo fpctid enroll 5   重新录入
      sudo fpctid test       单测一次认证

  如果 sudo 突然只认密码、锁屏没反应：
      sudo rm -f /tmp/.fpc.pause     # 残留的「让出传感器」标记
EOF
