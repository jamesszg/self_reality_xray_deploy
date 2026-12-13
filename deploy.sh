#!/usr/bin/env bash
# deploy.sh -- self_reality_xray_deploy 幂等主部署脚本（Phase 2：单 443 Nginx stream SNI 分流 + 多 REALITY 共存）：
#   Stage 0 : 入口环境自检 + 基础引导依赖自动安装（curl/openssl/jq/unzip/iproute2 等）
#   Stage 1 : 主动询问是否执行 GitHub vps_optimize 一键初始化与 BBR 优化
#   Stage 2 : 交互式配置向导 + 可选 GitHub SNI-TLS-test 优选外部大站 REALITY
#   Stage 3+: 按需安装功能依赖（含 libnginx-mod-stream）→ 伪装站 → 80 端口 → ECC 证书
#             → Xray 多入站 + Nginx stream(443) 热切换（失败自动回滚）→ srd CLI → 全链路验证
set -Eeuo pipefail

readonly HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config.sh
source "$HERE/config.sh"
# shellcheck source=lib/common.sh
source "$HERE/lib/common.sh"
# shellcheck source=lib/state.sh
source "$HERE/lib/state.sh"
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

parse_global_flags "$@"
((${#GLOBAL_ARGS[@]} == 0)) || die "未知参数：${GLOBAL_ARGS[*]}（deploy.sh 只接受 --yes / --ask）"

WORK_DIR="$(mktemp -d /tmp/self-reality-deploy.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

XRAY_ARCH=''
PUBLIC_IP=''
PUBLIC_IP6=''
XRAY_RESTART=0

preflight() {
  section "部署前检查"
  XRAY_ARCH="${HOST_ARCH:-$(detect_xray_arch)}"
  log "将安装 linux-$XRAY_ARCH 架构的 Xray-core"

  # 端口归属检查：
  #   - 公网 $XRAY_PORT 允许 nginx（Phase 2）或 xray（从 v1/Phase 1 热切换升级）
  #   - 80 / $NGINX_PORT 只允许 nginx
  #   - $XRAY_SELF_PORT 与所有已登记的外部大站回环端口只允许 xray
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
  for p in "$XRAY_SELF_PORT" $(list_steal_reality_ports); do
    for proc in $(listener_procs "$p"); do
      [[ $proc == xray ]] || die "回环 TCP 端口 $p 已被 “$proc” 占用。请先停止该服务（或调整端口设置）后重试。"
    done
  done

  PUBLIC_IP="$(public_ipv4)"
  PUBLIC_IP6="$(public_ipv6)"

  local resolved4 resolved6
  resolved4="$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ' || true)"
  resolved6="$(getent ahostsv6 "$DOMAIN" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ' || true)"

  if [[ -z $PUBLIC_IP ]]; then
    warn "无法确定本机公网 IPv4；分享链接将使用 $DOMAIN 作为节点地址。"
  elif [[ -n ${resolved4// /} && " $resolved4" != *" $PUBLIC_IP "* ]]; then
    warn "$DOMAIN 当前 A 记录解析到 ${resolved4% }，但本机公网 IPv4 是 $PUBLIC_IP。DNS 指向本机之前无法签发证书。"
  else
    log "域名 $DOMAIN → IPv4 ${resolved4:-?}（本机公网 IPv4：$PUBLIC_IP）"
  fi

  if [[ -n ${resolved6// /} ]]; then
    if [[ -z $PUBLIC_IP6 ]]; then
      warn "$DOMAIN 存在 AAAA 记录（${resolved6% }），但本机无公网 IPv6！Let's Encrypt HTTP-01 验证优先走 IPv6，可能导致签发失败。"
    elif [[ " $resolved6" != *" $PUBLIC_IP6 "* ]]; then
      warn "$DOMAIN 的 AAAA 记录（${resolved6% }）与本机公网 IPv6（$PUBLIC_IP6）不一致，可能影响证书签发。"
    else
      log "域名 $DOMAIN → IPv6 ${resolved6% }（本机公网 IPv6：$PUBLIC_IP6）"
    fi
  fi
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

install_site() {
  local want have
  want="$(dir_fingerprint "$HERE/site")"
  have="$(cat "$SITE_MARKER" 2>/dev/null || true)"
  if [[ $have == "$want" ]]; then
    ok "伪装站已是最新（$WEBROOT）"
    return
  fi

  install -d -m 755 -o root -g root "$WEBROOT"
  if [[ -e $WEBROOT/index.html && ! -e $SITE_MARKER ]]; then
    local backup="$BACKUP_DIR/www-$(date +%Y%m%d-%H%M%S)"
    install -d -m 700 "$backup"
    cp -a "$WEBROOT/." "$backup/"
    warn "网站根目录已有本脚本之外的内容；原内容已备份到 $backup"
  fi
  rm -f "$WEBROOT/index.nginx-debian.html"
  cp -a "$HERE/site/." "$WEBROOT/"
  chown -R root:root "$WEBROOT"
  find "$WEBROOT" -type d -exec chmod 755 {} +
  find "$WEBROOT" -type f -exec chmod 644 {} +
  printf '%s\n' "$want" >"$SITE_MARKER"
  ok "伪装站已安装到 $WEBROOT"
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

issue_cert() {
  local acme="$ACME_HOME/acme.sh"
  local stored="$ACME_HOME/${DOMAIN}_ecc/fullchain.cer"
  local need_install=0
  ensure_acme
  install -d -m 700 "$CERT_DIR" "$CERT_DIR_DOMAIN"

  if cert_files_valid; then
    ok "域名 $DOMAIN 的证书有效期至 $(cert_expiry)，跳过签发"
  elif [[ -s $stored ]] && openssl x509 -checkend "$((CERT_RENEW_WINDOW_DAYS * 86400))" -noout -in "$stored" >/dev/null 2>&1; then
    log "安装 acme.sh 已为 $DOMAIN 签发的证书"
    need_install=1
  else
    log "正在向 $ACME_CA 申请 $DOMAIN 的 ECC 证书（HTTP-01 验证，网站目录 $WEBROOT）"
    run_logged "$LOG_DIR/acme-issue.log" "$acme" --home "$ACME_HOME" --issue --server "$ACME_CA" \
      -d "$DOMAIN" --keylength ec-256 --webroot "$WEBROOT" || true
    if [[ ! -s $stored ]] || ! openssl x509 -checkend 0 -noout -in "$stored" >/dev/null 2>&1; then
      die "证书签发失败。常见原因：$DOMAIN 未解析到本机、TCP 80 无法从公网访问、或触发了 Let's Encrypt 频率限制。详见 $LOG_DIR/acme-issue.log"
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
    cert_files_valid || die "$CERT_DIR_DOMAIN 中的文件不是 $DOMAIN 的有效证书"
    ok "ECC 证书已安装（$CERT_FULLCHAIN）；每次续期后将执行「$CERT_RELOAD_CMD」"
  fi
}

ensure_renewal() {
  local acme="$ACME_HOME/acme.sh"
  systemctl enable --now cron >/dev/null 2>&1 || die "无法启动 cron；acme.sh 需要它来续期证书"
  if ! crontab -l 2>/dev/null | grep -qE 'acme\.sh.*--cron'; then
    { crontab -l 2>/dev/null || true; echo "17 3 * * * \"$acme\" --cron --home \"$ACME_HOME\" >/dev/null"; } | crontab -
  fi
  log "续期：acme.sh 的定时任务在每次续期后执行「$CERT_RELOAD_CMD」"
}

materialize_pending_steal_realities() {
  if ((${#PENDING_STEAL_SNIS[@]} == 0)); then
    return 0
  fi
  section "写入交互选定的外部大站 REALITY 节点"
  local sni
  for sni in "${PENDING_STEAL_SNIS[@]}"; do
    # 交互中从推荐直接选中的或刚通过 --check 的无需重复检测，手填的则走 --check 校验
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
    ok "ufw：已放行 TCP 80 和 $XRAY_PORT"
  elif [[ -n "$(nft list ruleset 2>/dev/null)" || -n "$(iptables -S 2>/dev/null | grep -v '^-P')" ]]; then
    warn "检测到 nftables/iptables 规则；请自行确保放行 TCP 80 和 $XRAY_PORT（本脚本不会修改防火墙）。"
  else
    ok "本机未启用防火墙，TCP 80/$XRAY_PORT 无需额外放行（云端安全组不在检查范围）。"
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
  materialize_pending_steal_realities
  apply_proxy_stack
  install_cli_links
  ensure_firewall
  ok "部署完成 —— 开始全链路、多 REALITY 与抗探测验证"
}

main
bash "$HERE/verify.sh"
