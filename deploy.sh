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

parse_global_flags "$@"
((${#GLOBAL_ARGS[@]} == 0)) || die "未知参数：${GLOBAL_ARGS[*]}（deploy.sh 只接受 --yes / --ask）"

WORK_DIR="$(mktemp -d /tmp/self-reality-deploy.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

XRAY_ARCH=''
PUBLIC_IP=''
PUBLIC_IP6=''
XRAY_RESTART=0
HY2_RESTART=0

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
  if nodes_has_hy2 || (( ENABLE_HY2 )); then
    for proc in $(listener_procs "$NGINX_INTERNAL_HTTP_PORT"); do
      [[ $proc == nginx ]] || die "内部回环 TCP 端口 $NGINX_INTERNAL_HTTP_PORT 已被 “$proc” 占用。"
    done
  fi
  for p in $(list_expected_xray_ports); do
    for proc in $(listener_procs "$p"); do
      [[ $proc == xray ]] || die "回环 TCP 端口 $p 已被 “$proc” 占用。请先停止该服务后重试。"
    done
  done

  PUBLIC_IP="$(public_ipv4)"
  PUBLIC_IP6="$(public_ipv6)"

  local dom resolved4 resolved6
  for dom in "$DOMAIN" ${CDN_DOMAIN:+"$CDN_DOMAIN"}; do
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
  done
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

ensure_acme() {
  local acme="$ACME_HOME/acme.sh"
  if [[ -x $acme ]]; then
    ok "acme.sh 已安装（$ACME_HOME）"
    return
  fi
  log "安装 acme.sh"
  install -d "$WORK_DIR/acme-src"
  local url
  for url in https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh \
    https://cdn.jsdelivr.net/gh/acmesh-official/acme.sh@master/acme.sh; do
    if curl -fsSL --connect-timeout 15 --max-time 120 -o "$WORK_DIR/acme-src/acme.sh" "$url"; then break; fi
    rm -f "$WORK_DIR/acme-src/acme.sh"
  done
  [[ $(wc -c <"$WORK_DIR/acme-src/acme.sh" 2>/dev/null || echo 0) -gt 100000 ]] || die "无法下载 acme.sh"
  head -n 1 "$WORK_DIR/acme-src/acme.sh" | grep -qE '^#!.*sh$' || die "下载的 acme.sh 不像 shell 脚本"
  run_logged "$LOG_DIR/acme-install.log" sh -c 'cd "$1" && exec sh ./acme.sh --install --home "$2" --no-profile' \
    _ "$WORK_DIR/acme-src" "$ACME_HOME" || die "acme.sh 安装失败"
  ok "acme.sh 已安装（$ACME_HOME），并添加了续期定时任务"
  run_logged "$LOG_DIR/acme-install.log" "$acme" --home "$ACME_HOME" --set-default-ca --server "$ACME_CA" \
    || die "无法把 $ACME_CA 设为 acme.sh 的默认 CA"
}

# 检查已安装证书是否覆盖所有目标域名（主域名 + 可选 CDN 子域名）
cert_covers_all_domains() {
  cert_files_valid || return 1
  if [[ -n ${CDN_DOMAIN:-} ]]; then
    local san
    san="$(openssl x509 -noout -ext subjectAltName -in "$CERT_FULLCHAIN" 2>/dev/null)" || return 1
    grep -qiE "(^|[ ,])DNS:${CDN_DOMAIN//./\\.}([,[:space:]]|\$)" <<<"$san" || return 1
  fi
  return 0
}

issue_cert() {
  local acme="$ACME_HOME/acme.sh"
  local stored="$ACME_HOME/${DOMAIN}_ecc/fullchain.cer"
  local need_install=0
  ensure_acme
  install_cert_reload_hook
  install -d -m 750 -o root -g "$CERT_GROUP" "$CERT_DIR" "$CERT_DIR_DOMAIN"

  local -a domain_args=(-d "$DOMAIN")
  [[ -n ${CDN_DOMAIN:-} ]] && domain_args+=(-d "$CDN_DOMAIN")

  if cert_covers_all_domains; then
    ok "证书已覆盖 ${DOMAIN}${CDN_DOMAIN:+ 与 $CDN_DOMAIN}（有效期至 $(cert_expiry)），跳过签发"
  elif [[ -z ${CDN_DOMAIN:-} && -s $stored ]] && openssl x509 -checkend "$((CERT_RENEW_WINDOW_DAYS * 86400))" -noout -in "$stored" >/dev/null 2>&1; then
    log "安装 acme.sh 已为 $DOMAIN 签发的证书"
    need_install=1
  else
    log "正在向 $ACME_CA 申请 ${DOMAIN}${CDN_DOMAIN:+ + $CDN_DOMAIN} 的 ECC 证书（${CERT_KEYLENGTH}，HTTP-01 验证）"
    run_logged "$LOG_DIR/acme-issue.log" "$acme" --home "$ACME_HOME" --issue --server "$ACME_CA" \
      "${domain_args[@]}" --keylength "$CERT_KEYLENGTH" --webroot "$WEBROOT" --force || true
    if [[ ! -s $stored ]] || ! openssl x509 -checkend 0 -noout -in "$stored" >/dev/null 2>&1; then
      die "证书签发失败。常见原因：域名未解析到本机、TCP 80 无法从公网访问、或触发了 CA 频率限制。详见 $LOG_DIR/acme-issue.log"
    fi
    need_install=1
  fi

  if (( need_install )) || [[ $(acme_domain_conf Le_RealKeyPath) != "$CERT_PRIVKEY" \
    || $(acme_domain_conf Le_RealFullChainPath) != "$CERT_FULLCHAIN" \
    || $(acme_reload_cmd) != "$CERT_RELOAD_CMD" ]]; then
    [[ -f $ACME_HOME/${DOMAIN}_ecc/${DOMAIN}.conf ]] || die "acme.sh 中没有 $DOMAIN 的证书"
    run_logged "$LOG_DIR/acme-install.log" "$acme" --home "$ACME_HOME" --install-cert -d "$DOMAIN" --ecc \
      --key-file "$CERT_PRIVKEY" --fullchain-file "$CERT_FULLCHAIN" --reloadcmd "$CERT_RELOAD_CMD" \
      || die "acme.sh 无法把证书安装到 $CERT_DIR_DOMAIN"
    ensure_cert_group_and_perms
    cert_covers_all_domains || die "$CERT_DIR_DOMAIN 中的文件不是有效的证书"
    ok "ECC 证书已安装（$CERT_FULLCHAIN）；续期钩子已登记为 $CERT_RELOAD_CMD"
  else
    ensure_cert_group_and_perms
  fi
}

ensure_renewal() {
  local acme="$ACME_HOME/acme.sh"
  systemctl enable --now cron >/dev/null 2>&1 || die "无法启动 cron；acme.sh 需要它来续期证书"
  if ! crontab -l 2>/dev/null | grep -qE 'acme\.sh.*--cron'; then
    { crontab -l 2>/dev/null || true; echo "17 3 * * * \"$acme\" --cron --home \"$ACME_HOME\" >/dev/null"; } | crontab -
  fi
  log "续期：acme.sh 定时任务已就绪（续期后自动修复证书权限并重载 nginx / hysteria-server）"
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

ensure_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
    ufw allow 80/tcp >/dev/null
    ufw allow "$XRAY_PORT/tcp" >/dev/null
    if (( ENABLE_HY2 )); then
      ufw allow "$HY2_PORT/udp" >/dev/null
      ok "ufw：已放行 TCP 80/$XRAY_PORT 与 UDP $HY2_PORT"
    else
      ok "ufw：已放行 TCP 80 和 $XRAY_PORT"
    fi
  elif [[ -n "$(nft list ruleset 2>/dev/null)" || -n "$(iptables -S 2>/dev/null | grep -v '^-P')" ]]; then
    warn "检测到 nftables/iptables 规则；请自行确保放行 TCP 80/$XRAY_PORT${ENABLE_HY2:+ 与 UDP $HY2_PORT}。"
  else
    ok "本机未启用防火墙（若使用 GCP/AWS 等云商，请在云端安全组放行 TCP 80/$XRAY_PORT${ENABLE_HY2:+ 与 UDP $HY2_PORT}）。"
  fi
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
  install_xray
  ensure_credentials
  migrate_legacy_to_nodes
  materialize_pending_steal_realities
  apply_proxy_stack
  save_settings
  apply_hy2_service
  install_cli_links
  ensure_firewall
  ok "部署完成 —— 开始全协议、多 REALITY 与抗探测验证"
}

main
bash "$HERE/verify.sh"
