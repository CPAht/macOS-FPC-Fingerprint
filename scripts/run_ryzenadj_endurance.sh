#!/bin/zsh
set -euo pipefail

# 静音续航 55℃：表面温度墙 47℃（GFX 电流/频率限流在 Cezanne 上不被 SMU 支持，已移除）
exec $HOME/Documents/codex/scripts/run_ryzenadj_profile.sh custom --power-saving \
  --tctl-temp=55 --apu-skin-temp=47 \
  --stapm-limit=12000 --fast-limit=12000 --slow-limit=10000 \
  --vrm-current=30000 --vrmmax-current=50000
