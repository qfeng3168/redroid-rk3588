# redroid-rk3588

RK3588 云手机双轨项目的适配仓库。本阶段内容：把 Google Cuttlefish 跑在 RK3588 上——RK3588 专用 host 包与启动配置，GitHub CI 构建，盒子只做运行时验证。

**目标形态**：[docs/VISION.md](docs/VISION.md)——本地边缘云手机平台，对标 VMOS Edge。能力矩阵、差距、里程碑都在那里。
**设计**：[docs/DESIGN.md](docs/DESIGN.md)（定稿 v1，含勘察结论与差异面）

**现状**：M0 设计定稿 + 仓库/CI 骨架；CV 轨已在盒上跑通 A17（35s 冷启动 / 2.68 GiB），redroid 轨 L4 虚拟外设已在生产实例上运行。

**路线要点**：
- G98（首台 RK3588 宿主机）实测 vhost/KVM 齐备，不用重编内核
- 基线软件渲染（guest SwiftShader）+ WebRTC；gfxstream+Mali 硬件渲染已定论不可行（M4）
- A17 交付形态 = **官方预构建镜像 + 校验**，不在盒上编译 AOSP（15G 内存跑 soong bootstrap 必 OOM）
- 最大风险是 host 包与现有 NAS/redroid 网络共存，部署带快照与回滚

**目录**：
- `docs/VISION.md` 目标形态与 VMOS Edge 能力矩阵
- `docs/DESIGN.md` 设计与勘察；`docs/BOX-RUNBOOK.md` 盒上实测记录
- `scripts/` 盒上脚本：`box-preflight.sh` 只读体检、`fetch-images.sh` 拉官方镜像、`cvd-ho.sh` HO 容器起停、`cvd-instance.sh` 实例编排、`pack-hwc.sh` 收集 RK3588 直通件
- `instances/` 实例定义：`redroid-a13/` 是镜像（Dockerfile + Dockerfile.box）与 compose，HAL 编进镜像而非运行时挂载
- `patches/` 对 android-cuttlefish 的 RK3588 补丁集（初期为空）
- `versions.env` 钉死的版本清单（上游 ref + 镜像 build id）
