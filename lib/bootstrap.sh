#!/usr/bin/env bash
# lib/bootstrap.sh -- Stage 0 入口环境自检、两级依赖自动补齐，以及第 1 步 vps_optimize 联动。
# 依赖：config.sh, lib/common.sh

BBR_ACTIVE=0
NTP_ACTIVE=0
GITHUB_REACHABLE=0
HOST_MEM_MB=0
HOST_DISK_AVAIL_MB=0
HOST_VIRT='none'
HOST_OS_PRETTY='Unknown Linux'
HOST_OS_ID='unknown'
HOST_ARCH=''

detect_xray_arch() {
  case "$(uname -m)" in
    x86_64 | amd64) echo 64 ;;
    aarch64 | arm64) echo arm64-v8a ;;
    armv7l) echo arm32-v7a ;;
    armv6l) echo arm32-v6 ;;
    i686 | i386) echo 32 ;;
    riscv64) echo riscv64 ;;
    s390x) echo s390x ;;
    loongarch64) echo loong64 ;;
    *) die "不支持的 CPU 架构：$(uname -m)" ;;
  esac
}

# Stage 0.1：入口基础环境探测（不依赖外网，不修改系统）
inspect_environment() {
  section "环境自检（Stage 0）"
  need_root
  [[ -d /run/systemd/system ]] || die "需要 systemd（nginx、xray 和 cron 均以 systemd 服务管理）"
  command -v apt-get >/dev/null 2>&1 || die "当前版本仅支持基于 apt 的 Debian / Ubuntu 系统"

  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    HOST_OS_ID="${ID:-unknown}"
    HOST_OS_PRETTY="${PRETTY_NAME:-Linux}"
  fi
  if [[ $HOST_OS_ID != debian && $HOST_OS_ID != ubuntu ]]; then
    warn "本工程针对 Debian / Ubuntu 设计，检测到 “$HOST_OS_PRETTY”，将继续尝试执行。"
  fi

  HOST_ARCH="$(detect_xray_arch)"

  if command -v systemd-detect-virt >/dev/null 2>&1; then
    HOST_VIRT="$(systemd-detect-virt 2>/dev/null || echo none)"
  fi

  if [[ -r /proc/meminfo ]]; then
    local mem_kb
    mem_kb="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)"
    HOST_MEM_MB=$((mem_kb / 1024))
  fi

  HOST_DISK_AVAIL_MB="$(df -Pm / 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)"

  local cc qdisc
  cc="$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo unknown)"
  qdisc="$(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo unknown)"
  if [[ $cc == bbr ]]; then BBR_ACTIVE=1; else BBR_ACTIVE=0; fi

  NTP_ACTIVE=0
  if command -v timedatectl >/dev/null 2>&1 && timedatectl show -p NTPSynchronized --value 2>/dev/null | grep -qx yes; then
    NTP_ACTIVE=1
  elif systemctl is-active --quiet chrony 2>/dev/null || systemctl is-active --quiet chronyd 2>/dev/null || systemctl is-active --quiet systemd-timesyncd 2>/dev/null; then
    NTP_ACTIVE=1
  fi

  log "系统：$HOST_OS_PRETTY | 内核：$(uname -r) | 架构：$(uname -m) (Xray: linux-$HOST_ARCH)"
  log "资源：内存 ${HOST_MEM_MB} MiB | 根分区可用 ${HOST_DISK_AVAIL_MB} MiB | 虚拟化：$HOST_VIRT"
  log "网络：拥塞控制 $cc / 队列 $qdisc | 时钟同步：$( (( NTP_ACTIVE )) && echo '已同步' || echo '未启用（后续将自动补装 chrony）' )"

  if (( HOST_DISK_AVAIL_MB > 0 && HOST_DISK_AVAIL_MB < 500 )); then
    warn "根分区可用空间仅 ${HOST_DISK_AVAIL_MB} MiB（建议 >= 500 MiB），请留意磁盘空间。"
  fi
  if [[ $HOST_VIRT == openvz || $HOST_VIRT == lxc-libvirt ]]; then
    warn "检测到容器虚拟化（$HOST_VIRT），部分内核参数（如 BBR）可能受宿主机限制。"
  fi
}

# 检查单个命令或 dpkg 包是否缺失
_missing_apt_packages() { # _missing_apt_packages <pkg...>
  local pkg missing=()
  for pkg in "$@"; do
    if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed'; then
      missing+=("$pkg")
    fi
  done
  if ((${#missing[@]} > 0)); then
    printf '%s\n' "${missing[@]}"
  fi
}

# Stage 0.2：入口最小引导依赖检查与自动补齐（保证后续 vps_optimize / sni_tls_test / 证书与部署可运行）
ensure_bootstrap_deps() {
  local -a missing=()
  mapfile -t missing < <(_missing_apt_packages "${BOOTSTRAP_PACKAGES[@]}")

  if ((${#missing[@]} == 0)); then
    ok "基础引导依赖已完备（${BOOTSTRAP_PACKAGES[*]}）"
  else
    log "检测到缺失基础依赖：${missing[*]} —— 正在自动安装"
    export DEBIAN_FRONTEND=noninteractive
    mkdir -p "$LOG_DIR"
    apt-get update -qq >>"$LOG_DIR/apt-bootstrap.log" 2>&1 || die "apt-get update 失败，详见 $LOG_DIR/apt-bootstrap.log"
    apt-get install -y -qq --no-install-recommends "${missing[@]}" >>"$LOG_DIR/apt-bootstrap.log" 2>&1 || {
      tail -n 30 "$LOG_DIR/apt-bootstrap.log" >&2
      die "基础依赖安装失败（${missing[*]}）"
    }
    ok "基础引导依赖安装完成（${missing[*]}）"
  fi

  # 检测 GitHub 连通性（vps_optimize / SNI-TLS-test / Xray 下载均依赖）
  if curl -fsS -I --connect-timeout 6 --max-time 12 https://raw.githubusercontent.com >/dev/null 2>&1; then
    GITHUB_REACHABLE=1
    ok "GitHub 连通性正常"
  else
    GITHUB_REACHABLE=0
    warn "无法直连 raw.githubusercontent.com，后续在线拉取 vps_optimize / SNI 优选或最新版 Xray 可能受影响。"
  fi
}

# Stage 3：功能组件依赖按需补齐（nginx / cron / qrencode / 缺失 NTP 时的 chrony）
ensure_feature_deps() {
  local -a want=("${FEATURE_PACKAGES[@]}")
  if (( ! NTP_ACTIVE )); then
    want+=(chrony)
  fi

  local -a missing=()
  mapfile -t missing < <(_missing_apt_packages "${want[@]}")
  if ((${#missing[@]} == 0)); then
    ok "运行组件依赖已完备（${want[*]}）"
  else
    log "正在安装运行组件：${missing[*]}"
    export DEBIAN_FRONTEND=noninteractive
    mkdir -p "$LOG_DIR"
    apt-get update -qq >>"$LOG_DIR/apt-install.log" 2>&1 || die "apt-get update 失败"
    apt-get install -y -qq --no-install-recommends "${missing[@]}" >>"$LOG_DIR/apt-install.log" 2>&1 || {
      tail -n 30 "$LOG_DIR/apt-install.log" >&2
      die "运行组件安装失败（${missing[*]}）"
    }
    ok "运行组件安装完成（${missing[*]}）"
  fi

  if (( ! NTP_ACTIVE )) && systemctl list-unit-files chrony.service >/dev/null 2>&1; then
    systemctl enable --now chrony >/dev/null 2>&1 || true
    NTP_ACTIVE=1
    ok "已启用 chrony 时钟同步（保障 REALITY 校验时间精度）"
  fi
}

# 执行 jamesszg/vps_optimize GitHub 单命令流
run_vps_optimize() { # run_vps_optimize [额外参数，如 --network-only]
  local tmp_script="$WORK_DIR/vps_optimize.sh"
  log "正在从 GitHub 拉取 vps_optimize.sh：$VPS_OPTIMIZE_URL"
  curl -fsSL --connect-timeout 15 --max-time 60 "$VPS_OPTIMIZE_URL" -o "$tmp_script" \
    || { warn "下载 vps_optimize.sh 失败，请检查网络连接。"; return 1; }
  chmod +x "$tmp_script"

  local rc=0
  if [[ ${EUID:-$(id -u)} -ne 0 ]] && command -v sudo >/dev/null 2>&1; then
    sudo "$tmp_script" "$@" || rc=$?
  else
    "$tmp_script" "$@" || rc=$?
  fi
  rm -f "$tmp_script"
  # 兜底恢复终端回显，防止外部脚本异常中止后后续交互输入不可见
  if [[ -t 1 && -r /dev/tty ]]; then
    stty echo </dev/tty 2>/dev/null || true
  fi

  # 刷新 BBR 状态，并提醒 SSH 端口变更注意事项
  local cc qdisc
  cc="$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo unknown)"
  qdisc="$(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo unknown)"
  [[ $cc == bbr ]] && BBR_ACTIVE=1 || BBR_ACTIVE=0
  if (( rc == 0 )); then
    ok "vps_optimize 执行完成（当前网络：$cc / $qdisc）"
    log "提示：若刚才修改了 SSH 端口或防火墙策略，请保持当前终端不要断开，并确认新端口可用。"
  else
    warn "vps_optimize 退出码为 $rc"
  fi
  return "$rc"
}

# Stage 1：部署第一件事 —— 主动询问是否执行 vps_optimize 一键优化
maybe_run_vps_optimize() {
  case "${RUN_VPS_OPTIMIZE:-ask}" in
    0 | no | false | skip)
      log "已按设置跳过 vps_optimize（RUN_VPS_OPTIMIZE=$RUN_VPS_OPTIMIZE）"
      return 0
      ;;
    network | network-only)
      section "VPS 网络优化（vps_optimize --network-only）"
      run_vps_optimize --network-only || warn "vps_optimize --network-only 未完全成功，将继续主部署流程。"
      return 0
      ;;
    1 | yes | true)
      section "VPS 一键初始化与优化（vps_optimize）"
      run_vps_optimize || warn "vps_optimize 返回非零状态，将继续主部署流程。"
      return 0
      ;;
  esac

  # 仅在真实交互终端（存在 /dev/tty）中触发 vps_optimize 交互，兼容 `curl ... | bash`
  if (( ! INTERACTIVE )) || [[ ! -t 1 ]] || ! sh -c ': </dev/tty' 2>/dev/null; then
    if (( ! BBR_ACTIVE )); then
      warn "检测到本机未开启 BBR；如需自动优化，可在部署时加 RUN_VPS_OPTIMIZE=network 或运行 srd optimize。"
    fi
    return 0
  fi

  section "步骤 1：VPS 一键初始化与网络优化（vps_optimize）"
  local prompt default_ans
  if (( BBR_ACTIVE )); then
    log "当前系统已启用 BBR；如需配置 root 密码 / SSH / 防火墙或重跑 High-BDP 调优，可执行 vps_optimize。"
    prompt="是否执行 vps_optimize 一键优化（来自 GitHub jamesszg/vps_optimize）？[y/N] "
    default_ans=n
  else
    log "检测到当前系统尚未启用 BBR，强烈建议先运行 vps_optimize 完成基础初始化与网络加速。"
    prompt="是否先执行 vps_optimize 一键优化（来自 GitHub jamesszg/vps_optimize）？[Y/n] "
    default_ans=y
  fi

  if ask_yn "$prompt" "$default_ans"; then
    if ! run_vps_optimize; then
      ask_yn "vps_optimize 未完全成功，是否继续后续代理部署？[Y/n] " y || die "用户取消部署"
    fi
  else
    log "已跳过 vps_optimize（日后随时可运行 “$CLI_NAME optimize” 单独执行）"
  fi
}
