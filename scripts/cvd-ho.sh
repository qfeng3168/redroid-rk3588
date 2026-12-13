#!/bin/bash
# HO（host orchestrator）容器生命周期 —— 盒上唯一需要常驻的容器。
#
# 生死线（2026-10-27 实测）：--ulimit nofile 默认软限额 1024 会让 crosvm 在 virtio_blk
# 建 async tube 时 EMFILE panic，表现为实例假死、kernel.log 停在 U-Boot。
# 所以 nofile=524288 不是调优项，缺了就是坏。
#
# 用法：
#   scripts/cvd-ho.sh up      启动（幂等，已存在则 start）
#   scripts/cvd-ho.sh down    停止并删除容器（不动实例数据）
#   scripts/cvd-ho.sh status  容器状态 + HO 就绪探测
#   scripts/cvd-ho.sh logs    跟随日志
set -eu

ROOT=${CVD_ROOT:-/vol2/cuttlefish}
IMAGE=${CVD_HO_IMAGE:-cuttlefish-orchestration:rk3588}
NAME=${CVD_HO_NAME:-cvd-ho}
HO_URL=${CVD_HO_URL:-http://127.0.0.1:2080/}

usage() {
  sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-1}"
}

ho_ready() {
  [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "$HO_URL" || true)" = "200" ]
}

cmd_up() {
  mkdir -p "$ROOT/work" "$ROOT/instances"
  if docker ps -a --format '{{.Names}}' | grep -qx "$NAME"; then
    echo "容器 $NAME 已存在，启动它"
    docker start "$NAME" >/dev/null
  else
    echo "创建容器 $NAME（镜像 $IMAGE）"
    docker run -d --name "$NAME" --privileged \
      --ulimit nofile=524288:524288 \
      -v "$ROOT:/cvd" \
      -p 127.0.0.1:2080:2080 -p 127.0.0.1:2443:2443 \
      -p 127.0.0.1:1080:1080 -p 127.0.0.1:1443:1443 \
      --restart unless-stopped \
      "$IMAGE" >/dev/null
  fi

  # HO 就绪判据：curl 2080 返回 200，正常约 20s 内
  i=0
  while [ "$i" -lt 30 ]; do
    if ho_ready; then
      echo "HO 就绪：$HO_URL"
      return 0
    fi
    i=$((i + 1))
    sleep 1
  done
  echo "HO 30s 内未就绪，看日志：docker logs --tail 50 $NAME" >&2
  return 1
}

cmd_down() {
  if docker ps -a --format '{{.Names}}' | grep -qx "$NAME"; then
    docker rm -f "$NAME" >/dev/null
    echo "容器 $NAME 已删除（实例数据保留在 $ROOT/instances）"
  else
    echo "容器 $NAME 不存在"
  fi
}

cmd_status() {
  if docker ps -a --format '{{.Names}}' | grep -qx "$NAME"; then
    docker ps -a --filter "name=^${NAME}$" \
      --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
    if ho_ready; then
      echo "HO 探测：200 OK"
    else
      echo "HO 探测：不可达（$HO_URL）"
    fi
  else
    echo "容器 $NAME 不存在"
    return 1
  fi
}

case "${1:-}" in
  up) cmd_up ;;
  down) cmd_down ;;
  status) cmd_status ;;
  logs) docker logs -f --tail 100 "$NAME" ;;
  -h|--help|"") usage 0 ;;
  *) echo "未知子命令：$1" >&2; usage 1 ;;
esac
