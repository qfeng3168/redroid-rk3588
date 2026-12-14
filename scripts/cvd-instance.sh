#!/bin/bash
# cvd 实例生命周期管理（对标 VMOS Edge 的「多实例 + 性能可调 + 数据隔离」）。
#
# 模型：
#   $ROOT/images      官方 A17 产物（cvd-host_package.tar.gz + aosp_cf_arm64_only_phone-img-*.zip）
#   $ROOT/template    解包好的模板（只读基准，硬链接克隆用）
#   $ROOT/instances/<name>/work   每实例独立工作目录（cuttlefish_runtime 在这里）
#   $ROOT/instances/<name>/data   **数据持久化**：独立的 userdata.img（F2FS），
#                                 由 cvd 的 -data_image 指向，重启/升级镜像都不丢
#   $ROOT/instances/<name>/snapshots   数据快照（停机后 cp --reflink 出来的整盘副本）
#
# 硬链接克隆（cp -al）让每个实例看起来有完整一份镜像，实际不重复占盘（同文件系统内）。
# 实例数据必须在 $ROOT（/vol2 NVMe）；/vol1 是 SATA，放上去 I/O 直接掉档。
#
# 用法：
#   scripts/cvd-instance.sh template [--force]          解包镜像生成模板（幂等）
#   scripts/cvd-instance.sh create <name> [选项]         建实例
#   scripts/cvd-instance.sh start|stop|status <name>     起停与状态
#   scripts/cvd-instance.sh snapshot <name> [标签]       停机快照数据盘
#   scripts/cvd-instance.sh snapshots <name>             列出快照
#   scripts/cvd-instance.sh restore <name> <标签>        从快照恢复数据盘
#   scripts/cvd-instance.sh rm <name> [--keep-data]      删实例（默认连数据一起删）
#   scripts/cvd-instance.sh list                         列出所有实例
#
# create 选项（默认值即 runbook 实测的 2G/35s 优化 profile）：
#   --memory 2048     guest 内存 MB
#   --cpus 4          guest vCPU 数
#   --width 720 --height 1280   分辨率
#   --data-size 8192  数据盘大小 MB（首启时创建，之后不再变）
set -eu

ROOT=${CVD_ROOT:-/vol2/cuttlefish}
HO_NAME=${CVD_HO_NAME:-cvd-ho}
IMAGES=$ROOT/images
TEMPLATE=$ROOT/template
INST=$ROOT/instances

# 下面这些由 config.env 提供；先给空值，避免 shellcheck 与 set -u 的边界问题
NAME="" INDEX=0 MEMORY_MB=0 CPUS=0 WIDTH=0 HEIGHT=0 ADB_PORT=0 DATA_SIZE_MB=0

die() { echo "错误：$*" >&2; exit 1; }

need_ho() {
  docker ps --format '{{.Names}}' | grep -qx "$HO_NAME" \
    || die "HO 容器 $HO_NAME 没在跑，先执行 scripts/cvd-ho.sh up"
}

valid_name() {
  case "$1" in
    ""|*[!a-z0-9-]*) die "实例名只能用小写字母/数字/连字符：$1" ;;
  esac
  [ "${#1}" -le 31 ] || die "实例名过长（上限 31）"
}

cmd_template() {
  force=0
  [ "${1:-}" = "--force" ] && force=1
  [ -d "$IMAGES" ] || die "缺 $IMAGES，先在盒上跑 scripts/fetch-images.sh"
  if [ -d "$TEMPLATE/work/bin" ] && [ "$force" -eq 0 ]; then
    echo "模板已存在：$TEMPLATE（要重建加 --force）"
    return 0
  fi
  rm -rf "$TEMPLATE"
  mkdir -p "$TEMPLATE/work"
  echo "解包 host package ..."
  tar xzf "$IMAGES/cvd-host_package.tar.gz" -C "$TEMPLATE/work"
  echo "解包 guest 镜像 ..."
  unzip -q -o "$IMAGES"/aosp_cf_arm64_only_phone-img-*.zip -d "$TEMPLATE/work"
  echo "模板就绪：$TEMPLATE/work"
}

next_index() {
  i=1
  while [ -d "$INST/inst-$i" ] || [ -f "$INST/.idx-$i" ]; do
    i=$((i + 1))
  done
  echo "$i"
}

cmd_create() {
  name=${1:-}
  [ -n "$name" ] || die "用法：create <name> [--memory N] [--cpus N] [--width N] [--height N]"
  shift
  valid_name "$name"

  mem=2048; cpus=4; w=720; h=1280; dsize=8192
  while [ $# -gt 0 ]; do
    case "$1" in
      --memory) mem=$2; shift 2 ;;
      --cpus) cpus=$2; shift 2 ;;
      --width) w=$2; shift 2 ;;
      --height) h=$2; shift 2 ;;
      --data-size) dsize=$2; shift 2 ;;
      *) die "未知选项：$1" ;;
    esac
  done

  [ -d "$TEMPLATE/work/bin" ] || die "模板不存在，先跑：$0 template"
  [ -d "$INST/$name" ] && die "实例 $name 已存在"

  idx=$(next_index)
  mkdir -p "$INST/$name/data" "$INST/$name/snapshots"
  echo "克隆模板到实例（硬链接，不占额外空间）..."
  cp -al "$TEMPLATE/work" "$INST/$name/work"
  rm -rf "$INST/$name/work/cuttlefish_runtime"*

  cat > "$INST/$name/config.env" <<EOF
NAME=$name
INDEX=$idx
MEMORY_MB=$mem
CPUS=$cpus
WIDTH=$w
HEIGHT=$h
ADB_PORT=$((6520 + 2 * (idx - 1)))
DATA_SIZE_MB=$dsize
EOF
  : > "$INST/.idx-$idx"
  echo "实例 $name 已创建（index=$idx, ${mem}MB/${cpus}cpu/${w}x${h}, 数据盘 ${dsize}MB）"
  echo "数据盘首启时创建于 $INST/$name/data/userdata.img，之后重启/换镜像都不丢"
  echo "启动：$0 start $name"
}

load_cfg() {
  [ -f "$INST/$1/config.env" ] || die "实例 $1 不存在"
  # shellcheck disable=SC1090,SC1091
  . "$INST/$1/config.env"
}

cmd_start() {
  name=${1:-}; [ -n "$name" ] || die "用法：start <name>"
  load_cfg "$name"
  need_ho
  mkdir -p "$INST/$name/data"
  echo "启动 $name（index=$INDEX, adb=$ADB_PORT, ${MEMORY_MB}MB/${CPUS}cpu, 数据盘 ${DATA_SIZE_MB}MB）..."
  # -data_image 指向实例自己的 userdata.img：文件不存在时按 -blank_data_image_mb 创建，
  # 存在就复用 —— 这就是数据持久化的落点，重启、换 super 都不影响它。
  docker exec "$HO_NAME" sh -c "cd /cvd/instances/$name/work && HOME=/cvd/instances/$name/work \
    ./bin/launch_cvd -daemon -instance_num $INDEX \
    -report_anonymous_usage_stats=n -gpu_mode=guest_swiftshader \
    -memory_mb=$MEMORY_MB -cpus=$CPUS -x_res=$WIDTH -y_res=$HEIGHT -resume=false \
    -data_image=/cvd/instances/$name/data/userdata.img \
    -blank_data_image_mb=$DATA_SIZE_MB"
  echo "已下发。等 boot_completed（冷启动实测 ~35s）："
  echo "  docker exec $HO_NAME sh -c 'cd /cvd/instances/$name/work && HOME=\$PWD ./bin/adb -s localhost:$ADB_PORT shell getprop sys.boot_completed'"
}

cmd_snapshot() {
  name=${1:-}; [ -n "$name" ] || die "用法：snapshot <name> [标签]"
  tag=${2:-$(date +%Y%m%d-%H%M%S)}
  load_cfg "$name"
  src=$INST/$name/data/userdata.img
  [ -f "$src" ] || die "数据盘还不存在（实例没启动过？）：$src"
  # 必须停机再快照，否则拿到的是写到一半的镜像
  if docker ps --format '{{.Names}}' | grep -qx "$HO_NAME"; then
    docker exec "$HO_NAME" sh -c "cd /cvd/instances/$name/work && HOME=/cvd/instances/$name/work ./bin/stop_cvd" \
      >/dev/null 2>&1 || true
  fi
  mkdir -p "$INST/$name/snapshots"
  # reflink 在同一文件系统上是写时复制，几乎瞬时且不额外占盘；不支持时自动退化成整盘复制
  cp --reflink=auto "$src" "$INST/$name/snapshots/$tag.img"
  echo "快照完成：$INST/$name/snapshots/$tag.img（$(du -h "$INST/$name/snapshots/$tag.img" | cut -f1)）"
}

cmd_snapshots() {
  name=${1:-}; [ -n "$name" ] || die "用法：snapshots <name>"
  load_cfg "$name"
  find "$INST/$name/snapshots" -maxdepth 1 -name '*.img' -printf '%f\n' 2>/dev/null \
    | sed 's/\.img$//' | sort || echo "(没有快照)"
}

cmd_restore() {
  name=${1:-}; tag=${2:-}
  [ -n "$tag" ] || die "用法：restore <name> <标签>"
  load_cfg "$name"
  src=$INST/$name/snapshots/$tag.img
  [ -f "$src" ] || die "快照不存在：$src"
  if docker ps --format '{{.Names}}' | grep -qx "$HO_NAME"; then
    docker exec "$HO_NAME" sh -c "cd /cvd/instances/$name/work && HOME=/cvd/instances/$name/work ./bin/stop_cvd" \
      >/dev/null 2>&1 || true
  fi
  cp --reflink=auto "$src" "$INST/$name/data/userdata.img"
  echo "已从快照 $tag 恢复数据盘，执行 $0 start $name 启动"
}

cmd_stop() {
  name=${1:-}; [ -n "$name" ] || die "用法：stop <name>"
  load_cfg "$name"
  docker exec "$HO_NAME" sh -c "cd /cvd/instances/$name/work && HOME=/cvd/instances/$name/work ./bin/stop_cvd" \
    && echo "$name 已停止"
}

cmd_status() {
  name=${1:-}; [ -n "$name" ] || die "用法：status <name>"
  load_cfg "$name"
  bc=$(docker exec "$HO_NAME" sh -c "cd /cvd/instances/$name/work && HOME=/cvd/instances/$name/work \
    ./bin/adb -s localhost:$ADB_PORT shell getprop sys.boot_completed" 2>/dev/null | tr -d '\r' || true)
  echo "$name  adb=$ADB_PORT  boot_completed=${bc:-<未连上>}"
}

cmd_rm() {
  name=${1:-}; [ -n "$name" ] || die "用法：rm <name> [--keep-data]"
  keep=0
  [ "${2:-}" = "--keep-data" ] && keep=1
  load_cfg "$name"
  if docker ps --format '{{.Names}}' | grep -qx "$HO_NAME"; then
    docker exec "$HO_NAME" sh -c "cd /cvd/instances/$name/work && HOME=/cvd/instances/$name/work ./bin/stop_cvd" \
      >/dev/null 2>&1 || true
  fi
  rm -f "$INST/.idx-$INDEX"
  if [ "$keep" -eq 1 ]; then
    # 保留数据盘：把 data 挪到实例目录外面再删其余部分，避免误删用户数据
    keepdir=$INST/.orphan-data-$name-$(date +%Y%m%d-%H%M%S)
    mv "$INST/$name/data" "$keepdir"
    rm -rf "${INST:?}/$name"
    echo "实例 $name 已删除，数据盘保留在：$keepdir"
  else
    rm -rf "${INST:?}/$name"
    echo "实例 $name 已删除（含数据盘）"
  fi
}

cmd_list() {
  [ -d "$INST" ] || { echo "还没有实例（$INST 不存在）"; return 0; }
  printf '%-16s %-4s %-8s %-5s %-11s %-6s %-9s %s\n' NAME IDX MEM CPU RES ADB DATA SNAP
  for d in "$INST"/*/; do
    [ -f "$d/config.env" ] || continue
    (
      # shellcheck disable=SC1091
      . "$d/config.env"
      if [ -f "$d/data/userdata.img" ]; then
        data=$(du -h "$d/data/userdata.img" 2>/dev/null | cut -f1)
      else
        data="-"
      fi
      snap=$(find "$d/snapshots" -maxdepth 1 -name '*.img' 2>/dev/null | wc -l)
      printf '%-16s %-4s %-8s %-5s %-11s %-6s %-9s %s\n' \
        "$NAME" "$INDEX" "${MEMORY_MB}MB" "$CPUS" "${WIDTH}x${HEIGHT}" "$ADB_PORT" "$data" "$snap"
    )
  done
}

case "${1:-}" in
  template) shift; cmd_template "${1:-}" ;;
  create) shift; cmd_create "$@" ;;
  start) shift; cmd_start "${1:-}" ;;
  stop) shift; cmd_stop "${1:-}" ;;
  status) shift; cmd_status "${1:-}" ;;
  snapshot) shift; cmd_snapshot "$@" ;;
  snapshots) shift; cmd_snapshots "${1:-}" ;;
  restore) shift; cmd_restore "$@" ;;
  rm) shift; cmd_rm "$@" ;;
  list) cmd_list ;;
  *) sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
