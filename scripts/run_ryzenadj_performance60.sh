#!/bin/zsh
set -euo pipefail

# 平衡 60℃：表面温度墙 52℃（GFX 电流/频率限流在 Cezanne 上不被 SMU 支持，已移除）
exec $HOME/Documents/codex/scripts/run_ryzenadj_profile.sh custom --power-saving \
  --tctl-temp=60 --apu-skin-temp=52 \
  --stapm-limit=15000 --fast-limit=18000 --slow-limit=15000 \
  --vrm-current=35000 --vrmmax-current=65000
