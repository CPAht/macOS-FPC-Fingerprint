#!/bin/bash
#
# 【已废弃】v2.0 起不再需要这个脚本。
#
# 控制台以前用 `sudo -n` 调特权命令，靠这里写 /etc/sudoers.d/fpc 放行；
# 但这个目录在部分系统上写不进去，于是又退回弹密码框。
# 现在所有特权动作都交给 root 守护进程 fpcd（SYS 命令族）执行，
# 图形界面一次密码都不用输，也不再需要在系统里开任何 sudo 白名单。
#
# 保留此文件只为老版本升级时能看懂历史；新装不用跑，跑了也无害。
#
# install-sudoers.sh —— 给本机控制台开一条"免密码"通道
#
# 为什么需要：控制台里的重启服务、备份模板、验证指纹都要 root。
# 原来每条命令都走 `do shell script ... with administrator privileges`，
# 系统每次都弹一次密码框，烦到不能用。这里只放行**固定的几条命令**，
# 不给通配符、不给 shell，风险可控。
#
# 用法：sudo ./install-sudoers.sh [用户名]

set -e
OWNER="${1:-${SUDO_USER:-$USER}}"
[ "$(id -u)" = "0" ] || { echo "请用 sudo 运行：sudo $0 [用户名]"; exit 1; }

SUDOERS=/etc/sudoers.d/fpc
STAGE=/etc/sudoers.d/.fpc.new

# 先写到同目录下的临时文件（同一文件系统，不走 /tmp 的 rename），校验通过再改名
cat > "$STAGE" <<EOF
# macOS-FPC-Fingerprint / 本机控制台：免得每次点一下都输密码
# 只放行下面这几条具体命令，不给 shell、不给通配符。
${OWNER} ALL=(root) NOPASSWD: /usr/local/bin/fpctid
${OWNER} ALL=(root) NOPASSWD: /usr/local/libexec/fpc/fpc-backup
${OWNER} ALL=(root) NOPASSWD: /bin/launchctl kickstart -k system/com.fpc.fpcd
${OWNER} ALL=(root) NOPASSWD: /bin/launchctl bootout system/com.fpc.loginwindow
${OWNER} ALL=(root) NOPASSWD: /bin/launchctl bootstrap system /Library/LaunchDaemons/com.fpc.loginwindow.plist
EOF

chmod 440 "$STAGE"
chown root:wheel "$STAGE"

# 语法不对就绝对不能落盘，否则 sudo 会被整个弄坏
if ! visudo -c -f "$STAGE" >/dev/null 2>&1; then
    echo "✗ sudoers 语法检查没过，已放弃（你的 sudo 没被动过）"
    rm -f "$STAGE"
    exit 1
fi

mv -f "$STAGE" "$SUDOERS"
chmod 440 "$SUDOERS"
chown root:wheel "$SUDOERS"

echo "✓ 已写入 $SUDOERS"
echo "  放行用户：${OWNER}"
echo "  验证：sudo -n /usr/local/bin/fpctid status >/dev/null && echo 免密成功"
