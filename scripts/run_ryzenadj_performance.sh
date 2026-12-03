#!/bin/zsh
set -euo pipefail

# Turbo 85℃：表面温度墙 70℃（GFX 电流/频率限流在 Cezanne 上不被 SMU 支持，已移除）
exec $HOME/Documents/codex/scripts/run_ryzenadj_profile.sh custom --max-performance \
  --tctl-temp=85 --apu-skin-temp=70 \
  --stapm-limit=25000 --fast-limit=30000 --slow-limit=25000 \
  --vrm-current=45000 --vrmmax-current=75000
