#!/usr/bin/env bash
# lib/hy2.sh -- Hysteria2 (UDP 443 QUIC) 安装、证书共享权限、多用户 userpass 与伪装反代管理。
# 依赖：config.sh, lib/common.sh, lib/state.sh

HY2_RESTART=0

detect_hy2_arch() {
  case "$(uname -m)" in
    x86_64 | amd64) echo amd64 ;;
    aarch64 | arm64) echo arm64 ;;
    armv7l) echo arm ;;
    i686 | i386) echo 386 ;;
    riscv64) echo riscv64 ;;
    s390x) echo s390x ;;
    *) die "Hysteria2 不支持的 CPU 架构：$(uname -m)" ;;
  esac
}

hy2_installed_version() {
  [[ -x $HY2_BIN ]] || return 0
  "$HY2_BIN" version 2>/dev/null | awk '/^Version:/ { print $2; exit }' | sed 's/^v//'
}

hy2_latest_tag() {
  local tag=''
  tag="$(curl -fsSL --connect-timeout 10 --max-time 25 -H 'Accept: application/vnd.github+json' \
    https://api.github.com/repos/apernet/hysteria/releases/latest 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
  printf '%s\n' "$tag"
}

ensure_cert_group_and_perms() {
  if ! getent group "$CERT_GROUP" >/dev/null 2>&1; then
    groupadd --system "$CERT_GROUP"
  fi
  if [[ -d $CERT_DIR ]]; then
    chown root:"$CERT_GROUP" "$CERT_DIR"
    chmod 750 "$CERT_DIR"
  fi
  if [[ -d $CERT_DIR_DOMAIN ]]; then
    chown root:"$CERT_GROUP" "$CERT_DIR_DOMAIN"
    chmod 750 "$CERT_DIR_DOMAIN"
  fi
  if [[ -f $CERT_FULLCHAIN ]]; then
    chown root:"$CERT_GROUP" "$CERT_FULLCHAIN"
    chmod 644 "$CERT_FULLCHAIN"
  fi
  if [[ -f $CERT_PRIVKEY ]]; then
    chown root:"$CERT_GROUP" "$CERT_PRIVKEY"
    chmod 640 "$CERT_PRIVKEY"
  fi
}

install_cert_reload_hook() {
  install -d -m 755 "$(dirname "$CERT_RELOAD_HOOK")"
  render "$HERE/templates/cert-reload.sh" "$WORK_DIR/cert-reload.sh" \
    "CERT_DIR=$CERT_DIR" "CERT_DIR_DOMAIN=$CERT_DIR_DOMAIN" \
    "CERT_FULLCHAIN=$CERT_FULLCHAIN" "CERT_PRIVKEY=$CERT_PRIVKEY" "CERT_GROUP=$CERT_GROUP" \
    "XRAY_CONF_DIR=$XRAY_CONF_DIR" "SINGBOX_CONF=$SINGBOX_CONF"
  if ! same_content "$WORK_DIR/cert-reload.sh" "$CERT_RELOAD_HOOK"; then
    atomic_install 755 root:root "$WORK_DIR/cert-reload.sh" "$CERT_RELOAD_HOOK"
  fi
  ensure_cert_group_and_perms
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

# 检查已安装的单套 ECC 证书是否覆盖全部本地 TLS 域名（主域名 + CDN 子域名 + AnyTLS 等专属子域名）
cert_covers_all_domains() {
  cert_files_valid || return 1
  local san d
  san="$(openssl x509 -noout -ext subjectAltName -in "$CERT_FULLCHAIN" 2>/dev/null)" || return 1
  while IFS= read -r d; do
    [[ -n $d ]] || continue
    grep -qiE "(^|[ ,])DNS:${d//./\\.}([,[:space:]]|\$)" <<<"$san" || return 1
  done < <(list_local_cert_domains)
  return 0
}

issue_cert() {
  local acme="$ACME_HOME/acme.sh"
  local stored="$ACME_HOME/${DOMAIN}_ecc/fullchain.cer"
  local need_install=0
  ensure_acme
  install_cert_reload_hook
  install -d -m 750 -o root -g "$CERT_GROUP" "$CERT_DIR" "$CERT_DIR_DOMAIN"

  local -a dom_list=() domain_args=()
  mapfile -t dom_list < <(list_local_cert_domains)
  local d dom_summary=''
  for d in "${dom_list[@]}"; do
    [[ -n $d ]] || continue
    domain_args+=(-d "$d")
    if [[ -n $dom_summary ]]; then dom_summary+=" + ${d}"; else dom_summary="$d"; fi
  done

  if cert_covers_all_domains; then
    ok "单套 ECC 证书已覆盖 ${dom_summary}（有效期至 $(cert_expiry)），跳过签发"
  elif (( ${#dom_list[@]} == 1 )) && [[ -s $stored ]] && openssl x509 -checkend "$((CERT_RENEW_WINDOW_DAYS * 86400))" -noout -in "$stored" >/dev/null 2>&1; then
    log "安装 acme.sh 已为 $DOMAIN 签发的证书"
    need_install=1
  else
    log "正在向 $ACME_CA 申请 ${dom_summary} 的单套多 SAN ECC 证书（${CERT_KEYLENGTH}，HTTP-01 验证）"
    local issue_rc=0
    run_logged "$LOG_DIR/acme-issue.log" "$acme" --home "$ACME_HOME" --issue --server "$ACME_CA" \
      "${domain_args[@]}" --keylength "$CERT_KEYLENGTH" --webroot "$WEBROOT" --force || issue_rc=$?
    if (( issue_rc != 0 )) || [[ ! -s $stored ]] || ! openssl x509 -checkend 0 -noout -in "$stored" >/dev/null 2>&1; then
      die "证书签发失败（退出码 ${issue_rc}）。常见原因：${dom_summary} 中有域名未解析到本机、TCP 80 无法从公网访问、或触发了 CA 频率限制。详见 $LOG_DIR/acme-issue.log"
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
    cert_covers_all_domains || die "$CERT_DIR_DOMAIN 中的文件不是有效的证书或 SAN 未完整覆盖 ${dom_summary}"
    ok "单套 ECC 证书已安装（$CERT_FULLCHAIN，覆盖 ${dom_summary}）；续期钩子已登记为 $CERT_RELOAD_CMD"
  else
    ensure_cert_group_and_perms
  fi
}

download_hy2() { # download_hy2 <tag，可为空表示 latest>
  local tag=$1 arch url api_url asset expected=''
  arch="$(detect_hy2_arch)"
  asset="hysteria-linux-${arch}"
  if [[ -n $tag ]]; then
    local enc_tag="${tag//\//%2F}"
    url="https://github.com/apernet/hysteria/releases/download/${enc_tag}/${asset}"
    api_url="https://api.github.com/repos/apernet/hysteria/releases/tags/${enc_tag}"
  else
    url="https://github.com/apernet/hysteria/releases/latest/download/${asset}"
    api_url="https://api.github.com/repos/apernet/hysteria/releases/latest"
  fi
  log "下载 Hysteria2（${asset}${tag:+ $tag}）"
  curl -sSfL --connect-timeout 15 --max-time 600 --retry 3 --retry-delay 3 -o "$WORK_DIR/hysteria" "$url" \
    || die "下载 Hysteria2 失败：$url"

  # 尝试从 GitHub Releases API 获取官方资产 SHA-256 摘要做完整性校验
  if command -v jq >/dev/null 2>&1; then
    expected="$(curl -fsSL --connect-timeout 8 --max-time 20 -H 'Accept: application/vnd.github+json' "$api_url" 2>/dev/null \
      | jq -r --arg name "$asset" '.assets[]? | select(.name == $name) | (.digest // empty)' 2>/dev/null \
      | sed 's/^sha256://' | tr -d ' \r\n' || true)"
  fi
  if [[ $expected =~ ^[0-9a-fA-F]{64}$ ]]; then
    printf '%s  %s\n' "$expected" "$WORK_DIR/hysteria" | sha256sum -c --strict - >/dev/null \
      || die "${asset} 的 SHA-256 校验不一致"
    ok "Hysteria2 二进制 SHA-256 完整性校验通过"
  else
    warn "未能从 GitHub API 获取 ${asset} 的 SHA-256 摘要，跳过摘要校验并改为运行时自检。"
  fi

  chmod 755 "$WORK_DIR/hysteria"
  "$WORK_DIR/hysteria" version >/dev/null 2>&1 || die "下载的 hysteria 二进制无法在本系统运行"
  atomic_install 755 root:root "$WORK_DIR/hysteria" "$HY2_BIN"
  HY2_RESTART=1
}

install_hy2() {
  ensure_cert_group_and_perms
  if ! id -u "$HY2_USER" >/dev/null 2>&1; then
    useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$HY2_USER"
  fi
  usermod -aG "$CERT_GROUP" "$HY2_USER" >/dev/null 2>&1 || true
  install -d -m 750 -o root -g "$HY2_USER" "$HY2_CONF_DIR"

  local have want_ver want_tag=''
  have="$(hy2_installed_version)"
  want_ver="${HY2_VERSION#v}"
  if [[ -n $want_ver ]]; then
    want_tag="app/v${want_ver}"
  else
    want_tag="$(hy2_latest_tag)"
    want_ver="${want_tag#app/v}"
    want_ver="${want_ver#v}"
  fi

  if [[ -n $have && ( -z $want_ver || $have == "$want_ver" ) ]]; then
    ok "Hysteria2 $have 已安装"
  else
    download_hy2 "$want_tag"
    ok "Hysteria2 $(hy2_installed_version) 安装完成${have:+（替换了 $have）}"
  fi

  render "$HERE/templates/hysteria-server.service" "$WORK_DIR/hysteria-server.service" \
    "HY2_USER=$HY2_USER" "CERT_GROUP=$CERT_GROUP" "HY2_BIN=$HY2_BIN" "HY2_CONF=$HY2_CONF"
  if ! same_content "$WORK_DIR/hysteria-server.service" "$HY2_UNIT"; then
    install -m 644 -o root -g root "$WORK_DIR/hysteria-server.service" "$HY2_UNIT"
    HY2_RESTART=1
  fi
  systemctl daemon-reload
  systemctl enable hysteria-server >/dev/null 2>&1
}

# 生成 Hysteria2 多用户配置（共享 ECC 证书 + 127.0.0.1:8080 内部伪装反代 + 私有 IP 拦截）
build_hy2_config() { # build_hy2_config <输出文件>
  local dest=$1
  local listen_spec=":${HY2_PORT}"
  if [[ $XRAY_LISTEN != 0.0.0.0 && $XRAY_LISTEN != :: ]]; then
    if [[ $XRAY_LISTEN == *:* ]]; then
      listen_spec="[${XRAY_LISTEN}]:${HY2_PORT}"
    else
      listen_spec="${XRAY_LISTEN}:${HY2_PORT}"
    fi
  fi

  {
    cat <<EOF
# Managed by self_reality_xray_deploy -- Hysteria 2 服务端配置
listen: ${listen_spec}

tls:
  cert: ${CERT_FULLCHAIN}
  key: ${CERT_PRIVKEY}

auth:
  type: userpass
  userpass:
EOF
    if [[ -s $USERS_FILE ]] && command -v jq >/dev/null 2>&1; then
      while IFS=$'\t' read -r uname upass; do
        [[ -n $uname && -n $upass ]] || continue
        printf '    %s: "%s"\n' "$uname" "$upass"
      done < <(jq -r '.users[] | [.name, (.password // "")] | @tsv' "$USERS_FILE" 2>/dev/null || true)
    fi
    # 注意：Go net.IPNet 匹配 IPv4 CIDR 时已自动拦截 ::ffff:<私有IPv4>；切勿写入 ::ffff:0:0/96（会被归一为 0.0.0.0/0 拦截全部 IPv4）。
    cat <<EOF

masquerade:
  type: proxy
  proxy:
    url: http://127.0.0.1:${NGINX_INTERNAL_HTTP_PORT}
    rewriteHost: true

acl:
  inline:
    - reject(0.0.0.0/8)
    - reject(127.0.0.0/8)
    - reject(10.0.0.0/8)
    - reject(100.64.0.0/10)
    - reject(172.16.0.0/12)
    - reject(192.168.0.0/16)
    - reject(169.254.0.0/16)
    - reject(::/128)
    - reject(::1/128)
    - reject(fc00::/7)
    - reject(fe80::/10)
EOF
  } >"$dest"
}

# 按 ENABLE_HY2 同步 Hysteria2 服务状态（启用则安装配置启动，关闭则停用）
apply_hy2_service() {
  local want_hy2=0
  if declare -F nodes_has_hy2 >/dev/null 2>&1 && [[ -s ${NODES_FILE:-} ]]; then
    nodes_has_hy2 && want_hy2=1
  elif [[ ${ENABLE_HY2:-0} == 1 ]]; then
    want_hy2=1
  fi
  if (( ! want_hy2 )); then
    if systemctl is-active --quiet hysteria-server 2>/dev/null; then
      systemctl disable --now hysteria-server >/dev/null 2>&1 || true
      ok "Hysteria2 已按配置停用"
    fi
    return 0
  fi

  install_hy2
  local tmp="$WORK_DIR/hy2-config.yaml"
  build_hy2_config "$tmp"
  if ! same_content "$tmp" "$HY2_CONF"; then
    atomic_install 640 "root:$HY2_USER" "$tmp" "$HY2_CONF"
    HY2_RESTART=1
  fi

  if (( HY2_RESTART )) || ! systemctl is-active --quiet hysteria-server; then
    systemctl restart hysteria-server
    local i ok_udp=0
    for ((i = 0; i < 30; i++)); do
      if ss -Hlun "sport = :$HY2_PORT" 2>/dev/null | grep -q .; then ok_udp=1; break; fi
      sleep 0.2
    done
    if (( ! ok_udp )); then
      journalctl -u hysteria-server -n 20 --no-pager >&2 || true
      die "hysteria-server 未能在 UDP 端口 $HY2_PORT 上监听"
    fi
    ok "Hysteria2 已运行（UDP :$HY2_PORT，伪装反代 → 127.0.0.1:$NGINX_INTERNAL_HTTP_PORT）"
  else
    ok "Hysteria2 服务已在运行，无需重启"
  fi
}
