#!/bin/bash
# 采集 Galaxy Note20 Ultra（SM-N9860，代号 n20）的配置基线，输出 JSON 到 stdout。
#
# 用途：作为运维模拟数据的真实基线（机型/内存/存储/温度/网络都是实测值，
#       不是编的），也是以后比对"设备有没有被人动过"的参照。
#
# 用法：
#   ops/n20/collect.sh > ops/n20/baseline.json
#   ADB=~/.local/opt/scrcpy/adb SERIAL=R5CR312CRHL ops/n20/collect.sh
set -eu

ADB=${ADB:-adb}
SERIAL=${SERIAL:-}

# 没指定序列号就自动找 SM-N9860（同时连着多台设备时避免采错）
if [ -z "$SERIAL" ]; then
  SERIAL=$("$ADB" devices -l | awk '/model:SM_N9860/{print $1; exit}')
  [ -n "$SERIAL" ] || { echo "没找到 SM_N9860（Note20 Ultra），请用 SERIAL= 指定" >&2; exit 1; }
fi

sh_() { "$ADB" -s "$SERIAL" shell "$@" 2>/dev/null | tr -d '\r'; }
prop() { sh_ "getprop $1"; }
num() { printf '%s' "$1" | tr -dc '0-9.-'; }

MEM_KB=$(num "$(sh_ 'grep MemTotal /proc/meminfo' | awk '{print $2}')")
DATA_TOTAL=$(num "$(sh_ 'df /data' | tail -1 | awk '{print $2}')")
DATA_USED=$(num "$(sh_ 'df /data' | tail -1 | awk '{print $3}')")
UPTIME=$(num "$(sh_ 'cat /proc/uptime' | awk '{print int($1)}')")
PKGS=$(num "$(sh_ 'pm list packages' | wc -l)")
BATT_LEVEL=$(num "$(sh_ 'dumpsys battery' | awk -F: '/level/{print $2; exit}')")
# 注意用 ^ *voltage: 锚定行首，否则会先命中 Maxchargingvoltage:0
BATT_MV=$(num "$(sh_ 'dumpsys battery' | awk -F: '/^ *voltage:/{print $2; exit}')")
BATT_T=$(num "$(sh_ 'dumpsys battery' | awk -F: '/temperature/{print $2; exit}')")
BATT_ST=$(num "$(sh_ 'dumpsys battery' | awk -F: '/status/{print $2; exit}')")
WLAN=$(sh_ 'ip -o addr show wlan0' | awk '/inet /{print $4; exit}')
CORES=$(sh_ 'cat /sys/devices/system/cpu/online')
FREQ_MAX=$(num "$(sh_ 'cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_frequencies' | awk '{print $NF}')")
WM_SIZE=$(sh_ 'wm size' | awk -F': ' '/Override/{print $2} END{if(!NR)print ""}')
WM_PHYS=$(sh_ 'wm size' | awk -F': ' '/Physical/{print $2}')
WM_DENS=$(sh_ 'wm density' | awk -F': ' '/Physical/{print $2}')
# 温度取前 8 个 zone，换算成摄氏度（毫度 → 度，保留一位）
THERMAL=$(sh_ 'for z in /sys/class/thermal/thermal_zone*/temp; do cat $z 2>/dev/null; done' \
          | head -8 | awk '{printf "%s%.1f", (NR>1?",":""), $1/1000}')
SENSORS=$(num "$(sh_ 'dumpsys sensorservice' | grep -c 'android.sensor\.')")

cat <<EOF
{
  "collected_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "collected_from": "$(hostname -s)",
  "device": {
    "serial": "$SERIAL",
    "model": "$(prop ro.product.model)",
    "brand": "$(prop ro.product.brand)",
    "device_codename": "$(prop ro.product.device)",
    "soc": "$(prop ro.soc.model)",
    "board": "$(prop ro.board.platform)",
    "abi": "$(prop ro.product.cpu.abi)"
  },
  "os": {
    "release": "$(prop ro.build.version.release)",
    "sdk": $(num "$(prop ro.build.version.sdk)"),
    "build_id": "$(prop ro.build.id)",
    "fingerprint": "$(prop ro.build.fingerprint)",
    "security_patch": "$(prop ro.build.version.security_patch)"
  },
  "hardware": {
    "cpu_online": "$CORES",
    "cpu_freq_max_khz": ${FREQ_MAX:-0},
    "mem_total_kb": ${MEM_KB:-0},
    "storage_data": { "total_kb": ${DATA_TOTAL:-0}, "used_kb": ${DATA_USED:-0} },
    "display": {
      "physical": "$WM_PHYS",
      "override": "$WM_SIZE",
      "density_dpi": $(num "$WM_DENS")
    },
    "sensors": ${SENSORS:-0}
  },
  "runtime": {
    "uptime_s": ${UPTIME:-0},
    "packages": ${PKGS:-0},
    "battery": {
      "level_pct": ${BATT_LEVEL:-0},
      "voltage_mv": ${BATT_MV:-0},
      "temperature_c": $(awk -v t="${BATT_T:-0}" 'BEGIN{printf "%.1f", t/10}'),
      "status": ${BATT_ST:-0}
    },
    "wlan_ip": "$WLAN",
    "thermal_c": [${THERMAL}]
  }
}
EOF
