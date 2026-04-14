#!/usr/bin/env bash
set -euo pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN_DIR="$BASE_DIR/.force-downgrade"
LOG_DIR="$BASE_DIR/logs"
TFTP_DIR="$BASE_DIR/tftp"
DNSMASQ_CONF="$RUN_DIR/dnsmasq-force.conf"
DNSMASQ_PID="$RUN_DIR/dnsmasq-force.pid"
DNSMASQ_LOG="$LOG_DIR/dnsmasq-force.log"
IFACE="${IFACE:-}"
SERVER_IP="${SERVER_IP:-192.168.31.100}"
SERVER_PREFIX="${SERVER_PREFIX:-24}"
FW_87="$BASE_DIR/miwifi_rd15_firmware_0321a_1.0.87.bin"
FW_FINAL="${FW_FINAL:-$BASE_DIR/miwifi_rd15_firmware_89297_1.0.81.bin}"
TTY_IN="${TTY_IN:-/dev/tty}"
P1_DELAY="${P1_DELAY:-8}"
P2_DELAY="${P2_DELAY:-1}"
ADDED_SERVER_IP=0

msg() {
  printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"
}

tty_read_enter() {
  local prompt="$1"
  local line=""

  [[ -r "$TTY_IN" ]] || die "$TTY_IN 不可用，无法读取交互输入"
  stty sane < "$TTY_IN" 2>/dev/null || true
  printf '%s\n' "$prompt" > "$TTY_IN"
  printf '%s\n' '按 Enter 继续，按 Ctrl+C 终止。' > "$TTY_IN"

  while true; do
    if IFS= read -r -t 1 line < "$TTY_IN"; then
      return 0
    fi
  done
}

die() {
  msg "错误: $*" >&2
  exit 1
}

cleanup_guided() {
  stop_dnsmasq || true
  remove_server_ip_from_iface || true
}

on_interrupt() {
  msg "检测到用户中断（Ctrl+C），正在停止 dnsmasq 并退出。"
  exit 130
}

require_file() {
  [[ -f "$1" ]] || die "缺少固件文件: $1"
}

require_positive_int() {
  [[ "$1" =~ ^[1-9][0-9]*$ ]] || die "需要正整数，实际值为: $1"
}

require_non_empty() {
  local value="$1"
  local message="$2"

  [[ -n "$value" ]] || die "$message"
}

ensure_server_ip_on_iface() {
  local cidr="${SERVER_IP}/${SERVER_PREFIX}"

  if ip -o -4 addr show dev "$IFACE" | awk '{print $4}' | grep -Fxq "$cidr"; then
    return 0
  fi

  msg "为恢复模式临时向 $IFACE 添加地址 $cidr。"
  sudo ip link set dev "$IFACE" up
  sudo ip addr add "$cidr" dev "$IFACE"
  ADDED_SERVER_IP=1
}

remove_server_ip_from_iface() {
  local cidr="${SERVER_IP}/${SERVER_PREFIX}"

  if (( ADDED_SERVER_IP == 1 )); then
    msg "从 $IFACE 移除临时恢复地址 $cidr。"
    sudo ip addr del "$cidr" dev "$IFACE" 2>/dev/null || true
    ADDED_SERVER_IP=0
  fi
}

prepare_dirs() {
  mkdir -p "$RUN_DIR" "$LOG_DIR" "$TFTP_DIR"
}

stage_firmware() {
  local fw="$1"
  local boot_name
  boot_name="$(basename "$fw")"

  rm -f "$TFTP_DIR/miwifi.bin" "$TFTP_DIR/$boot_name"
  ln "$fw" "$TFTP_DIR/miwifi.bin"
  ln "$fw" "$TFTP_DIR/$boot_name"
}

write_dnsmasq_conf() {
  local fw="$1"
  local boot_name size blocks

  boot_name="$(basename "$fw")"
  size="$(stat -c '%s' "$fw")"
  blocks="$(( (size + 511) / 512 ))"

  cat >"$DNSMASQ_CONF" <<EOF
port=0
interface=$IFACE
bind-interfaces
except-interface=lo
listen-address=$SERVER_IP
user=root
group=root
bootp-dynamic
dhcp-range=192.168.31.2,192.168.31.254,255.255.255.0,1h
dhcp-authoritative
dhcp-option-force=1,255.255.255.0
dhcp-option-force=3,$SERVER_IP
dhcp-option-force=6,$SERVER_IP
dhcp-option-force=51,3600
dhcp-option-force=58,1800
dhcp-option-force=59,3150
dhcp-option-force=13,$blocks
dhcp-option-force=66,$SERVER_IP
dhcp-boot=$boot_name,,$SERVER_IP
enable-tftp
tftp-root=$TFTP_DIR
tftp-secure
log-dhcp
log-facility=$DNSMASQ_LOG
EOF
}

stop_dnsmasq() {
  local pids=()
  local pid

  if [[ -s "$DNSMASQ_PID" ]]; then
    pids+=("$(cat "$DNSMASQ_PID")")
  fi

  while read -r pid; do
    [[ -n "$pid" ]] && pids+=("$pid")
  done < <(pgrep -f "dnsmasq.*$BASE_DIR" || true)

  for pid in "${pids[@]}"; do
    sudo kill "$pid" 2>/dev/null || true
  done

  rm -f "$DNSMASQ_PID"
}

start_dnsmasq() {
  : >"$DNSMASQ_LOG"
  ensure_server_ip_on_iface
  stop_dnsmasq
  sudo dnsmasq --keep-in-foreground --conf-file="$DNSMASQ_CONF" --pid-file="$DNSMASQ_PID" >>"$DNSMASQ_LOG" 2>&1 </dev/null &
  disown || true

  for _ in $(seq 1 20); do
    if [[ -s "$DNSMASQ_PID" ]]; then
      return 0
    fi
    sleep 0.25
  done

  die "dnsmasq 启动失败"
}

restart_dnsmasq_for_firmware() {
  local fw="$1"

  require_file "$fw"
  prepare_dirs
  stage_firmware "$fw"
  write_dnsmasq_conf "$fw"
  start_dnsmasq
}

wait_for_tftp_sent() {
  local boot_name="$1"
  local timeout_s="${2:-180}"
  local elapsed=0
  local pattern="dnsmasq-tftp.* sent .*${boot_name} to "
  local match=""

  msg "等待 $boot_name 的 TFTP 发送记录，最长 ${timeout_s}s"
  while (( elapsed < timeout_s )); do
    match="$(grep -E "$pattern" "$DNSMASQ_LOG" | tail -n 1 || true)"
    if [[ -n "$match" ]]; then
      return 0
    fi

    sleep 1
    elapsed=$((elapsed + 1))
  done

  die "等待 $boot_name 的 TFTP 发送记录超时"
}

countdown_to_cut() {
  local seconds="$1"

  msg "TFTP 传输已完成，将在 ${seconds}s 后进入断电窗口。"
  for i in $(seq "$seconds" -1 1); do
    printf '\a' >&2 || true
    msg "$i 秒后断电"
    sleep 1
  done
  printf '\a\a\a' >&2 || true
  msg "现在断电。"
}

prompt_phase_start() {
  local label="$1"
  cat <<EOF

$label
1. 路由器断电。
2. 按住 Reset。
3. 通电开机。
4. 持续按住 Reset 15 秒后松开。
EOF
  tty_read_enter "现在按 Enter，然后立刻执行上面的步骤..."
}

run_phase_1() {
  restart_dnsmasq_for_firmware "$FW_87"
  prompt_phase_start "阶段 1 / 破坏 rootfs2 / 提供 1.0.87"
  wait_for_tftp_sent "$(basename "$FW_87")"
  countdown_to_cut "$P1_DELAY"
  tty_read_enter "路由器断电后按 Enter 继续..."
  sleep 10
}

run_phase_2() {
  restart_dnsmasq_for_firmware "$FW_87"
  prompt_phase_start "阶段 2 / 破坏 rootfs1 / 提供 1.0.87"
  wait_for_tftp_sent "$(basename "$FW_87")"
  countdown_to_cut "$P2_DELAY"
  tty_read_enter "路由器断电后按 Enter 继续..."
  sleep 10
}

run_phase_3() {
  restart_dnsmasq_for_firmware "$FW_FINAL"
  prompt_phase_start "阶段 3 / 最终恢复 / 提供 $(basename "$FW_FINAL")"
  wait_for_tftp_sent "$(basename "$FW_FINAL")"
  msg "最终固件已发送。"
  msg "如果路由器开始蓝灯闪烁，则表示降级完成。"
  msg "请给路由器断电重启，然后打开后台进行验证。"
  msg "阶段 3 已结束，脚本将直接退出。"
}

normalize_target_phase() {
  local target="${1:-all}"

  case "$target" in
    ""|all)
      printf '%s\n' "all"
      ;;
    1|phase1|p1)
      printf '%s\n' "1"
      ;;
    2|phase2|p2)
      printf '%s\n' "2"
      ;;
    3|phase3|p3)
      printf '%s\n' "3"
      ;;
    *)
      die "无效的目标阶段: $target"
      ;;
  esac
}

run_guided() {
  local target="${1:-all}"

  trap cleanup_guided EXIT
  trap on_interrupt INT TERM

  require_positive_int "$P1_DELAY"
  require_positive_int "$P2_DELAY"
  require_positive_int "$SERVER_PREFIX"
  require_non_empty "$IFACE" "请通过环境变量 IFACE 指定用于恢复模式的本机网卡，例如 IFACE=enp1s0"
  target="$(normalize_target_phase "$target")"
  stop_dnsmasq

  case "$target" in
    all)
      run_phase_1
      run_phase_2
      run_phase_3
      ;;
    1)
      run_phase_1
      ;;
    2)
      run_phase_2
      ;;
    3)
      run_phase_3
      ;;
  esac
}

usage() {
  cat <<EOF
用法:
  $(basename "$0") [all|1|2|3]

参数:
  不传参数时默认执行全部阶段。
  也可以传 1、2、3，只执行指定阶段。

环境变量:
  IFACE         用于恢复模式的本机网卡，例如 enp1s0。必填。
  P1_DELAY      阶段 1 的 TFTP 完成后等待多少秒再断电。默认: 8
  P2_DELAY      阶段 2 的 TFTP 完成后等待多少秒再断电。默认: 1
  SERVER_IP     恢复模式 dnsmasq 使用的本机地址。默认: 192.168.31.100
  SERVER_PREFIX SERVER_IP 的前缀长度。默认: 24
EOF
}

main() {
  local arg="${1:-all}"

  case "$arg" in
    ""|all|1|2|3|phase1|phase2|phase3|p1|p2|p3)
      run_guided "$arg"
      ;;
    -h|--help|help)
      usage
      ;;
    *)
      usage
      exit 1
      ;;
  esac
}

main "$@"
