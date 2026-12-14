# 盒上运行手册（G98 / RK3588）

> **2026-12-14 决策：基线定为 A13（redroid）。** 下面的 Cuttlefish / A17 内容全部
> 作废，仅作历史记录保留——cvd 容器已于 2026-12-06 删除，A16 官方预构建已下线
> （详见 `docs/DESIGN.md`）。A13 的现状看本节，A17 的内容从 §1 开始，不要再执行。

## 0. A13 现状（2026-12-14 实测）

### 0.1 盒上服务地图

| 服务 | 端口 | 作用 |
|---|---|---|
| `redroid`（docker） | 5555 | 生产实例，`redroid-a13:g98`，A13 / SDK 33 / userdebug |
| `redroid-console.service` | 8088 | 原生 L4 控制台：实例列表、`mgr.sh` 生命周期、L4 六模块调参、网页推流 |
| `redroid-bridge.service` | 18182 | VMOS Edge 客户端兼容面（`container_api/v1`），本手册 §0.3 |
| `redroid-data.service` | — | `/data` ext4 loop 镜像挂载 |
| `redroid-hwc-prep.service` | — | **failed**，DRM/KMS 直通前置；与 HDMI 输出相关，走 adb 投屏时不影响 |

`cvd-bridge.service` 已 `disable --now`，被 `redroid-bridge.service` 取代。

### 0.2 实例池

`/vol1/redroid-inst/` 由 `mgr.sh` 管理（仓库镜像：`instances/pool/`），托管实例
index ≥ 2、adb 端口 `5555+index`、`data.img` 为 24G ext4 loop 镜像：

```bash
/vol1/redroid-inst/mgr.sh list                                  # 全部实例状态
/vol1/redroid-inst/mgr.sh create vm3 3 1440 3088 60 420         # name index w h fps dpi
/vol1/redroid-inst/mgr.sh start|stop|restart|destroy vm3
```

`create` 的第 6 个参数是 dpi，渲染成 `androidboot.redroid_dpi`——面板尺寸和密度
都在 boot args 里定，**不是** `wm size` 的运行时 override。这比 override 干净：
`wm size` 报的就是 Physical size，应用拿到的就是面板真值。

legacy 手工实例 `redroid`(5555) / `redroid2`(5556) 不在 `mgr.sh` 管辖内，用 `docker start/stop`。

实测（2026-12-14）：

```
vm2     adb 5557  stopped  1920x1080   data.img 25GB（11-05 建，有真实数据）
vm3     adb 5558  running  968x2376@420dpi   SM-F956B  ← F6 形态（外屏）
redroid adb 5555  running  1280x800@160dpi（wm size override，物理 1920x1080）← 生产，TV 形态
redroid2 adb 5556 stopped  1920x1080
```

### 0.2.1 设备身份补丁（N20U）

`ops/n20/apply-profile.sh <instance> [adb_port]` 把一个实例改造成 Galaxy Note20 Ultra。
三件事，值全部取自 `ops/n20/baseline.json`：

1. **面板**：只校验（`wm size` 应等于 `hardware.display.physical`），不改——面板由
   boot args 决定，要改必须 `destroy` + `create`。
2. **身份**：把 `/system/build.prop` 抽到 `<instance>/system.build.prop`，末尾追加
   `ro.product.system.*` / `ro.build.*` / `ro.sf.lcd_density`，再以 bind mount 覆盖进
   容器。为什么要换文件而不是 `setprop`：`ro.*` 运行期不可写，而这个镜像虽然带
   `androidboot.redroid_magisk=1`，实际**没有 magisk / resetprop 二进制**。
3. **persona**：补齐 `persist.l4.*`——modem/esim 的运营商（按 IMSI 前 5 位推 MCCMNC）、
   sensors/gnss/camera/mic 默认值。

幂等，可重复跑。实测 vm3：

```
ro.product.model      SM-N9860
ro.product.brand      samsung
ro.product.device     c2q
ro.product.name       c2qzcx
ro.build.fingerprint  samsung/c2qzcx/c2q:13/TP1A.220624.014/N9860ZCSDHYD1:user/release-keys
ro.build.id           TP1A.220624.014
security_patch        2025-03-01
wm size               1440x3088   density 420
```

重启后全部保持（build.prop 走 bind mount，persona 是 `persist.*` 落 /data）。

**注意**：`ro.build.type` 仍是 `userdebug`、签名仍是 `test-keys`，与指纹里的
`user/release-keys` 不一致。这是刻意保留的（要 `adb root` 做控制面），代价是
Play Integrity 过不了——需要过完整性检测时再单独处理。

### 0.2.2 设备身份补丁（F6 / SM-F956B）

`ops/f6/apply-profile.sh <instance> [sim|esim]` 把一个实例改造成 Galaxy Z Fold6，
值取自 `ops/f6/baseline.json`（真机 USB adb 采集）。结构与 N20U 相同：boot args 定外屏
`968x2376@420dpi`、build.prop bind mount 覆盖身份、persist.l4.* persona、自编 AT modem
补 `+CNUM/+CCID/+CRSM` 并支持 eSIM profile 切换。实测 vm3：`SM-F956B / q6q / pineapple`，
eSIM Google Fi 画像（310240 / +1210），WiFi `qfeng`、BT `Willow 的 Z Fold6`。

**🚨 不要覆盖 `ro.build.version.sdk` / `ro.build.version.release`**（2026-12-14 事故）：
F6 真机是 Android 17 / SDK 37，但镜像 framework 是 Android 13 / SDK 33。早期脚本把这两个
属性也写成 17/37，结果 framework 按 SDK37 加载 A17 兼容分支，system_server 进入 crash loop
（PID 每几十秒变、服务数从 233 掉到 50 多、telephony/wifi/bt 全部失效、adb offline）。
修复：只保留 `ro.build.fingerprint` 里的 `17` 做**展示层**伪装，`version.{sdk,release}` 留镜像
原值 33/13。重建后验证判据：`pidof system_server` 连续 3 次不变 && `service list | wc -l` ≈ 233
&& `pidof com.android.phone` 非空 && `adb devices` 为 `device`（非 offline）。

**当前分层状态（重要，别误判为已完成）**：
- ✅ **HAL / 控制面**：AT modem 生效——`gsm.sim.operator.numeric=310240`、`gsm.operator.alpha=T-Mobile`、
  SIM `LOADED`；`container_api/get_android_detail` 上报完整 IMEI/号码/ICCID/WiFi/BT。
- ❌ **framework 上层 App**：所有身份接口仍读不到——`getDeviceId`=-4、`getLine1Number`=null、
  `getSubscriberId`=null、`getSimSerialNumber`=null；`content://telephony/siminfo` 为空。
  根因（2026-12-14 深挖后修正）：**不是缺 IRadioConfig HAL**——单卡场景 reference-ril 不需要
  RadioConfig。真正的断点在 SIM 文件系统：`IccFileHandler` 发 SIM_IO，reference-ril 转成
  `AT+CRSM=<cmd>,<fileid>`，其中 cmd=192 是 GET_RESPONSE。旧 atmodem 一律回 `144,0`（空 payload），
  于是 `UiccProfile` 虽 READY，`IccRecords` 却全空（`iccid=null mImsi=null getOperatorNumeric=null`），
  `SubscriptionInfoUpdater: handleSimLoaded: IccID null` → 不建订阅 → `subId=-1`，上层身份接口全废。

  已做（提交 8b0ae31）：atmodem 移植 Cuttlefish `iccprofile_for_sim0.xml` 的 GET_RESPONSE TLV
  （EF_ICCID 2FE2 / PL 2F05 / AD 6FAD / FPLMN 6F7B / MSISDN 6F40 / MBI/MBDN/MWIS / FDN），
  ICCID 内容按 `persist.l4.*` 动态生成 swapped BCD，未定义 EF 回 `106,130`。盒上 aospless 编译、
  vm3 部署后实测 CRSM 已返回正确 TLV（`AT< +CRSM: 144,0,62178202412183022FE2...`），framework
  解析出 `sw1:0x90 sw2:0x0 Payload: 6217...`。

  **已打通（提交 42c37aa）**：根因是 `IccFileHandler.handleMessage(EVENT_GET_BINARY_SIZE_DONE)`
  用**固定字节偏移**解析 GET_RESPONSE（不是 BER-TLV）：`data[6]==TYPE_EF(4)`、
  `data[13]==structure(0/3)`、`size=data[2]<<8|data[3]`。Cuttlefish 的 BER-TLV 三项全不匹配
  （data[6]=0x83）→ `IccFileTypeMismatch` → 从不发 READ BINARY。改用**经典 15 字节 TS 51.011
  EF descriptor**（如 ICCID `0000000A0000040000002FE2000000`）后，framework 立即发出
  `AT+CRSM=176,12258,0,0,10` 并读到 ICCID BCD；补 EF_IMSI 6F07 后：
  **`subId=1` 建立**（`mDefaultSubId/mActiveDataSubId=1`）、网络 `IN_SERVICE`、
  `gsm.sim.operator.alpha=T-Mobile - US`、`getSubscriberId()` 返回非空 15 位串。重启后 subId
  保持（持久化到 /data）。EF_MSISDN 按 ADN 记录格式返回（14字节 alpha tag + 0791 + swapped BCD）。

  **注意事项**：在 `adb shell`（非特权 uid）下 `getLine1Number()` 返回 `----`、
  `getDeviceId()` 返回 -4、`getSubscriberId()` 返回 IMEI 串——这是 **Android 13 隐私脱敏**
  （无 `READ_PRIVILEGED_PHONE_STATE`），与真机行为一致，不是模拟失败。要看到真实值需用系统签名
  特权 app：`ops/f6/idprobe/` 提供了最小 TelephonyManager 探针源码（本机无 JDK 未构建）。
  **WiFi / BT 上层接入 = redroid 架构硬边界（已调查，不计划攻）：**
  - WiFi：`persist.l4.wifi.{ssid,bssid,mac}` 属性齐全、vendor HAL `android.hardware.wifi@1.0-service`
    和 wificond 都在跑、`wifi`/`wifiscanner` framework 服务已注册，但容器内**只有 eth0/lo，
    没有任何 wlan 设备**（`ip link` 无 wlan0），host 内核无 `cfg80211`/`mac80211`/`hwsim` 模块
    （只有 `wwan_hwsim`，不是 wifi）。`svc wifi enable` 无效，`WifiManager` 永远 `Wi-Fi is disabled`，
    上层拿不到 SSID。要打通须在 **host 内核**编译加载 `mac80211_hwsim` 并把 wlan0 透进容器——
    超出容器层范围，且生产镜像同样如此，判定为既定边界。
  - BT：`persist.l4.bt.{address,name}` 属性齐全、`bluetooth_manager` 服务在、模拟 HAL
    `android.hardware.bluetooth@1.1-service.sim` 在跑，但 `com.android.bluetooth` 反复崩溃
    （tombstone，`alarm.cc:170 FATAL`）。根因：Fluoride `alarm_new_internal` 的 `timer_create`
    用 `SIGEV_THREAD` + `SCHED_FIFO`（需 `CAP_SYS_NICE`），alarm clock 用
    `CLOCK_BOOTTIME_ALARM`（需 `CAP_WAKE_ALARM`）；而 zygote fork 的 app 进程 `CapEff=0`、
    `ulimit -r=0`。`bluetooth.hardware.wakeup_supported=false` 只换 clock 不改 RT 线程，
    实测无效（已回滚）。进一步试过 **Docker `ulimits: rtprio 99`**：容器/init/app 进程的
    `ulimit -r` 确实变成 99，但 bionic（64 位）的 `pthread_create` 在 `sched_setscheduler(SCHED_FIFO)`
    失败时**直接 `return errno`**（`pthread_create.cpp:207`，无降级路径），仍 FATAL（已回滚）。
    根因在内核：host 为 `CONFIG_RT_GROUP_SCHED=y` + cgroup v2 无 `cpu.rt.max` 接口，RT 带宽被锁死；
    铁证是 **host 上 root 执行 `chrt -f 1 sleep 0.1` 也返回 Operation not permitted**——
    连宿主 root 都无法设 SCHED_FIFO，容器层无解。sepolicy 允许 bluetooth 用 cap 也没用——cap 在 fork
    时就丢了。要打通须改 host 内核 RT 配置（给 RT 组配 runtime 或重编内核关 RT_GROUP_SCHED）
    或重编 btservices apex——属运维/内核层决策，超出容器范围，生产镜像亦如此。
    32 位规避也不可行：bionic 的 `return errno` 只在 `#if defined(__LP64__)`（64 位）下生效，
    理论上 32 位进程遇 sched 失败只 warning 不返回；但 apex 里 `libbluetooth_jni.so`
    **只有 64 位 arm64 版**（`find` 全系统仅两处，均 64-bit ELF），32 位 zygote 进程加载不了，
    栈无法在 32 位运行。至此容器层三条路（wakeup clock / rtprio rlimit / 32-bit）全部封死。
  - **交付形态**：WiFi/BT 身份通过 `persist.l4.*` 属性 + `container_api/get_android_detail` 上报
    （实测返回 `wifi_ssid=qfeng / wifi_bssid=38:9e:80:6d:fb:0b / bt_address=24:24:B7:1A:DB:48 /
    bt_name=Willow 的 Z Fold6`），即"控制面/属性层模拟"，与 VMOS Edge 的产品形态一致。
    上层 framework 真接入受 redroid 内核/zygote 限制，属既定边界。

  **虚拟电池（已修复，2026-12-14）**：redroid 无 `power_supply` 节点，`dumpsys battery`
  默认全 0（`present=false/level=0`），App 读到空电池。修法与坑：
  - `dumpsys battery set` 可设 `present/level/status/temp/counter/ac/usb/wireless`
    （**不支持** health/voltage/technology——`voltage=0/technology=空` 是硬限制，
    因无 sysfs 节点；对绝大多数 App 无影响）。
  - **坑**：在 guest 侧 magisk `service.d` 脚本里执行这些 set 会让容器退出（exit 130）；
    `dumpsys battery reset` 同样致命。假 `power_supply` sysfs bind mount 也不行——
    example health HAL 靠内核 uevent 发现设备，bind mount 的普通文件不触发 uevent。
    `IBatteryPropertiesRegistrar` 只有 get/scheduleUpdate，无注入接口。
  - **正解**：宿主侧 `docker exec` 逐项 set、每项间隔 3 秒（快速连发会让容器退出）。
    脚本 `ops/f6/battery/bat-inject.sh`，幂等（level==78 且 present==true 就跳过），
    由宿主 systemd `bat-inject.timer` 每 120 秒触发，实例重启后自动恢复。
    盒上已部署 `/usr/local/bin/bat-inject.sh` + `bat-inject.service/.timer`（active）。
  - 实测：vm3 `present=true/level=78/status=3(放电)/temp=253(25.3°C)/counter=3200000(3200mAh)`，
    重启后 timer 自动恢复；`get_android_detail` 上报 `battery{level,present,status,temp,counter}`
    与 `battery_pct=78.0`。

### 0.3 container_api 兼容面（18182）

给 vmos-edge-desktop 用，端点与已退役的 cvd-bridge 完全一致，客户端无需改动。
实现在 `console/container_api.py`，实例发现逻辑与 `console.py` 共用同一份规则。

```bash
B=http://127.0.0.1:18182
curl -s -X POST $B/v1/heartbeat -d '{}'
curl -s -X POST $B/v1/systeminfo -d '{}'
curl -s -X POST $B/container_api/v1/get_db -d '{}'
curl -s -X POST $B/container_api/v1/get_android_detail -d '{"db_id":"redroid"}'
curl -s -X POST $B/container_api/v1/screenshots -d '{"db_id":"redroid"}' -o s.png
curl -s -X POST $B/container_api/v1/input -d '{"db_id":"redroid","action":"tap","x":640,"y":400}'
curl -s -X POST $B/container_api/v1/run    -d '{"db_id":"vm2"}'   # mgr.sh start
curl -s -X POST $B/container_api/v1/stop   -d '{"db_id":"vm2"}'
curl -s -X POST $B/container_api/v1/reboot -d '{"db_id":"vm2"}'
```

浏览器直接看画面：`http://<box>:18182/stream?db_id=redroid`（jmuxer 解 H.264）。

实测（2026-12-14）：握手 101 + accept 校验通过；6s 内 26 个 binary frame / 152KB；
NAL 序列 `SPS→PPS→SEI→IDR→P`；**TTFB 0.42s**；截图 200 / PNG magic 正确；
未运行实例正确返回 409，未知实例 404，非法动作 400。

投屏走 `adb exec-out screenrecord --output-format=h264`，**不需要 scrcpy，也不需要 HDMI**。
两个坑已修：
- 推流尺寸必须按 guest 实际宽高比算（`1280x800 → 960x600`），写死 `960x540` 会拉伸
- 读流必须用 `read1()` 而非 `read(65536)`，否则静态画面下会攒满 64KB 才转发，首帧延迟数秒

---

# 以下为 A17 / Cuttlefish 历史记录（已作废，勿执行）

全链：CI 建 host 包 → CI 打容器镜像 → GHCR → 盒子经 1ms 镜像拉取 → docker run → launch_cvd。
宿主机（fnOS）不装任何包、不动网络配置；CVD 网络建在容器自己的 netns 里。

## 1. 拉镜像（盒子直连 Google/ghcr 都慢或超时，必须走 1ms）

```bash
docker pull ghcr.1ms.run/qfeng3168/cuttlefish-orchestration:rk3588        # 1.97GB ≈ 83s
docker tag ghcr.1ms.run/qfeng3168/cuttlefish-orchestration:rk3588 cuttlefish-orchestration:rk3588
docker pull ghcr.1ms.run/qfeng3168/cuttlefish-guest-images:16644040        # guest 镜像包（scratch 镜像）
docker create --name gi-tmp ghcr.1ms.run/qfeng3168/cuttlefish-guest-images:16644040 /bin/true
mkdir -p /vol2/cuttlefish/images && docker cp gi-tmp:/images/. /vol2/cuttlefish/images/ && docker rm gi-tmp
cd /vol2/cuttlefish/images && sha256sum -c SHA256SUMS
mkdir -p /vol2/cuttlefish/work && cd /vol2/cuttlefish/work
tar xzf ../images/cvd-host_package.tar.gz
unzip -o ../images/aosp_cf_arm64_only_phone-img-16644040.zip
```

## 2. 起 HO 容器

> 已固化为脚本：`scripts/cvd-ho.sh up`（等价于下面的 `docker run`，并把 `--ulimit nofile` 写死，防止手敲漏掉）。

**`--ulimit nofile` 是生死线**：默认软限额 1024 会让 Android 的 crosvm 在 virtio_blk 建 async tube 时 EMFILE panic（exit 后不按 code 32 重启，实例假死、kernel.log 停在 U-Boot）。

```bash
docker run -d --name cvd-ho --privileged --ulimit nofile=524288:524288 \
  -v /vol2/cuttlefish:/cvd \
  -p 127.0.0.1:2080:2080 -p 127.0.0.1:2443:2443 \
  -p 127.0.0.1:1080:1080 -p 127.0.0.1:1443:1443 \
  cuttlefish-orchestration:rk3588
# HO 就绪判据：curl http://127.0.0.1:2080/ → 200（约 20s 内）
```

注：实例数据放 /vol2（NVMe，383/694 MB/s）；Docker 数据根在 /vol1（SATA，196/251 MB/s），别把实例放默认 overlay 里。

## 3. 拉实例（容器内，软件渲染基线）

> 已固化为脚本：`scripts/cvd-instance.sh template` → `create a17-1 --memory 2048 --cpus 4` → `start a17-1`。
> 每实例独立 `work/`（独立 cuttlefish_runtime，即独立 /data），镜像用硬链接克隆不重复占盘。

```bash
docker exec cvd-ho sh -c 'cd /cvd/work && HOME=/cvd/work ./bin/launch_cvd -daemon \
  -report_anonymous_usage_stats=n -gpu_mode=guest_swiftshader \
  -memory_mb=4096 -cpus=4 -resume=false'
# 验证 + 计时：轮询 ./bin/adb -s localhost:6520 shell getprop sys.boot_completed → 1
# 实测冷启动（-resume=false）47s 到 boot_completed（Android 17，CP2A.260605.016）
docker exec cvd-ho sh -c 'cd /cvd/work && HOME=/cvd/work ./bin/stop_cvd'   # 停实例
```

## 已知现象

- 图形探测在容器内报 EGL/Vulkan 不可用属正常：软件渲染走 guest_swiftshader，与宿主 Mali 无关；gfxstream 硬件渲染是 M4 探索项。
- `docker exec` 断开不会杀掉 -daemon 的实例进程组（实测 SSH 会话被掐后实例继续启动）。
- webRTC/vsock 的 connect 报错刷 launcher.log = guest 没起来时的连锁噪音，先查 crosvm 自己的日志行（`grep "^crosvm " logs/launcher.log`）。

## Optimized launch profile (2026-10-27, measured)
Baseline 4G/full-peripherals: 4.3 GiB steady, 47 s boot. Optimized: **2.68 GiB steady, 35 s boot**.
- `-memory_mb=2048` (A17 practical floor: guest MemAvailable ~0.7 GiB at 2G)
- Trims that WORK via flags: `-enable_host_bluetooth=false -enable_host_nfc=false -enable_host_uwb=false -enable_modem_simulator=false -record_screen=false` (casimir/modem/screen_recording processes disappear; saves ~50 MiB fleet RSS)
- netsimd (~26 MiB) CANNOT be disabled by flags in this build: generated config has `start_netsim: true` + `has_bluetooth: true` from the phone device config; `-enable_host_bluetooth=false` only sets `enable_host_bluetooth_connector: false`; `-netsim=false` is a no-op for this. Do not hand-edit the generated cuttlefish_config.json.
- Fleet accounting (RSS): Android crosvm = guest RAM; OpenWrt crosvm ~230 MiB is a second VM (guest router/Wi-Fi AP); all other ~50 host processes ≈ 355 MiB total, HO itself only ~6 MiB.

## M4 verdict: gfxstream HW rendering NOT viable on stock G98 stack (2026-10-27, measured)
Explored all three gfxstream routes against the Mali-G610 (ARM g24p0 blob, kbase /dev/mali0 only):
- **Vulkan plumbing WORKS**: staging the host Mali Vulkan stack (libMaliVulkan.so.1 + libmali.so.1.9.0 + libmali-hook.so.1.9.0 + libxcb-dri2.so.0 + mali.json ICD) into the container's default paths (/usr/share/vulkan/icd.d + /usr/lib/aarch64-linux-gnu + ldconfig) makes graphics_detector enumerate Mali-G610 with NO env vars. Staging dir kept at /vol2/cuttlefish/mali-stack.
- **Wall 1 (vhost-user GPU)**: `-gpu_mode=gfxstream_guest_angle` defaults to vhost-user GPU on arm64, which hard-requires VK_EXT_external_memory_host — absent on g24p0 → assemble_cvd aborts. Flag to disable is `-gpu_vhost_user_mode=off` (NOT --enable_gpu_vhost_user, which launch_cvd rejects).
- **Wall 2 (pure gfxstream)**: crosvm renderer init fails — host EGL cannot initialize a display headless. Proven twice: env-based (LD_LIBRARY_PATH/VK_DRIVER_FILES) and full default-path install of Mali EGL/GLES/GBM stubs in a privileged container with /dev/dri present.
- **Wall 3 (guest_angle in-process)**: renderer init HANGS — v_gpu thread parked in futex, crosvm never opens /dev/mali0, guest kernel log stays 0 bytes (35 min). OpenWrt sidecar boots fine.
- **No mesa escape**: the GPU has NO DRM node (card0=rockchip-drm display, card1/renderD128=RKNPU). Panfrost/PanVK would need a kernel swap — out of scope on the production NAS.
- Reopen conditions: ARM driver gaining VK_EXT_external_memory_host, a BSP kernel exposing a panfrost DRM GPU, or gfxstream dropping its host-EGL dependency.
- Production baseline stays guest_swiftshader (36 s boot, 2.33 GiB at the optimized 2G profile).


## 1080p60 profile + low-RAM experiments (2026-10-27, measured)

**Working 1920x1080@60 config** (verified boot_completed=1, adb online, screencap OK):
```bash
docker exec cvd-ho sh -c 'cd /cvd/work && HOME=/cvd/work ./bin/launch_cvd -daemon \
  -report_anonymous_usage_stats=n -gpu_mode=guest_swiftshader \
  -memory_mb=2048 -cpus=4 -resume=false \
  -x_res=1920 -y_res=1080 -refresh_rate_hz=60 \
  -enable_host_bluetooth=false -enable_host_nfc=false -enable_host_uwb=false -record_screen=false'
# NOTE: modem simulator intentionally left ON (default). Boot ~49 s incl. assembly.
# Fleet: RSS sum ~2.72 G over ~50 procs (docker stats 2.52 GiB); guest MemAvailable ~0.65 G.
# Reality check: refresh is configured 60 Hz, but SwiftShader rendering at 1080p is
# CPU-bound — Settings scroll test: 29 frames, 83% janky. Static/light UI is fine.
```

**⚠️ `-enable_modem_simulator=false` is NOT a safe trim** (supersedes the "Trims that WORK" list above, which included it from a boot_completed-only check at 720p):
- Guest `vendor.ril-daemon` exits status 1 in ~36 ms and init restarts it 200+ times; the phone process (uid 1001) storms servicemanager for `IRadioData/slot1` every ~200 ms (`ctl.interface_start` churn).
- At 720p/2G it once still reached boot_completed in 36 s; at 1080p and/or ≤1G guest RAM it blocks boot indefinitely (verified >20 min at 1024M full, >34 min at 768M minimal; guest-internal proof: keystore2 `await_boot_completed ... Overdue 1768s`).
- With the simulator ON: ril-daemon starts once, modem_simulator logs "added one RIL client", IRadioData mentions drop to single digits. Keep it ON.

**⚠️ adb can lie**: after several launch/stop cycles the container's adb server loses the device registration — `adb devices` is empty while the guest is fully booted. Ground truth is the guest logcat (`/cvd/work/cuttlefish_runtime/logcat`): `Finished processing BOOT_COMPLETED for u0` = booted; keystore2 `await_boot_completed` overdue lines = not booted. Fix: inside the container run `./bin/adb connect localhost:6520` to re-register.

**1G-total quest verdict**: fleet ≤1 GiB AND bootable is **not achievable** with this build's launch flags. 768M minimal + wifi off hit 906 MiB fleet but never completed boot (34 min); 1024M full/minimal likewise. Smallest verified bootable class is 2G guest (fleet ≈2.5 G at 1080p). The wedged-boot data stub from these experiments is kept as `instances/cvd-1/*.wedged-bak`.
