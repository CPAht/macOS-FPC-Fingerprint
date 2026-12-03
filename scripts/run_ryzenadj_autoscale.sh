#!/bin/zsh
# 退出手动锁定，交回自适应调度守护 (autoscale)
STATE_DIR="$HOME/Library/Application Support/ryzenadj-macos"
mkdir -p "$STATE_DIR"
printf '%s\n' "autoscale-Idle" > "$STATE_DIR/active-profile"
# 不直接写 SMU 参数，由 autoscale 守护下一周期按负载接管
exit 0
