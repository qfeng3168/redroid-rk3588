# syntax=docker/dockerfile:1
# redroid A13 + L4 虚拟外设 —— 官方形态：HAL 编进镜像的 /vendor，不做运行时 bind mount。
#
# 为什么改（2026-12-14 决策）：
#   bind mount 只是把文件"贴"在 /vendor 上，镜像本身不知道它们存在——recreate 靠 compose
#   撑着、镜像分发出去不带这些 HAL、回滚和 OTA 都不成立。写进镜像层后 /vendor 的内容
#   就是镜像的一部分，docker pull 一次到位。
#
# 本文件只装**与机型无关**的 L4 HAL（4 个 AIDL/HIDL 服务），产物来自 GHCR 上的
# redroid-l4-* 制品镜像，纯 COPY 无 RUN，arm64 构建不需要 QEMU 模拟。
# RK3588 相关的 HWC / HDMI 音频 / build.prop 在 Dockerfile.box 里追加（见同目录）。
#
# SELinux：该镜像实测 getenforce = Disabled，不存在上下文标签问题。
# 若将来切 enforcing，必须同步 file_contexts 与 sepolicy —— 见 docs/VISION.md 的待办。
#
# 构建：
#   docker buildx build --platform linux/arm64 -t redroid-a13:l4 .

ARG REGISTRY=ghcr.io/qfeng3168
ARG BASE=kingfalse/redroid-rk3588:lineage-20

FROM ${REGISTRY}/redroid-l4-sensors:latest AS l4-sensors
FROM ${REGISTRY}/redroid-l4-gnss:latest AS l4-gnss
FROM ${REGISTRY}/redroid-l4-camera:latest AS l4-camera
FROM ${REGISTRY}/redroid-l4-modem:latest AS l4-modem

FROM ${BASE}

# ---- L4-M1 虚拟传感器：AIDL ISensors，开机由 init 拉起 ----
COPY --from=l4-sensors --chown=0:2000 /android.hardware.sensors-service.redroid      /vendor/bin/hw/
COPY --from=l4-sensors --chown=0:2000 /android.hardware.sensors-service.redroid.rc   /vendor/etc/init/
COPY --from=l4-sensors --chown=0:2000 /android.hardware.sensors-service.redroid.xml  /vendor/etc/vintf/manifest/

# ---- L4-M2 虚拟 modem：AT 模拟器守护进程，监听 127.0.0.1:8901 ----
COPY --from=l4-modem --chown=0:2000 /l4-modemd                            /vendor/bin/hw/
COPY --from=l4-modem --chown=0:2000 /l4-modemd.rc                         /vendor/etc/init/
COPY --from=l4-modem --chown=0:2000 /android.hardware.radio@1.1.xml       /vendor/etc/vintf/manifest/

# ---- L4-M3 虚拟 GNSS：AIDL IGnss，fix/SV/NMEA 可注入 ----
COPY --from=l4-gnss --chown=0:2000 /android.hardware.gnss-service.redroid-l4      /vendor/bin/hw/
COPY --from=l4-gnss --chown=0:2000 /android.hardware.gnss-service.redroid-l4.rc   /vendor/etc/init/
COPY --from=l4-gnss --chown=0:2000 /android.hardware.gnss.xml                     /vendor/etc/vintf/manifest/

# ---- L4-M4 虚拟相机：AIDL ICameraProvider，合成帧 + JPEG ----
COPY --from=l4-camera --chown=0:2000 /android.hardware.camera.provider-service.redroid-l4     /vendor/bin/hw/
COPY --from=l4-camera --chown=0:2000 /android.hardware.camera.provider-service.redroid-l4.rc  /vendor/etc/init/
COPY --from=l4-camera --chown=0:2000 /android.hardware.camera.provider.xml                    /vendor/etc/vintf/manifest/
