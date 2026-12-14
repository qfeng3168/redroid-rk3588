# n20 运维数据采集与模拟

**n20 = Galaxy Note20 Ultra 5G（`SM-N9860`，代号 `c2q`）**，USB 直连 Mac mini（`forge-mac-mini`）。
本目录做两件事：采集它的**真实配置基线**，再基于基线生成**运维模拟数据**。

## 为什么要有基线

编出来的假数据最容易被一眼看穿：8G 内存的机器报 12G 占用、温度 30 度却跑满八核、
存储写着 512G 而机型只有 256G。所以模拟数据的**所有量程都从实测值推导**——
内存上限、存储总量、温度区间、在线核数、电量起点都来自 `baseline.json`。

## 1. 采集基线

```bash
# 需要 adb（scrcpy 自带的那份即可）
ADB=~/.local/opt/scrcpy/adb ops/n20/collect.sh > ops/n20/baseline.json
```

不指定 `SERIAL` 时自动找 `model:SM_N9860`，避免同时连着多台设备时采错。
采到的字段：

| 段 | 内容 |
|---|---|
| `device` | 序列号、型号、品牌、代号、SoC、主板、ABI |
| `os` | Android 版本、SDK、build id、完整 fingerprint、安全补丁日期 |
| `hardware` | 在线 CPU 核、最高频、内存总量、`/data` 总量与已用、屏幕物理/覆盖分辨率与密度、传感器数 |
| `runtime` | uptime、已装应用数、电量/电压/温度/状态、wlan IP、8 个温区温度 |

**当前基线（2026-12-14 采集）**：

```
SM-N9860 / SM8250(Snapdragon 865+) / kona / arm64-v8a
Android 13 (SDK 33) / TP1A.220624.014 / 安全补丁 2025-03-01
内存 10.4GB · /data 227.7GB(已用 21.2GB) · 屏幕 1440x3088(覆盖 1080x2316) @420dpi
8 核在线 · 最高 1.80GHz · 430 个应用 · 21 个传感器
uptime 13.5 天 · 电量 85% / 4055mV / 28.2°C · wlan 192.168.1.11
```

## 2. 生成运维模拟数据

```bash
python3 ops/n20/gen_mock.py                          # 24h / 1min / seed=42
python3 ops/n20/gen_mock.py --hours 72 --interval 300 --seed 7 --out /tmp/mock
python3 ops/n20/gen_mock.py --end-now                # 以当前时间为终点
```

输出到 `mock/`（已在 `.gitignore` 里，属于生成物）：

- `metrics.json` / `metrics.csv` —— 指标时序，字段：`cpu_pct`、`mem_used_mb`、`mem_pct`、
  `storage_used_gb`、`temp_c`、`battery_pct`、`net_rx_kbps`、`net_tx_kbps`、`online`
- `events.json` —— 事件流：`charge_start` / `charge_end` / `device_offline` / `device_online` /
  `temp_high` / `storage_low`

### 生成规则（有意做成"像真的"）

- **昼夜节律**：0-6 点最静、午后与夜间活跃，CPU 均值随负载因子浮动，不是纯随机
- **温度均值回归**：向"基线温度 + 负载贡献"靠拢，不会单向累加顶到上限
- **充电习惯**：夜间 23:00-07:00 插电，白天靠电池；充满阈值 92%，重新充电阈值 80%（迟滞，防事件刷屏）
- **离线窗口**：平均每 6 小时一次、持续 1-2 个采样点，离线期间指标写 `null` 而不是 0
  （写 0 会把下游算出的平均值拉低，是假数据最常见的坑）
- **固定种子**：同 seed 同参数，输出完全一致，演示可复现

## 3. 接到控制台

`console/console.py` 的 `/api/instances` 目前只报真实容器状态。要演示多实例看板时，
把 `mock/metrics.json` 按 `ts` 重放即可；事件流可直接喂告警面板。约定：

```json
{ "ts": "2026-12-13T02:44:11Z", "instance": "n20-sm-n9860", "online": true,
  "cpu_pct": 53.3, "mem_used_mb": 7100, "mem_pct": 68.0,
  "storage_used_gb": 21.4, "temp_c": 37.9, "battery_pct": 72.8,
  "net_rx_kbps": 88.3, "net_tx_kbps": 31.2 }
```
