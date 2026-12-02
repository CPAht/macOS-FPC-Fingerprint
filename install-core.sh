#!/bin/sh
# install-core.sh — 安装指纹认证组件（需 root）
#
# 一般不用直接跑它：根目录的 install.sh 会自动完成「编译 → 安装 → 建卷 →
# 存密码 → 录入 → 解锁代理」全流程。只有想手动控制某一步时才单独调用。
#
# 安装内容：
#   /usr/local/bin/{fpccap,fpcmatch,fpcauth,fpctid}
#   /usr/local/sbin/fpcd
#   /usr/local/libexec/fpc/{fpcvault.sh,enroll.sh}
#   /usr/local/etc/fpcprint/{tpl,raw}      模板库与采集存档
#   /var/log/fpccap                        指纹帧存档与日志
#   /Library/LaunchDaemons/com.fpc.fpcd.plist
#   /usr/local/lib/pam/pam_fpc.so          （--pam 时）
#   /etc/pam.d/sudo_local                  （--pam 时）
#
#   ./install-core.sh                安装（不接 sudo）
#   ./install-core.sh --pam          同时接入 sudo 指纹
#   FPC_OWNER=alice ./install-core.sh    指定模板属主（默认自动识别）
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"

WITH_PAM=0
for a in "$@"; do
    case "$a" in
        --pam) WITH_PAM=1 ;;
        -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
        *) echo "未知参数：${a}（可用：--pam）" >&2; exit 2 ;;
    esac
done

# ---- 提权：终端里优先 sudo（可直接按指纹），没有终端才报错提示 ----
# 不用 osascript 弹图形授权框 —— 那个框是"先收密码再交给 PAM"，
# 指纹插不进去；而 sudo 走 sudo_local，指纹可以直接代填。
if [ "$(/usr/bin/id -u)" -ne 0 ]; then
    if [ -t 0 ] && command -v sudo >/dev/null 2>&1; then
        exec sudo /bin/sh "$0" "$@"
    fi
    echo "错误：需要 root 权限。请在终端里执行：sudo $0 $*" >&2
    exit 1
fi

# ---- 定位编译产物：优先 ./build，其次脚本同级目录（兼容旧布局）----
if [ -x "$HERE/build/fpcd" ]; then
    SRC="$HERE/build"
elif [ -x "$HERE/fpcd" ]; then
    SRC="$HERE"
else
    echo "错误：找不到编译产物（$HERE/build/fpcd）。" >&2
    echo "      请先在源码目录执行 ./build.sh，再运行本脚本。" >&2
    exit 1
fi

NEED="fpccap fpcmatch fpcauth fpcd"
[ "$WITH_PAM" = "1" ] && NEED="$NEED pam_fpc.so"
for f in $NEED; do
    [ -f "$SRC/$f" ] || { echo "错误：缺少 $SRC/${f}，请重新执行 ./build.sh" >&2; exit 1; }
done
echo "编译产物：$SRC"

# ---- 识别模板属主：FPC_OWNER > SUDO_USER > 控制台登录用户 > 当前用户 ----
ConsoleUser=$(/usr/bin/stat -f %Su /dev/console 2>/dev/null || echo "")
OWNER=""
for u in "${FPC_OWNER:-}" "${SUDO_USER:-}" "$ConsoleUser" "$(/usr/bin/id -un)"; do
    case "$u" in ""|root|loginwindow|_mbsetupuser) continue ;; esac
    if /usr/bin/id -u "$u" >/dev/null 2>&1; then OWNER="$u"; break; fi
done
if [ -z "$OWNER" ]; then
    echo "错误：无法识别普通用户，请用 FPC_OWNER=<用户名> ./install.sh 指定" >&2
    exit 1
fi
GROUP=$(/usr/bin/id -gn "$OWNER" 2>/dev/null || echo staff)

echo "== 1. 复制可执行文件 =="
/bin/mkdir -p /usr/local/bin /usr/local/sbin /usr/local/lib/pam
/bin/cp -f "$SRC/fpccap"   /usr/local/bin/fpccap
/bin/cp -f "$SRC/fpcmatch" /usr/local/bin/fpcmatch
/bin/cp -f "$SRC/fpcauth"  /usr/local/bin/fpcauth
/bin/cp -f "$SRC/fpcd"     /usr/local/sbin/fpcd
/bin/chmod 755 /usr/local/bin/fpccap /usr/local/bin/fpcmatch \
              /usr/local/bin/fpcauth /usr/local/sbin/fpcd

# 命令行与卷管理脚本：fpctid 从 /usr/local/bin 找同目录的助手脚本会失败，
# 所以统一放到 /usr/local/libexec/fpc 下。
/bin/mkdir -p /usr/local/libexec/fpc
if [ -f "$HERE/bin/fpctid" ]; then
    /bin/cp -f "$HERE/bin/fpctid" /usr/local/bin/fpctid
    /bin/chmod 755 /usr/local/bin/fpctid
fi
if [ -f "$HERE/bin/fpcvault.sh" ]; then
    /bin/cp -f "$HERE/bin/fpcvault.sh" /usr/local/libexec/fpc/fpcvault.sh
    /bin/chmod 755 /usr/local/libexec/fpc/fpcvault.sh
fi
if [ -f "$HERE/enroll.sh" ]; then
    /bin/cp -f "$HERE/enroll.sh" /usr/local/libexec/fpc/enroll.sh
    /bin/chmod 755 /usr/local/libexec/fpc/enroll.sh
fi
# 图形录入程序：装到用户自己的 ~/Applications。
# 不装 /Applications 的原因：macOS 13+ 的「App 管理」保护会拦住非授权进程
# 更新已存在的 App 包，以后每次升级都得让用户手动删一遍，不现实。
OWNER_HOME=$(/usr/bin/dscl . -read "/Users/$OWNER" NFSHomeDirectory 2>/dev/null \
             | /usr/bin/awk '{print $2}')
[ -n "${OWNER_HOME:-}" ] || OWNER_HOME="/Users/$OWNER"
if [ -d "$SRC/FpcEnroll.app" ]; then
    /bin/mkdir -p "$OWNER_HOME/Applications"
    /bin/rm -rf "$OWNER_HOME/Applications/FpcEnroll.app"
    /usr/bin/ditto "$SRC/FpcEnroll.app" "$OWNER_HOME/Applications/FpcEnroll.app"
    /usr/sbin/chown -R "$OWNER":"$GROUP" "$OWNER_HOME/Applications/FpcEnroll.app"
    echo "   录入程序: $OWNER_HOME/Applications/FpcEnroll.app"
fi

# 登录窗代理用的二进制：单独放一份 root 专属副本。
# 不直接跑 /Applications 里的包——那是用户可写的，root 执行它有被替换的风险。
if [ -x "$SRC/FpcUnlock.app/Contents/MacOS/FpcUnlock" ]; then
    /usr/bin/install -d -m 755 -o root -g wheel /usr/local/libexec/fpc
    /usr/bin/install -m 755 -o root -g wheel \
        "$SRC/FpcUnlock.app/Contents/MacOS/FpcUnlock" /usr/local/libexec/fpc/FpcUnlock
    echo "   登录窗代理: /usr/local/libexec/fpc/FpcUnlock"
fi
echo "   ok"

echo "== 2. 目录与属主 =="
# 模板库、采集存档都必须预先建好并交给普通用户，否则 enroll.sh / selftest.sh
# 以普通用户身份跑 mkdir 会因 /usr/local/etc/fpcprint 是 700 root 而失败。
/bin/mkdir -p /usr/local/etc/fpcprint/tpl /usr/local/etc/fpcprint/raw
/bin/mkdir -p /var/log/fpccap
/usr/sbin/chown -R "$OWNER":"$GROUP" /usr/local/etc/fpcprint
/bin/chmod 700 /usr/local/etc/fpcprint /usr/local/etc/fpcprint/tpl /usr/local/etc/fpcprint/raw
# 存档里是指纹原图，按生物特征数据处理，只给 root 与 admin 组
/usr/sbin/chown root:wheel /var/log/fpccap
/bin/chmod 750 /var/log/fpccap
echo "   模板属主 ${OWNER}:${GROUP}（700），/var/log/fpccap root:wheel（750）"

echo "== 3. LaunchDaemon =="
# 模板目录：显式 FPC_TPL_DIR 优先；否则沿用现有 plist 里的 -d 参数
# （加密卷方案把模板放在别处，重装时不能把这条参数丢掉）。
TPL_DIR="${FPC_TPL_DIR:-}"
if [ -z "$TPL_DIR" ] && [ -f /Library/LaunchDaemons/com.fpc.fpcd.plist ]; then
    _a1=$(/usr/libexec/PlistBuddy -c "Print :ProgramArguments:1" \
          /Library/LaunchDaemons/com.fpc.fpcd.plist 2>/dev/null || true)
    if [ "$_a1" = "-d" ]; then
        TPL_DIR=$(/usr/libexec/PlistBuddy -c "Print :ProgramArguments:2" \
                  /Library/LaunchDaemons/com.fpc.fpcd.plist 2>/dev/null || true)
    fi
fi

OWNER_UID=$(/usr/bin/id -u "$OWNER" 2>/dev/null || echo 0)
PROG_ARGS="        <string>/usr/local/sbin/fpcd</string>
        <string>-o</string>
        <string>${OWNER_UID}</string>"
if [ -n "$TPL_DIR" ]; then
    PROG_ARGS="$PROG_ARGS
        <string>-d</string>
        <string>$TPL_DIR</string>"
    echo "   模板目录: ${TPL_DIR}（沿用现有配置）"
else
    echo "   模板目录: 默认"
fi
echo "   录入权限: root 与 ${OWNER}（uid ${OWNER_UID}）"

cat > /Library/LaunchDaemons/com.fpc.fpcd.plist <<EOS
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.fpc.fpcd</string>
    <key>ProgramArguments</key>
    <array>
$PROG_ARGS
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>5</integer>
    <key>StandardErrorPath</key>
    <string>/var/log/fpcd.log</string>
    <key>StandardOutPath</key>
    <string>/var/log/fpcd.log</string>
</dict>
</plist>
EOS
/bin/chmod 644 /Library/LaunchDaemons/com.fpc.fpcd.plist
/usr/sbin/chown root:wheel /Library/LaunchDaemons/com.fpc.fpcd.plist

# bootout 是异步的：必须等旧 job 真正消失再 bootstrap，否则会撞上
# "Bootstrap failed: 5: Input/output error"。
/bin/launchctl bootout system/com.fpc.fpcd 2>/dev/null || true
i=0
while [ "$i" -lt 25 ] && /bin/launchctl print system/com.fpc.fpcd >/dev/null 2>&1; do
    i=$((i + 1)); sleep 0.2
done

i=0
while ! /bin/launchctl bootstrap system /Library/LaunchDaemons/com.fpc.fpcd.plist 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -ge 10 ]; then
        echo "错误：LaunchDaemon 加载失败" >&2
        /bin/launchctl print system/com.fpc.fpcd 2>&1 | head -5 >&2 || true
        exit 1
    fi
    sleep 0.3
done
/bin/launchctl enable system/com.fpc.fpcd 2>/dev/null || true

i=0
STATE=""
while [ "$i" -lt 25 ]; do
    STATE=$(/bin/launchctl print system/com.fpc.fpcd 2>/dev/null \
            | /usr/bin/awk '/state =/{print $3; exit}')
    [ "$STATE" = "running" ] && break
    i=$((i + 1)); sleep 0.2
done
echo "   状态: ${STATE:-unknown}"

if [ "$WITH_PAM" = "1" ]; then
    echo "== 4. PAM 模块 =="
    /bin/cp -f "$SRC/pam_fpc.so" /usr/local/lib/pam/pam_fpc.so
    /bin/chmod 755 /usr/local/lib/pam/pam_fpc.so
    /usr/sbin/chown root:wheel /usr/local/lib/pam/pam_fpc.so

    echo "== 5. sudo 接入 =="
    if [ -f /etc/pam.d/sudo_local ]; then
        /bin/cp -f /etc/pam.d/sudo_local "/etc/pam.d/sudo_local.bak.$(date +%s)"
    fi
    cat > /etc/pam.d/sudo_local <<'EOS'
# 指纹认证（失败自动回落到密码）
auth       sufficient     /usr/local/lib/pam/pam_fpc.so timeout=10
EOS
    /bin/chmod 644 /etc/pam.d/sudo_local
    echo "   /etc/pam.d/sudo_local 已写入（原文件已备份）"
fi

echo "== 完成 =="
echo "  下一步："
echo "    指纹录入      sudo -u $OWNER ./enroll.sh 5"
echo "    门限标定      sudo -u $OWNER ./selftest.sh"
[ "$WITH_PAM" = "1" ] || echo "    接 sudo       ./install.sh --pam"
