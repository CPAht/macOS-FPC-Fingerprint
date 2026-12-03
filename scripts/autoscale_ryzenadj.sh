#!/bin/zsh
# ==============================================================================
# RyzenAdj 自适应四档调度守护 (autoscale) —— 适配 Ryzen 5 5600H (6C12T / Cezanne)
#
# 职责：
#   1. 每 2 秒采样 macOS 侧全局 CPU 占用率 (user+sys) 与供电状态 (AC/Battery)；
#   2. 快升慢降滞回状态机：Idle / Medium / High / Turbo，按 5600H 墙值写 SMU；
#   3. 手动让位：检测到手动 App 写入 active-profile=custom 时不自动换档，仅兜底重刷；
#   4. 每 60 秒静默兜底重刷当前档，防小米 EC 周期复位；
#   5. 感知睡眠唤醒 (时间跳变 >75s)，按当前档自愈重写 SMU。
#
# 参数墙（5600H，TDP 45W / cTDP 35-54W；mW / mA）：
#   档位     电源   模式            温度  STAPM  Fast   Slow   TDC    EDC
#   Idle     AC     power-saving    60    15000  18000  15000  30000  48000
#   Idle     Bat    power-saving    52     8000  10000   8000  25000  40000
#   Medium   AC     power-saving    66    19000  23000  19000  36000  62000
#   Medium   Bat    power-saving    58    12000  14000  12000  30000  50000
#   High     AC     max-performance 78    24000  29000  24000  42000  70000
#   High     Bat    power-saving    66    16000  20000  16000  32000  55000
#   Turbo    AC     max-performance 95    45000  54000  45000  60000 100000
#   Turbo    Bat    max-performance 95    45000  54000  45000  60000 100000
#   2026-12-03：AC 各档上调（原 Idle 仅 10W/56°C 太低，一软解视频就撞墙降频）。
#   2026-12-03 二次调整：Turbo 按用户要求放开满功耗（45W TDP / 54W cTDP 上限），
#   温度墙 95℃（比 Tjmax 105℃ 低 10 度留寿命余量），电池供电同样允许满功耗。
#
# 滞回阈值 (真实 CPU 占用 %)：
#   升档  Idle→Medium ≥22% ；Medium→High ≥52% ；High→Turbo ≥80%（仅插电）
#   降档  Turbo→High <65% ；High→Medium <40% ；Medium→Idle <15%（维持 12s）
#   采样：cpusage（host_statistics 真实 CPU tick，0.3s 间隔；2026-12-03 修复 -s 0 恒 0 bug）
# ==============================================================================

BIN="$HOME/Documents/codex/RyzenAdj/ryzenadj-macos"
PASSWORD_FILE="$HOME/.ryzen/password.txt"
STATE_DIR="$HOME/Library/Application Support/ryzenadj-macos"
STATE_FILE="$STATE_DIR/active-profile"
STATE_ARGS_FILE="$STATE_DIR/active-args"
LOG_FILE="$HOME/Library/Logs/ryzenadj_autoscale.log"
MAX_LOG_LINES=400

POLL_SEC=2
SWEEP_SEC=60          # 兜底重刷周期
WAKE_GAP_SEC=75       # 时间跳变超过此值判为唤醒
IDLE_HOLD_SEC=12      # 落回 Idle 需低载维持秒数
PHYS_CORES="$(sysctl -n hw.physicalcpu 2>/dev/null || echo 6)"   # loadavg 兜底换算分母（5600H=6 物理核）
SCRIPT_DIR="${0:A:h}"   # zsh：脚本所在目录，用于定位 cpusage 工具

mkdir -p "$STATE_DIR" "$(dirname "$LOG_FILE")"

log_msg() {
  local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $1"
  echo "$msg" >> "$LOG_FILE"
  if [[ -f "$LOG_FILE" ]] && (( $(wc -l < "$LOG_FILE") > MAX_LOG_LINES * 2 )); then
    tail -n "$MAX_LOG_LINES" "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
  fi
}

# ---- 档位参数表：print_args <level: 0..3> <power: AC|Battery> ----
# 注：Cezanne SMU 不支持 vrmgfx-current / vrmgfxmax_current / max-gfxclk，故 GFX 限流不列；
#     表面温度墙 --apu-skin-temp 本机已验证生效，按 CPU 温度墙低 6~8℃ 设置控表面烫手。
print_args() {
  local lv="$1" pw="$2"
  case "$lv" in
    0) # Idle
      if [[ "$pw" == "AC" ]]; then
        echo --power-saving --tctl-temp=60 --apu-skin-temp=52 --stapm-limit=15000 --fast-limit=18000 --slow-limit=15000 --vrm-current=30000 --vrmmax-current=48000
      else
        echo --power-saving --tctl-temp=52 --apu-skin-temp=45 --stapm-limit=8000 --fast-limit=10000 --slow-limit=8000 --vrm-current=25000 --vrmmax-current=40000
      fi ;;
    1) # Medium
      if [[ "$pw" == "AC" ]]; then
        echo --power-saving --tctl-temp=66 --apu-skin-temp=57 --stapm-limit=19000 --fast-limit=23000 --slow-limit=19000 --vrm-current=36000 --vrmmax-current=62000
      else
        echo --power-saving --tctl-temp=58 --apu-skin-temp=51 --stapm-limit=12000 --fast-limit=14000 --slow-limit=12000 --vrm-current=30000 --vrmmax-current=50000
      fi ;;
    2) # High
      if [[ "$pw" == "AC" ]]; then
        echo --max-performance --tctl-temp=78 --apu-skin-temp=68 --stapm-limit=24000 --fast-limit=29000 --slow-limit=24000 --vrm-current=42000 --vrmmax-current=70000
      else
        echo --power-saving --tctl-temp=66 --apu-skin-temp=58 --stapm-limit=16000 --fast-limit=20000 --slow-limit=16000 --vrm-current=32000 --vrmmax-current=55000
      fi ;;
    3) # Turbo（满功耗：45W TDP / 54W cTDP 上限，95℃ 墙；AC/电池同档）
      echo --max-performance --tctl-temp=95 --apu-skin-temp=85 --stapm-limit=45000 --fast-limit=54000 --slow-limit=45000 --vrm-current=60000 --vrmmax-current=100000 ;;
  esac
}

level_name() { case "$1" in 0) echo Idle;; 1) echo Medium;; 2) echo High;; 3) echo Turbo;; esac }

# 采样全局 CPU 占用率 (user+sys+nice，%)
# 修复 2026-12-03：原 -s 0 采样间隔为 0，top 读到 CPU usage 恒为 0%，锁死 Idle。
# 中间试过 vm.loadavg 换算，但实测 loadavg 虚高 3 倍（16% 真实 → 51% 换算，
# 因为 loadavg 含 I/O 等待线程），会长期误判 High 档白耗电。
# 最终方案：cpusage 小工具用 host_statistics() 取真实 CPU tick，0.3s 间隔。
sample_cpu() {
  local line
  if [[ -x "$SCRIPT_DIR/cpusage" ]]; then
    line="$("$SCRIPT_DIR/cpusage" 2>/dev/null)"
  else
    # 兜底：loadavg / 物理核（粗略，仅当工具缺失时）
    local one_min; one_min="$(sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}')"
    line="$(awk -v l="${one_min:-0}" -v c="$PHYS_CORES" 'BEGIN{printf "%.1f", l/c*100}')"
  fi
  [[ -z "$line" ]] && line="0"
  echo "$line"
}

sample_power() {
  if pmset -g batt | grep -q "AC Power"; then echo "AC"; else echo "Battery"; fi
}

apply_level() {
  local lv="$1" pw="$2" reason="$3"
  local args; args="$(print_args "$lv" "$pw")"
  if [[ ! -x "$BIN" ]]; then
    log_msg "❌ 缺少 ryzenadj 二进制: $BIN"
    return 1
  fi
  if [[ -r "$PASSWORD_FILE" ]]; then
    sudo -S "$BIN" ${=args} < "$PASSWORD_FILE" 2>&1 | grep -vE "no compatible|pcilib|SMU_SERVICE|Password:" >>"$LOG_FILE"
  else
    "$BIN" ${=args} 2>&1 | grep -vE "no compatible|pcilib|SMU_SERVICE|Password:" >>"$LOG_FILE"
  fi
  local rc=$pipestatus[1]
  if [[ $rc -eq 0 ]]; then
    printf '%s\n' "autoscale-$(level_name "$lv")" > "$STATE_FILE"
    printf '%s\n' "$args" > "$STATE_ARGS_FILE"
    log_msg "✅ [${reason}] $(level_name "$lv") / $pw → $args"
  else
    log_msg "⚠️ [${reason}] $(level_name "$lv") 写入失败 (rc=$rc)，下周期重试"
  fi
  return $rc
}

is_manual_locked() {
  local prof=""
  [[ -r "$STATE_FILE" ]] && prof="$(<"$STATE_FILE")"
  [[ "$prof" == "custom" ]]
}

# 状态机：依据当前档、负载、电源推导目标档
decide_level() {
  local cur="$1" cpu="$2" pw="$3" low_since="$4"
  local tgt="$cur"

  # 升档（快升，阈值满足即升）
  # 2026-12-03：采样改为真实瞬时 CPU%（cpusage/host_statistics），无滞后，
  # 恢复原阈值；降档滞回保持不变防抖。
  if (( cur <= 0 )); then
    awk -v c="$cpu" 'BEGIN{exit !(c>=22)}' && tgt=1
  elif (( cur == 1 )); then
    awk -v c="$cpu" 'BEGIN{exit !(c>=52)}' && tgt=2
  elif (( cur == 2 )); then
    awk -v c="$cpu" 'BEGIN{exit !(c>=80)}' && tgt=3
  fi

  # 降档（慢降，带滞回）
  if (( tgt == 3 )); then
    awk -v c="$cpu" 'BEGIN{exit !(c<65)}' && tgt=2
  elif (( tgt == 2 )); then
    awk -v c="$cpu" 'BEGIN{exit !(c<40)}' && tgt=1
  elif (( tgt == 1 )); then
    # 落 Idle 需低载持续 IDLE_HOLD_SEC
    if [[ -n "$low_since" ]]; then
      awk -v c="$cpu" -v s="$low_since" -v hold="$IDLE_HOLD_SEC" \
        'BEGIN{exit !(c<15 && (s+0)>=hold)}' && tgt=0
    fi
  fi
  echo "$tgt"
}

# ---- 主循环 ----
log_msg "🚀 RyzenAdj autoscale 四档调度已启动（5600H，轮询 ${POLL_SEC}s，兜底 ${SWEEP_SEC}s）..."

CUR_LEVEL=0
CUR_POWER="$(sample_power)"
LAST_TIMESTAMP=$(date +%s)
LAST_SWEEP=$(date +%s)
LOW_SINCE=""
LAST_LOGGED=""

# 启动先落一个保守档
apply_level "$CUR_LEVEL" "$CUR_POWER" "开机初始化"

while true; do
  sleep "$POLL_SEC"
  NOW=$(date +%s)
  TIME_DIFF=$(( NOW - LAST_TIMESTAMP ))
  LAST_TIMESTAMP=$NOW

  # 唤醒自愈
  IS_WAKE=0
  if (( TIME_DIFF > WAKE_GAP_SEC )); then
    log_msg "🌙→☀️ 检测到睡眠唤醒 (约 $(( TIME_DIFF - POLL_SEC ))s)，按当前档自愈重写..."
    IS_WAKE=1
  fi

  # 手动锁定：不参与自动换档，仅周期兜底重刷手动参数
  if is_manual_locked; then
    if (( NOW - LAST_SWEEP >= SWEEP_SEC )) || (( IS_WAKE == 1 )); then
      margs="$(<"$STATE_ARGS_FILE" 2>/dev/null)"
      if [[ -n "$margs" ]]; then
        if [[ -r "$PASSWORD_FILE" ]]; then
          sudo -S "$BIN" ${=margs} < "$PASSWORD_FILE" 2>&1 | grep -vE "no compatible|pcilib|SMU_SERVICE|Password:" >>"$LOG_FILE"
        else
          "$BIN" ${=margs} 2>&1 | grep -vE "no compatible|pcilib|SMU_SERVICE|Password:" >>"$LOG_FILE"
        fi
        log_msg "🔒 [手动锁定兜底] 重刷手动参数: $margs"
      fi
      LAST_SWEEP=$NOW
    fi
    continue
  fi

  CPU="$(sample_cpu)"
  PW="$(sample_power)"

  # 低载计时（用于落 Idle 的 12s 维持）
  if awk -v c="$CPU" 'BEGIN{exit !(c<15)}'; then
    [[ -z "$LOW_SINCE" ]] && LOW_SINCE=$NOW
    LOW_HOLD=$(( NOW - LOW_SINCE ))
  else
    LOW_SINCE=""; LOW_HOLD=0
  fi

  TGT="$(decide_level "$CUR_LEVEL" "$CPU" "$PW" "${LOW_HOLD:-0}")"

  # 电源切换时强制按新电源重写当前档
  POWER_CHANGED=0
  [[ "$PW" != "$CUR_POWER" ]] && POWER_CHANGED=1

  if (( TGT != CUR_LEVEL )) || (( POWER_CHANGED == 1 )) || (( IS_WAKE == 1 )); then
    REASON="负载 ${CPU}%/$PW"
    (( IS_WAKE == 1 )) && REASON="唤醒自愈"
    (( POWER_CHANGED == 1 )) && REASON="电源切换 $CUR_POWER→$PW"
    apply_level "$TGT" "$PW" "$REASON"
    CUR_LEVEL="$TGT"
    CUR_POWER="$PW"
    LAST_SWEEP=$NOW
  elif (( NOW - LAST_SWEEP >= SWEEP_SEC )); then
    # 静默兜底，防 EC 复位
    apply_level "$CUR_LEVEL" "$PW" "周期兜底"
    LAST_SWEEP=$NOW
  fi

  # 状态行轻量记录（档位变化才打日志，避免刷屏）
  CUR_TAG="$(level_name "$CUR_LEVEL")-$PW"
  if [[ "$CUR_TAG" != "$LAST_LOGGED" ]]; then
    log_msg "ℹ️ 当前档: $(level_name "$CUR_LEVEL") / $PW (负载 ${CPU}%)"
    LAST_LOGGED="$CUR_TAG"
  fi
done
