#!/usr/bin/env python3
"""基于真实设备基线生成运维模拟数据（指标时序 + 事件流）。

为什么要"基于基线"：编出来的假数据最容易被一眼看穿——内存 8G 的机型报 12G 占用、
温度 30 度却跑满 8 核。这里所有量程都从 baseline.json 的真实值推导：
内存上限、存储总量、温度区间、在线核数都来自实测。

用法：
  python3 ops/n20/gen_mock.py                      # 24 小时、1 分钟粒度、种子 42
  python3 ops/n20/gen_mock.py --hours 72 --interval 300 --out /tmp/mock
输出：
  <out>/metrics.json   指标时序
  <out>/metrics.csv    同数据的表格版（方便丢进表格工具看）
  <out>/events.json    事件流（开机/充电/温度告警/存储告警/网络切换）
"""
import argparse
import csv
import json
import math
import os
import random
import time
from datetime import datetime, timedelta, timezone


def load_baseline(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def build_series(base, hours, interval, seed, start):
    rnd = random.Random(seed)
    rt = base["runtime"]
    hw = base["hardware"]

    mem_total_mb = hw["mem_total_kb"] / 1024
    storage_total_gb = hw["storage_data"]["total_kb"] / 1024 / 1024
    storage_used_gb = hw["storage_data"]["used_kb"] / 1024 / 1024
    temp_base = sum(rt["thermal_c"]) / max(len(rt["thermal_c"]), 1)
    battery = rt["battery"]["level_pct"]
    uptime = rt["uptime_s"]

    # 昼夜权重：白天活跃、深夜低谷（0-6 点最静）
    def load_factor(dt):
        h = dt.hour + dt.minute / 60
        return 0.45 + 0.55 * math.sin((h - 3) / 24 * 2 * math.pi) ** 2

    metrics, events = [], []
    steps = int(hours * 3600 / interval)
    charging = False
    offline = False
    prev_temp = temp_base

    for i in range(steps):
        ts = start + timedelta(seconds=i * interval)
        lf = load_factor(ts)
        jitter = rnd.uniform(0.9, 1.12)

        # 偶发离线窗口（模拟断网/重启，每 ~12 小时一次，持续 1-2 个采样点）
        if not offline and rnd.random() < 0.0015:
            offline = True
            down = rnd.randint(1, 2)
            events.append(evt(ts, "warning", "device_offline", "设备离线，adb 连接断开"))
        elif offline:
            down -= 1
            if down <= 0:
                offline = False
                events.append(evt(ts, "info", "device_online", "设备恢复在线"))
        if offline:
            metrics.append(row(ts, base, 0, 0, storage_used_gb, temp_base, battery, 0, 0, False))
            continue

        cpu = min(100.0, 8 + 62 * lf * jitter + rnd.uniform(-3, 3))
        mem_used = min(mem_total_mb * 0.93, mem_total_mb * (0.52 + 0.22 * lf) + rnd.uniform(-120, 120))
        # 温度用均值回归：目标温度随负载走，当前温度向目标靠拢，否则会单向累加顶到上限
        temp_target = temp_base + (cpu / 100.0) * 10.0
        temp = prev_temp + (temp_target - prev_temp) * 0.3 + rnd.gauss(0, 0.15)
        temp = max(24.0, min(46.0, temp))
        prev_temp = temp

        # 充电习惯：夜间（23:00-07:00）插着充电，白天靠电池；低于 20% 也会补电。
        # battery < 80 是迟滞条件（与充满阈值 92 拉开 12 个点），否则充满后会被夜间窗口立刻重新触发，事件刷屏。
        h = ts.hour
        night = h >= 23 or h < 7
        if not charging and (battery < 20 or (night and battery < 80)):
            charging = True
            events.append(evt(ts, "info", "charge_start", f"开始充电（电量 {battery:.0f}%）"))
        elif charging and battery >= 92:
            charging = False
            events.append(evt(ts, "info", "charge_end", "电量已达 92%，停止充电"))
        if charging:
            battery = min(100.0, battery + 0.06)
        else:
            battery = max(0.0, battery - 0.035 * (0.6 + lf))

        storage_used_gb += 0.0004 * interval / 60
        uptime += interval

        rx = abs(rnd.gauss(120, 60)) * lf
        tx = abs(rnd.gauss(40, 25)) * lf

        if temp > 42:
            events.append(evt(ts, "critical", "temp_high", f"温度 {temp:.1f}°C 超过 42°C 阈值"))
        if storage_used_gb / storage_total_gb > 0.85:
            events.append(evt(ts, "warning", "storage_low", f"存储占用 {storage_used_gb:.1f}GB 超过 85%"))

        metrics.append(row(ts, base, cpu, mem_used, storage_used_gb, temp, battery, rx, tx, True))

    return metrics, dedupe_events(events)


def row(ts, base, cpu, mem_mb, storage_gb, temp, battery, rx, tx, online):
    """离线采样点的指标一律写 null：写 0 会让下游算平均值时把曲线拉低，是假数据常见的坑。"""
    mem_total = base["hardware"]["mem_total_kb"] / 1024
    return {
        "ts": ts.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "instance": instance_name(base),
        "online": online,
        "cpu_pct": round(cpu, 1) if online else None,
        "mem_used_mb": round(mem_mb, 0) if online else None,
        "mem_pct": round(mem_mb / mem_total * 100, 1) if online else None,
        "storage_used_gb": round(storage_gb, 2),
        "temp_c": round(temp, 1) if online else None,
        "battery_pct": round(battery, 1) if online else None,
        "net_rx_kbps": round(rx, 1) if online else None,
        "net_tx_kbps": round(tx, 1) if online else None,
    }


def evt(ts, level, code, message):
    return {"ts": ts.strftime("%Y-%m-%dT%H:%M:%SZ"), "level": level, "code": code, "message": message}


def dedupe_events(events):
    """同一 code 连续触发只保留每 30 分钟一条，避免刷屏（真实监控也做聚合）。"""
    out, last = [], {}
    for e in events:
        key = e["code"]
        t = datetime.strptime(e["ts"], "%Y-%m-%dT%H:%M:%SZ")
        if key in last and (t - last[key]).total_seconds() < 1800:
            continue
        last[key] = t
        out.append(e)
    return out


def instance_name(base):
    return "n20-" + base["device"]["model"].lower()


def main():
    ap = argparse.ArgumentParser()
    here = os.path.dirname(os.path.abspath(__file__))
    ap.add_argument("--baseline", default=os.path.join(here, "baseline.json"))
    ap.add_argument("--hours", type=float, default=24)
    ap.add_argument("--interval", type=int, default=60, help="采样间隔（秒）")
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--out", default=os.path.join(here, "mock"))
    ap.add_argument("--end-now", action="store_true", help="以当前时间为终点（默认从 24h 前开始）")
    a = ap.parse_args()

    base = load_baseline(a.baseline)
    end = datetime.now(timezone.utc) if a.end_now else None
    start = (end or datetime.now(timezone.utc)) - timedelta(hours=a.hours)

    metrics, events = build_series(base, a.hours, a.interval, a.seed, start)
    os.makedirs(a.out, exist_ok=True)

    with open(os.path.join(a.out, "metrics.json"), "w", encoding="utf-8") as f:
        json.dump(metrics, f, ensure_ascii=False, indent=1)
    with open(os.path.join(a.out, "events.json"), "w", encoding="utf-8") as f:
        json.dump(events, f, ensure_ascii=False, indent=1)
    if metrics:
        with open(os.path.join(a.out, "metrics.csv"), "w", newline="", encoding="utf-8") as f:
            w = csv.DictWriter(f, fieldnames=list(metrics[0].keys()))
            w.writeheader()
            w.writerows(metrics)

    print(f"基线：{base['device']['model']} / {base['device']['soc']} / "
          f"{base['hardware']['mem_total_kb'] / 1024 / 1024:.1f}GB RAM")
    print(f"生成：{len(metrics)} 个采样点（{a.hours}h / {a.interval}s）、{len(events)} 条事件")
    print(f"输出：{a.out}")


if __name__ == "__main__":
    main()
