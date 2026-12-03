#!/bin/zsh
set -euo pipefail

# Turbo 手动档：满功耗（5600H TDP 45W / cTDP 上限 54W）
#   tctl 95℃（比 Tjmax 105℃ 低 10 度保寿命）/ APU skin 85℃
#   STAPM 45W / Fast 54W / Slow 45W / VRM 60A / VRMmax 100A
# write active-profile=custom → autoscale 守护检测到手动锁定，不再自动换档
exec "$HOME/Documents/codex/scripts/run_ryzenadj_profile.sh" custom --max-performance \
  --tctl-temp=95 --apu-skin-temp=85 \
  --stapm-limit=45000 --fast-limit=54000 --slow-limit=45000 \
  --vrm-current=60000 --vrmmax-current=100000
