# 目标形态：本地边缘云手机平台（对标 VMOS Edge）

本文是**目标锚点**，不是设计文档。DESIGN.md 讲「怎么在 RK3588 上跑通 Cuttlefish」，
本文讲「跑通之后要长成什么样」。所有实现取舍以本文的能力矩阵为准。

对标产品：VMOS Edge（本地边缘计算盒子 + 容器化 Android + PC 管理端）。
参考：https://help.vmosedge.com/en/introduction/product-intro

## 0. 一句话定位

> 一台 RK3588 盒子，本地跑多个 Android 实例，Web 端统一管理、投屏操控、
> 虚拟外设可按实例配置，数据完全留在本地。

与 VMOS Edge 的差别不在架构，在**虚拟外设的深度**：VMOS Edge 给的是
「虚拟定位 / 改机型 / 定制 IP」，本项目 L4 轨给的是**可编程的 HAL 级虚拟设备**
（GNSS / 摄像头 / 麦克风 / 传感器 / 调制解调器），这是可以做出差异化的地方。

## 1. 能力矩阵

图例：✅ 已有可用 ｜ 🟡 部分实现 / 未产品化 ｜ ❌ 缺失

| # | VMOS Edge 能力 | 本项目对应 | 状态 | 落点 |
|---|---|---|---|---|
| 1 | 容器化运行 Android | redroid A13（生产在跑，SDK 33 / userdebug） | ✅ | `/vol1/redroid` |
| 2 | 多版本 Android 并行 | **仅 A13**。A16 官方预构建已下线、A17 cvd 容器已删（2026-12-06），两轨均退役 | ❌ | 决策见 `docs/DESIGN.md` |
| 3 | 单盒多实例并行 | `mgr.sh` 托管池（index≥2，adb 5555+N，24G data.img）+ legacy `redroid`/`redroid2` | ✅ | `/vol1/redroid-inst` |
| 4 | 按硬件性能自动分配资源 | 无 | ❌ | 需补容量守卫（15G 内存是硬约束） |
| 5 | 性能可调（CPU/内存/分辨率/FPS） | 建实例时定 `WIDTH/HEIGHT/FPS`（`mgr.sh create`）；运行期 `wm size/density` | 🟡 | 未进控制台 UI |
| 6 | 实时投屏 + 键鼠控制 | `console/`（8088）与 `container_api`（18182）均实现 H.264 推流 + 触摸/按键注入 | ✅ | 实测 TTFB 0.42s |
| 7 | 文件拖拽 / 截图 / 录屏 | `container_api/v1/screenshots` 已通；push/install 走 `apk_*.sh` | 🟡 | 无 UI 入口 |
| 8 | ADB 接入 | 5555 端口映射 + `adb connect` | ✅ | — |
| 9 | Logcat 调试 | `docker logs` / `adb logcat` 手工 | 🟡 | 未进控制台 |
| 10 | 每实例独立存储、互不干扰 | 每实例独立 `/data` 卷（`/vol1/redroid/data`） | ✅ | compose 模板化 |
| 11 | 脚本执行 / 第三方自动化 | 无 | ❌ | 需 REST API |
| 12 | API / SDK 集成 | `console/console.py` 有 `/api/instances` 雏形 | 🟡 | 需补生命周期与鉴权 |
| 13 | 只允许官方签名镜像 | 本仓库 `patches/` + `versions.env` 钉版本 | 🟡 | 缺镜像校验闸门 |
| 14 | SELinux 策略隔离 | 未验证 | ❌ | 低优先级 |
| 15 | **虚拟定位（GNSS）** | `l4/gnss` AIDL HAL，fix/SV/NMEA 可注入 | ✅ | 差异化优势 |
| 16 | **虚拟摄像头** | `l4/camera` AIDL provider，合成帧 + JPEG | ✅ | 差异化优势 |
| 17 | **虚拟麦克风** | `l4/audio-hal` 32-bit HAL，sine/silence/wav | ✅ | 差异化优势 |
| 18 | **虚拟传感器** | `l4/sensors` HAL，mode/accel/gyro 可调 | ✅ | 差异化优势 |
| 19 | **虚拟 SIM / eSIM** | `l4/modem` + eSIM 双 profile | ✅ | 差异化优势 |
| 20 | 改机型信息 | `persist.l4.*` sysprop persona | ✅ | 差异化优势 |

**结论：架构上 1/8/10/15-20 已成立，缺的是 3/4/5/11/12 这层「编排 + 对外接口」。**
VMOS Edge 的护城河是产品化程度，不是虚拟化技术；本项目反过来，技术深度有了，产品化欠账。

## 2. 三条硬约束（从既有实测得来，不可违反）

1. **不在盒子上编 AOSP。** 15G 物理内存跑 A17 soong bootstrap 必被 OOM 杀（2026-11-03 实测 5 次
   全 exit 137）。A17 只走「官方预构建镜像 + patches/」路线，编译一律在 CI。
2. **HO 容器的 `--ulimit nofile` 是生死线。** 默认 1024 会让 crosvm 在 virtio_blk 建 async tube
   时 EMFILE panic，表现为实例假死、kernel.log 停在 U-Boot。
3. **实例数据必须放 `/vol2`（NVMe）。** `/vol1` 是 SATA，实例放上去 I/O 直接掉档。

## 2.5 交付形态：HAL 编进镜像，不做运行时挂载（2026-12-14 决策）

早期把 L4 的 HAL 用 `docker run -v ...:/vendor/bin/hw/xxx` 一条条 bind mount 进去。这条路走不通：

- 镜像本身不知道这些文件存在，`docker pull` 下来的镜像不带 HAL，分发/回滚/OTA 全部不成立；
- 每次 recreate 靠 compose 那几十行 `-v` 撑着，漏一条就是某个外设静默失效；
- `/vendor` 在镜像里本来就是真目录（实测 `drwxr-xr-x root root /vendor`），
  文件本来就该待在镜像层里。

现在的形态：

| 层 | 内容 | 在哪构建 |
|---|---|---|
| `instances/redroid-a13/Dockerfile` | 4 个机型无关的 L4 HAL 服务（sensors/gnss/camera/modem），多阶段从 `redroid-l4-*` 制品镜像 COPY | CI（`build-image-redroid.yml`），纯 COPY 无 RUN，arm64 不需 QEMU |
| `instances/redroid-a13/Dockerfile.box` | RK3588 专有件：`hwcomposer.drm.so`、HDMI 音频 HAL + libtinyalsa、`build.prop`、`redroid.common.rc` | 盒上（依赖本机 Mali-G610 与 VOP 通路，放通用 CI 会毒化其他板子） |
| `scripts/pack-hwc.sh` | 从生产目录收集上面那批直通件成构建上下文 | 盒上，一次性 |

**SELinux 实测结论：`getenforce` = `Disabled`**，所以写进镜像层不存在上下文标签问题。
若将来切 enforcing，必须同步 `file_contexts` 与 sepolicy —— 这是本决策唯一的未结项。

## 2.6 数据持久化（2026-12-14）

两条轨的 `/data` 都**不是容器/虚拟机的临时层**，而是独立镜像文件，换镜像、重启、升级都不丢。

| 轨 | guest 内 | 持久化机制 | 落盘位置 |
|---|---|---|---|
| A13 redroid | `/data` | ext4 环回镜像，由 `redroid-data.service` 在 docker 之前挂载 | `/vol1/redroid/data.img`（24G 稀疏，`chattr +C`） |
| A17 Cuttlefish | `/data`（F2FS，卷标 `data`） | cvd `-data_image=` 指向每实例独立的 `userdata.img`，`-blank_data_image_mb` 控制首次大小 | `/vol2/cuttlefish/instances/<name>/data/userdata.img` |

**A13 为什么用环回镜像而不是直接挂目录**：`/vol1` 的 btrfs 带 fnOS trimacl，会把容器创建的文件
强制写成 0701，导致 zygote(uid 1000) 读不了 `/data/resource-cache/*.idmap`，引导死循环。
环回镜像里是 ext4，权限由 ext4 自己管，绕开这个坑。

**A17 的实例隔离**：`scripts/cvd-instance.sh` 给每个实例建独立 `data/` 目录并传 `-data_image`，
所以两个实例的数据互不可见；`list` 会显示每个实例数据盘的实际占用。

**快照与回滚**（A17 轨，`cvd-instance.sh`）：

```
snapshot <name> [标签]     停机后 cp --reflink=auto 整盘快照（同 FS 上写时复制，几乎不占盘）
snapshots <name>           列出快照
restore <name> <标签>      从快照恢复数据盘
rm <name> --keep-data      删实例但保留数据盘（挪到 instances/.orphan-data-<name>-<时间戳>）
```

快照前必须停机：运行中抓到的镜像可能写到一半，恢复回去就是坏的。

## 3. 里程碑（相对 DESIGN.md 的 M0-M5 追加）

| 里程碑 | 判据 | 状态 |
|---|---|---|
| M3 CV 轨成立 | A17 `boot_completed=1`，35s/2.68GiB | ⛔ 已退役（cvd 容器 2026-12-06 删除） |
| M4 gfxstream 探索 | 结论：stock G98 栈不可行 | ✅ 已定论，不阻塞 |
| **M6 实例编排** | 一条命令建/起/停/删实例，参数可调 | ✅ `mgr.sh create/start/stop/restart/destroy/list`，实测 vm2 有 25G 数据盘 |
| **M7 控制台接管实例** | Web 端看到实例列表、开关机、调参 | ✅ `console/`（8088）+ `container_api`（18182），投屏+输入+生命周期+L4 调参 |
| **M8 镜像闸门** | 非钉死 build id / sha256 不符的镜像拒绝启动 | 待做（A17 的 build-a17.yml 闸门已作废，需按 A13 镜像重做） |
| **M9 对外 API** | REST 建实例 + adb 通道 + 脚本下发 | 🟡 `container_api/v1` 已覆盖 run/stop/reboot/input/screenshots/detail；缺 `create` 与脚本下发 |

## 4. 明确不做

- 不做 PC 桌面客户端（VMOS Edge 是 PC 客户端形态；本项目走 Web，降低分发成本）。
  但保留 `container_api/v1` 兼容面，让 vmos-edge-desktop 这类现成客户端能直接连。
- **不做 A16 / A17**（2026-12-14 定）：A16 官方预构建已下线、只能自己 sync 编译，
  15G 内存跑 soong bootstrap 必 OOM；A17 依赖的 cvd 容器已删除，且补丁需从 A16 移植
  （22 个里 8 个失败）。两者都缺「预构建」这一前提，A13 是唯一可交付基线。
- 不做公网中转 / 云端多盒集群（本地盒子定位，跨盒管理留给后续）。
