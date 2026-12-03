#!/bin/zsh
set -euo pipefail

STATE_DIR="$HOME/Library/Application Support/ryzenadj-macos"
STATE_FILE="$STATE_DIR/active-profile"
STATE_ARGS_FILE="$STATE_DIR/active-args"
APP_LOG="$HOME/Library/Logs/ryzenadj-macos-app.log"
DAEMON_LOG="$HOME/Library/Logs/ryzenadj-macos-daemon.log"
ZM_BIN="$HOME/Documents/codex/tools/zenmaster-venv/bin/zenmaster"
PASSWORD_FILE="$HOME/.ryzen/password.txt"

profile="unknown"
args="unknown"
source_log="none"
last_line="no log"

[[ -f "$STATE_FILE" ]] && profile="$(<"$STATE_FILE")"
[[ -f "$STATE_ARGS_FILE" ]] && args="$(<"$STATE_ARGS_FILE")"

if [[ -f "$APP_LOG" ]]; then
  source_log="$APP_LOG"
  last_line="$(tail -n 1 "$APP_LOG" 2>/dev/null || echo 'no log')"
fi

if [[ -f "$DAEMON_LOG" ]]; then
  daemon_line="$(tail -n 1 "$DAEMON_LOG" 2>/dev/null || echo 'no log')"
  if [[ "$source_log" == "none" ]] || [[ "$daemon_line" != "no log" ]]; then
    source_log="$DAEMON_LOG"
    last_line="$daemon_line"
  fi
fi

# 通过 ZenMaster 读取 SMU 实时传感器（只读，需 root）。
# 已修复：现役老 dcook DirectHW 1.4 方法表按 24 字节 iomem64_t 校验入参，
# 旧封装用 12 字节被 IOUserClient 拒绝；directhw.py 已改为 24 字节，mailbox/SMN 读取打通。
hw_status="SMU 硬件读取不可用（DirectHW 未就绪）"
if [[ -x "$ZM_BIN" && -r "$PASSWORD_FILE" ]]; then
  sensors_json="$(sudo -S "$ZM_BIN" --sensors --json < "$PASSWORD_FILE" 2>/dev/null || true)"
  if [[ -n "$sensors_json" ]]; then
    hw_status="$(printf '%s' "$sensors_json" | /usr/bin/python3 -c '
import sys, json
try:
    d = json.load(sys.stdin)
    def f(k):
        v = d.get(k)
        return v if v is not None else 0.0
    gfx_p = d.get("gfx_power")
    gfx_p_s = ("%.1fW" % gfx_p) if isinstance(gfx_p, (int, float)) else "—"
    print("CPU  %.1f°C  负载 %.0f%%  封装 %.1fW  SOC %.1fW" % (
        f("tctl_temp"), f("cclk_busy"), f("socket_power"), f("soc_power")))
    print("核显  %.1f°C  %.0fMHz  电压 %.2fV  功耗 %s" % (
        f("gfx_temp"), f("gfx_clk"), f("gfx_volt"), gfx_p_s))
    print("L3   %.1f°C  FCLK %.0fMHz  内存 %.0fMHz" % (
        f("l3_temp"), f("fclk"), f("mem_clk")))
    print("功耗墙  STAPM %.1fW / Fast %.1fW / Slow %.1fW" % (
        f("stapm_limit"), f("fast_limit"), f("slow_limit")))
except Exception:
    sys.exit(1)
' 2>/dev/null)" || hw_status="SMU 硬件读取解析失败"
  fi
fi

# 通过 SMC 直读电池状态（普通用户即可，无需 root）。
SMCDUMP="$HOME/Documents/codex/tools/smcdump"
battery_status="电池 SMC 读取不可用"
if [[ -x "$SMCDUMP" ]]; then
  battery_status="$("$SMCDUMP" 2>/dev/null | /usr/bin/python3 -c '
import sys, re
d = {}
for line in sys.stdin:
    m = re.match(r"^(\S+)\s+size=(\d+)\s+type=(\S+)\s+raw=([0-9a-f]+)", line)
    if m:
        d[m.group(1)] = bytes.fromhex(m.group(4))
def u16(b): return (b[0] << 8) | b[1]
try:
    pct  = d["BFCL"][0]
    cyc  = u16(d["B0CT"])
    rm   = u16(d["B0RM"])
    fc   = u16(d["B0FC"])
    ac   = bool(d["ACIN"][0] & 1)
    tag  = "插电" if ac else "放电中"
    print("电池 %d%%（%d/%d mAh · 循环 %d · %s）" % (pct, rm, fc, cyc, tag))
except Exception:
    sys.exit(1)
' 2>/dev/null)" || battery_status="电池 SMC 解析失败"
fi

printf '当前 RyzenAdj 档位: %s\n当前参数: %s\n\n--- ZenMaster SMU 硬件实测 ---\n%s\n\n--- 电池 ---\n%s\n\n最近日志: %s\n日志文件: %s\n' \
  "$profile" "$args" "$hw_status" "$battery_status" "$last_line" "$source_log"
