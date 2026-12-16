#!/usr/bin/env bash
# deploy.sh -- self_reality_xray_deploy 幂等主部署脚本（Phase 3：全协议交互矩阵 + 反代伪装站 + Hysteria2 + 多用户 + 静态订阅 + 可选后量子）。
set -Eeuo pipefail

readonly HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config.sh
source "$HERE/config.sh"
# shellcheck source=lib/common.sh
source "$HERE/lib/common.sh"
# shellcheck source=lib/state.sh
source "$HERE/lib/state.sh"
# shellcheck source=lib/nodes.sh
source "$HERE/lib/nodes.sh"
# shellcheck source=lib/site.sh
source "$HERE/lib/site.sh"
# shellcheck source=lib/settings.sh
source "$HERE/lib/settings.sh"
# shellcheck source=lib/bootstrap.sh
source "$HERE/lib/bootstrap.sh"
# shellcheck source=lib/sni.sh
source "$HERE/lib/sni.sh"
# shellcheck source=lib/nginx.sh
source "$HERE/lib/nginx.sh"
# shellcheck source=lib/xray.sh
source "$HERE/lib/xray.sh"
# shellcheck source=lib/hy2.sh
source "$HERE/lib/hy2.sh"
# shellcheck source=lib/singbox.sh
source "$HERE/lib/singbox.sh"

parse_global_flags "$@"
((${#GLOBAL_ARGS[@]} == 0)) || die "未知参数：${GLOBAL_ARGS[*]}（deploy.sh 只接受 --yes / --ask）"

WORK_DIR="$(mktemp -d /tmp/self-reality-deploy.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

XRAY_ARCH=''
PUBLIC_IP=''
PUBLIC_IP6=''
XRAY_RESTART=0
HY2_RESTART=0
SINGBOX_RESTART=0

preflight() {
  section "部署前检查"
  XRAY_ARCH="${HOST_ARCH:-$(detect_xray_arch)}"
  log "将安装 linux-$XRAY_ARCH 架构代理核心 | 已选方案：$(format_protocol_summary) | 伪装站：${SITE_MODE}"

  local proc p
  for proc in $(listener_procs "$XRAY_PORT"); do
    [[ $proc == nginx || $proc == xray ]] \
      || die "公网 TCP 端口 $XRAY_PORT 已被 “$proc” 占用。请先停止该服务（或修改端口设置）后重试。"
  done
  for p in 80 "$NGINX_PORT"; do
    for proc in $(listener_procs "$p"); do
      [[ $proc == nginx ]] || die "TCP 端口 $p 已被 “$proc” 占用。请先停止该服务后重试。"
    done
  done
  if nodes_has_hy2 || nodes_has_standalone_tls_fallback || (( ENABLE_HY2 )); then
    for proc in $(listener_procs "$NGINX_INTERNAL_HTTP_PORT"); do
      [[ $proc == nginx ]] || die "内部回环 TCP 端口 $NGINX_INTERNAL_HTTP_PORT 已被 “$proc” 占用。"
    done
  fi
  if nodes_has_singbox_shared_443; then
    for proc in $(listener_procs "$NGINX_SB_BRIDGE_PORT"); do
      [[ $proc == nginx ]] || die "Nginx sing-box 内部桥接端口 $NGINX_SB_BRIDGE_PORT 已被 “$proc” 占用。"
    done
  fi
  if nodes_has_singbox_reality_self; then
    for proc in $(listener_procs "$NGINX_NOPP_PORT"); do
      [[ $proc == nginx ]] || die "Nginx 无 PP 伪装回落端口 $NGINX_NOPP_PORT 已被 “$proc” 占用。"
    done
  fi
  for p in $(list_expected_xray_ports) $(nodes_list_xray_standalone_ports); do
    for proc in $(listener_procs "$p"); do
      [[ $proc == xray ]] || die "TCP 端口 $p 已被 “$proc” 占用。请先停止该服务或更换节点端口后重试。"
    done
  done
  for p in $(nodes_list_singbox_loopback_ports) $(nodes_list_singbox_standalone_tcp_ports); do
    for proc in $(listener_procs "$p"); do
      [[ $proc == sing-box ]] || die "sing-box TCP 端口 $p 已被 “$proc” 占用。请先停止该服务或更换节点端口后重试。"
    done
  done

  PUBLIC_IP="$(public_ipv4)"
  PUBLIC_IP6="$(public_ipv6)"

  local dom resolved4 resolved6
  while IFS= read -r dom; do
    [[ -n $dom ]] || continue
    resolved4="$(public_dns_records "$dom" A)"
    resolved6="$(public_dns_records "$dom" AAAA)"
    if [[ -z $PUBLIC_IP ]]; then
      warn "无法确定本机公网 IPv4；分享链接将使用 $dom 作为节点地址。"
    elif [[ -n ${resolved4// /} && " $resolved4" != *" $PUBLIC_IP "* ]]; then
      warn "$dom 当前公网 A 记录解析到 ${resolved4% }，本机公网 IPv4 是 $PUBLIC_IP（若为 CDN 代理子域名可忽略，但签发证书前需确保 HTTP-01 可达）。"
    else
      log "公网 DNS $dom → IPv4 ${resolved4:-?}（本机公网 IPv4：$PUBLIC_IP）"
    fi
    if [[ -n ${resolved6// /} ]]; then
      if [[ -z $PUBLIC_IP6 ]]; then
        warn "$dom 存在公网 AAAA 记录（${resolved6% }），但本机无公网 IPv6！Let's Encrypt HTTP-01 优先走 IPv6，可能导致签发失败。"
      elif [[ " $resolved6" != *" $PUBLIC_IP6 "* ]]; then
        warn "$dom 的 AAAA 记录（${resolved6% }）与本机公网 IPv6（$PUBLIC_IP6）不一致。"
      else
        log "公网 DNS $dom → IPv6 ${resolved6% }（本机公网 IPv6：$PUBLIC_IP6）"
      fi
    fi
  done < <(list_local_cert_domains)
}

configure_journald_limit() {
  local tmp="$WORK_DIR/journald.conf"
  cat >"$tmp" <<'EOF'
# Managed by self_reality_xray_deploy -- 保留最近 3 天请求/运行日志并限制磁盘占用。
[Journal]
SystemMaxUse=50M
MaxRetentionSec=3day
EOF
  if same_content "$tmp" "$JOURNALD_CONF"; then
    ok "journald 日志上限配置已是最新（50M / 3 天）"
    return
  fi
  install -d -m 755 "$(dirname "$JOURNALD_CONF")"
  install -m 644 -o root -g root "$tmp" "$JOURNALD_CONF"
  systemctl reload-or-restart systemd-journald >/dev/null 2>&1 || true
  ok "已配置 journald 日志限额（上限 50M，保留 3 天）"
}

ensure_renewal() {
  local acme="$ACME_HOME/acme.sh"
  systemctl enable --now cron >/dev/null 2>&1 || die "无法启动 cron；acme.sh 需要它来续期证书"
  if ! crontab -l 2>/dev/null | grep -qE 'acme\.sh.*--cron'; then
    { crontab -l 2>/dev/null || true; echo "17 3 * * * \"$acme\" --cron --home \"$ACME_HOME\" >/dev/null"; } | crontab -
  fi
  log "续期：acme.sh 定时任务已就绪（续期后自动修复证书权限并重载 nginx / hysteria-server / xray / sing-box）"
}

materialize_pending_steal_realities() {
  if ((${#PENDING_STEAL_SNIS[@]} == 0)); then
    return 0
  fi
  section "写入交互选定的外部大站 REALITY 节点"
  local sni
  for sni in "${PENDING_STEAL_SNIS[@]}"; do
    if [[ $sni == "${LAST_SNI_RECOMMENDED,,}" ]]; then
      add_steal_reality_node "$sni" 1 || true
    else
      add_steal_reality_node "$sni" 0 || true
    fi
  done
}

install_cli_links() {
  chmod 755 "$HERE/srd.sh"
  ln -sfn "$HERE/srd.sh" "$CLI_BIN"
  ln -sfn "$HERE/srd.sh" "$CLI_ALIAS_BIN"
  ok "已安装全局日常运维命令：$CLI_BIN（别名 $CLI_ALIAS_BIN）"
}

main() {
  need_root
  install -d -m 700 "$LOG_DIR"
  inspect_environment
  ensure_bootstrap_deps
  migrate_legacy_state
  maybe_run_vps_optimize

  if (( INTERACTIVE )); then
    prompt_settings
  else
    validate_settings
    save_settings
  fi
  maybe_run_sni_test

  preflight
  snapshot_before_change deploy
  ensure_feature_deps
  configure_journald_limit
  install_site
  configure_nginx_http
  issue_cert
  ensure_renewal
  migrate_legacy_to_nodes
  if nodes_has_xray || ! nodes_has_singbox; then
    install_xray
  fi
  if nodes_has_singbox; then
    install_singbox
  fi
  ensure_credentials
  materialize_pending_steal_realities
  apply_proxy_stack
  save_settings
  apply_hy2_service
  apply_singbox_service
  install_cli_links
  ensure_firewall
  ok "部署完成 —— 开始多引擎、全协议、多 REALITY 与抗探测验证"
}

main
bash "$HERE/verify.sh"
