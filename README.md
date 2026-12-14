# redroid-rk3588

RK3588 云手机项目的适配仓库。**基线：redroid A13**（2026-12-14 定）——容器化 Android、多实例池、网页/客户端双控制面，全部在 G98 盒子上跑。早期把 Google Cuttlefish 移植到 RK3588 的 A17 轨已退役，相关代码仅作历史保留。

**目标形态**：[docs/VISION.md](docs/VISION.md)——本地边缘云手机平台，对标 VMOS Edge。能力矩阵、差距、里程碑都在那里。
**设计**：[docs/DESIGN.md](docs/DESIGN.md)（定稿 v1，含勘察结论与差异面）
**盒上手册**：[docs/BOX-RUNBOOK.md](docs/BOX-RUNBOOK.md)（§0 是 A13 现状，A17 内容已标注作废）

**现状**：A13 生产实例在跑（SDK 33 / userdebug），L4 虚拟外设编进镜像；实例池由 `mgr.sh` 托管；控制面两条——`console/`（8088，原生 L4 控制台）与 `container_api`（18182，VMOS Edge 客户端兼容面），投屏 + 触摸注入 + 生命周期 + L4 调参全部实测通过（TTFB 0.42s）。

**路线要点**：
- G98（首台 RK3588 宿主机）实测 vhost/KVM 齐备，不用重编内核
- 投屏走 `adb exec-out screenrecord` + JMuxer，**不用 scrcpy、不用 HDMI**；RK3588 硬件编码器在 redroid 上不出帧，已绕开
- 不在盒上编译 AOSP（15G 内存跑 soong bootstrap 必 OOM）；A13 镜像由 CI 多阶段构建，RK3588 专有件盒上追加
- 最大风险是 host 包与现有 NAS/redroid 网络共存，部署带快照与回滚

**目录**：
- `docs/VISION.md` 目标形态与 VMOS Edge 能力矩阵
- `docs/DESIGN.md` 设计与勘察；`docs/BOX-RUNBOOK.md` 盒上实测记录
- `console/` 控制面：`console.py`（8088 原生控制台 + L4 调参）、`container_api.py`（18182 VMOS Edge 兼容层）、`stream.html`（jmuxer 网页播放器）、`redroid-bridge.service`
- `scripts/` 盒上脚本：`box-preflight.sh` 只读体检、`fetch-images.sh` 拉官方镜像、`cvd-ho.sh` HO 容器起停（A17 遗留）、`cvd-instance.sh` 实例编排（A17 遗留）、`pack-hwc.sh` 收集 RK3588 直通件
- `instances/` 实例定义：`redroid-a13/` 是镜像（Dockerfile + Dockerfile.box）与 compose，HAL 编进镜像而非运行时挂载
- `patches/` 对 android-cuttlefish 的 RK3588 补丁集（A17 遗留，初期为空）
- `versions.env` 钉死的版本清单（上游 ref + 镜像 build id）
