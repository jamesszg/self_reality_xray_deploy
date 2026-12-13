#!/usr/bin/env bash
# lib/xray.sh -- Xray 安装、凭据与后量子密钥生成、jq 声明式全协议多入站配置构建，以及 443 热切换与自动回滚。
# 依赖：config.sh, lib/common.sh, lib/state.sh, lib/nginx.sh

XRAY_RESTART="${XRAY_RESTART:-0}"

xray_latest_version() {
  local tag=''
  tag="$(curl -fsSL --connect-timeout 10 --max-time 25 -H 'Accept: application/vnd.github+json' \
    https://api.github.com/repos/XTLS/Xray-core/releases/latest 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ -z $tag ]]; then
    tag="$(curl -fsS -I -o /dev/null --connect-timeout 10 --max-time 25 -w '%{redirect_url}' \
      https://github.com/XTLS/Xray-core/releases/latest 2>/dev/null \
      | sed -nE 's|^.*/tag/(v?[0-9][0-9A-Za-z.-]+)$|\1|p' || true)"
  fi
  printf '%s\n' "${tag#v}"
}

download_xray() {
  local ver=$1 name="Xray-linux-$XRAY_ARCH" expected
  local base="https://github.com/XTLS/Xray-core/releases/download/v$ver"
  log "下载 Xray-core v$ver（$name.zip）及官方校验值"
  curl -sSfL --connect-timeout 15 --max-time 600 --retry 3 --retry-delay 3 -o "$WORK_DIR/xray.zip" "$base/$name.zip"
  curl -sSfL --connect-timeout 15 --max-time 60 --retry 3 --retry-delay 3 -o "$WORK_DIR/xray.zip.dgst" "$base/$name.zip.dgst"
  expected="$(grep -E '^SHA2-256(\([^)]*\))?=' "$WORK_DIR/xray.zip.dgst" | head -n 1 | sed -E 's/^[^=]*=//' | tr -d ' \r' || true)"
  [[ $expected =~ ^[0-9a-fA-F]{64}$ ]] || die "无法读取发布页提供的 SHA-256 校验值"
  printf '%s  %s\n' "$expected" "$WORK_DIR/xray.zip" | sha256sum -c --strict - >/dev/null || die "$name.zip 的 SHA-256 校验不一致"
  unzip -oq -X "$WORK_DIR/xray.zip" -d "$WORK_DIR/xray"
  [[ -f $WORK_DIR/xray/xray ]] || die "$name.zip 中没有 xray 可执行文件"
  chmod 755 "$WORK_DIR/xray/xray"
  "$WORK_DIR/xray/xray" version >/dev/null 2>&1 || die "下载的 xray 无法在本系统运行"
  atomic_install 755 root:root "$WORK_DIR/xray/xray" "$XRAY_BIN"
  local -a geofiles=("$WORK_DIR"/xray/geo*.dat)
  if [[ -e ${geofiles[0]} ]]; then install -m 644 "${geofiles[@]}" "$XRAY_ASSET_DIR/"; fi
  XRAY_RESTART=1
}

install_xray() {
  if ! id -u "$XRAY_USER" >/dev/null 2>&1; then
    useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$XRAY_USER"
  fi
  install -d -m 750 -o root -g "$XRAY_USER" "$XRAY_CONF_DIR" "$XRAY_ASSET_DIR"

  local want have
  have="$(xray_installed_version)"
  want="${XRAY_VERSION#v}"
  if [[ -z $want ]]; then
    want="$(xray_latest_version)"
    if [[ -z $want ]]; then
      [[ -n $have ]] || die "无法查询最新版 Xray-core，且本机未安装。请检查到 github.com 的连通性，或用 XRAY_VERSION=<版本> 指定版本。"
      warn "无法查询最新版 Xray-core，保留已安装的 $have"
      want=$have
    fi
  fi
  if [[ $have == "$want" ]]; then
    ok "Xray-core $want 已安装"
  else
    download_xray "$want"
    ok "Xray-core $want 安装完成${have:+（替换了 $have）}"
  fi

  render "$HERE/templates/xray.service" "$WORK_DIR/xray.service" \
    "XRAY_USER=$XRAY_USER" "XRAY_BIN=$XRAY_BIN" "XRAY_CONF_DIR=$XRAY_CONF_DIR" "XRAY_ASSET_DIR=$XRAY_ASSET_DIR"
  if ! same_content "$WORK_DIR/xray.service" "$XRAY_UNIT"; then
    install -m 644 -o root -g root "$WORK_DIR/xray.service" "$XRAY_UNIT"
    XRAY_RESTART=1
  fi
  systemctl daemon-reload
  systemctl enable xray >/dev/null 2>&1
}

x25519_field() {
  awk -F': *' -v want="$2" '{
    label = tolower($1); gsub(/[^a-z0-9]/, "", label)
    if (label == want || (want == "publickey" && label ~ /^password/)) { v = $2; gsub(/[\r ]/, "", v); print v; exit }
  }' <<<"$1"
}

generate_reality_keyset() {
  local out priv pub sid
  out="$("$XRAY_BIN" x25519 2>&1)"
  priv="$(x25519_field "$out" privatekey)"
  pub="$(x25519_field "$out" publickey)"
  if [[ ! $pub =~ ^[A-Za-z0-9_-]{43}$ && $priv =~ ^[A-Za-z0-9_-]{43}$ ]]; then
    pub="$(x25519_field "$("$XRAY_BIN" x25519 -i "$priv" 2>&1)" publickey)"
  fi
  sid="$(openssl rand -hex 4)"
  [[ $priv =~ ^[A-Za-z0-9_-]{43}$ && $pub =~ ^[A-Za-z0-9_-]{43}$ && $sid =~ ^([0-9a-fA-F]{2}){1,8}$ ]] \
    || die "无法通过 $XRAY_BIN x25519 生成有效密钥对"
  printf '%s\t%s\t%s\n' "$priv" "$pub" "$sid"
}

# 按需生成并复用后量子密钥（mldsa65 签名对 / ML-KEM-768 VLESS Encryption 对）
ensure_pq_keys() {
  [[ ${PQ_MODE:-none} != none ]] || return 0
  ensure_state_dirs

  local mldsa_seed mldsa_verify vless_dec vless_enc changed=0
  mldsa_seed="$(pq_key_field mldsa65_seed)"
  mldsa_verify="$(pq_key_field mldsa65_verify)"
  vless_dec="$(pq_key_field vless_decryption)"
  vless_enc="$(pq_key_field vless_encryption)"

  if [[ $PQ_MODE == mldsa65 ]]; then
    local der_bytes
    der_bytes="$(cert_chain_der_bytes "$CERT_FULLCHAIN")"
    if (( der_bytes > 0 && der_bytes < 3500 )); then
      warn "检测到自偷证书链二进制大小约 ${der_bytes} 字节（< 3500 字节），Xray REALITY ML-DSA-65 会因证书过短而握手静默失败！"
      warn "已自动将自偷后量子模式降级为 vlessenc（ML-KEM-768 协议层后量子加密，不限制证书长度）；如需恢复四端全兼容请运行：${CLI_NAME} proto pq none"
      PQ_MODE=vlessenc
      if declare -F save_settings >/dev/null 2>&1; then save_settings; fi
    fi
  fi

  if [[ $PQ_MODE == mldsa65 && ( -z $mldsa_seed || -z $mldsa_verify ) ]]; then
    local out
    out="$("$XRAY_BIN" mldsa65 2>&1)" || die "当前 Xray 版本不支持 xray mldsa65（需 Xray 25.8+）"
    mldsa_seed="$(awk -F': *' 'tolower($1)=="seed" { gsub(/[\r ]/, "", $2); print $2; exit }' <<<"$out")"
    mldsa_verify="$(awk -F': *' 'tolower($1)=="verify" { gsub(/[\r ]/, "", $2); print $2; exit }' <<<"$out")"
    [[ -n $mldsa_seed && -n $mldsa_verify ]] || die "无法解析 xray mldsa65 输出"
    changed=1
    ok "已生成 REALITY ML-DSA-65 后量子签名密钥对 → $PQ_KEYS_FILE"
  fi

  if [[ $PQ_MODE == vlessenc && ( -z $vless_dec || -z $vless_enc ) ]]; then
    local out
    out="$("$XRAY_BIN" vlessenc 2>&1)" || die "当前 Xray 版本不支持 xray vlessenc（需 Xray 25.8+）"
    # 精确提取 ML-KEM-768, Post-Quantum 段的 decryption 与 encryption
    vless_dec="$(awk '
      /ML-KEM-768/ { in_pq=1; next }
      in_pq && /"decryption":/ { gsub(/^.*:[[:space:]]*"|"[[:space:],]*\r?$/, ""); print; exit }
    ' <<<"$out")"
    vless_enc="$(awk '
      /ML-KEM-768/ { in_pq=1; next }
      in_pq && /"encryption":/ { gsub(/^.*:[[:space:]]*"|"[[:space:],]*\r?$/, ""); print; exit }
    ' <<<"$out")"
    [[ -n $vless_dec && -n $vless_enc ]] || die "无法解析 xray vlessenc 的 ML-KEM-768 输出"
    changed=1
    ok "已生成 VLESS Encryption (ML-KEM-768) 后量子密钥对 → $PQ_KEYS_FILE"
  fi

  if (( changed )); then
    local tmp="$PQ_KEYS_FILE.tmp.$$"
    jq -n \
      --arg ms "$mldsa_seed" --arg mv "$mldsa_verify" \
      --arg vd "$vless_dec" --arg ve "$vless_enc" '{
      mldsa65_seed: $ms,
      mldsa65_verify: $mv,
      vless_decryption: $vd,
      vless_encryption: $ve
    }' >"$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$PQ_KEYS_FILE"
  fi
}

ensure_credentials() {
  local out fresh=0 changed=0
  UUID='' PRIVATE_KEY='' PUBLIC_KEY='' SHORT_ID=''
  if [[ -s $CRED_FILE ]]; then
    parse_credentials_file "$CRED_FILE" 0 || true
  else
    fresh=1
  fi
  if [[ ! ${UUID:-} =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]]; then
    UUID="$("$XRAY_BIN" uuid)"
    changed=1
  fi
  if [[ ! ${PRIVATE_KEY:-} =~ ^[A-Za-z0-9_-]{43}$ ]]; then
    out="$("$XRAY_BIN" x25519 2>&1)"
    PRIVATE_KEY="$(x25519_field "$out" privatekey)"
    PUBLIC_KEY="$(x25519_field "$out" publickey)"
    changed=1
  fi
  if [[ ! ${PUBLIC_KEY:-} =~ ^[A-Za-z0-9_-]{43}$ ]]; then
    PUBLIC_KEY="$(x25519_field "$("$XRAY_BIN" x25519 -i "$PRIVATE_KEY" 2>&1)" publickey)"
    changed=1
  fi
  if [[ ! ${SHORT_ID:-} =~ ^([0-9a-fA-F]{2}){1,8}$ ]]; then
    SHORT_ID="$(openssl rand -hex 4)"
    changed=1
  fi
  [[ -n $PRIVATE_KEY && -n $PUBLIC_KEY && -n $UUID && -n $SHORT_ID ]] || die "无法生成 VLESS / REALITY 凭据"

  if (( changed )); then
    local tmp="$CRED_FILE.tmp.$$"
    (umask 077; cat >"$tmp" <<EOF
# VLESS / REALITY 凭据 —— 由 self_reality_xray_deploy 生成并在每次运行时复用。请保密。
UUID=$UUID
PRIVATE_KEY=$PRIVATE_KEY
PUBLIC_KEY=$PUBLIC_KEY
SHORT_ID=$SHORT_ID
EOF
    )
    mv -f "$tmp" "$CRED_FILE"
    chown root:root "$CRED_FILE"
    if (( fresh )); then
      ok "已生成新凭据（UUID、x25519 密钥对、short_id）→ $CRED_FILE"
    else
      warn "部分凭据缺失或无效，已重新生成；原有客户端链接需要更新"
    fi
  else
    ok "沿用现有凭据（$CRED_FILE）"
  fi
  sync_users_state
  ensure_realities_file
  ensure_protocol_tokens
  ensure_pq_keys
}

# 使用 jq 声明式生成全协议 Xray 服务端配置：
#   - reality-self  (127.0.0.1:$XRAY_SELF_PORT，可选 mldsa65 / vlessenc)
#   - reality-steal (127.0.0.1:10444+，来自 realities.json)
#   - xhttp-in      (127.0.0.1:$XRAY_XHTTP_PORT，VLESS + XHTTP)
#   - ws-in         (127.0.0.1:$XRAY_WS_PORT，VLESS 或 VMess + WS)
#   - trojan-ws-in  (127.0.0.1:$XRAY_TROJAN_PORT，Trojan + WS)
build_xray_server_config() { # build_xray_server_config <输出文件>
  local dest=$1
  local strategy nginx_target realities_json users_json mldsa_seed vless_dec

  strategy="$(resolve_outbound_domain_strategy)"
  case $NGINX_LISTEN in
    0.0.0.0) nginx_target="127.0.0.1:$NGINX_PORT" ;;
    ::) nginx_target="[::1]:$NGINX_PORT" ;;
    *:*) nginx_target="[$NGINX_LISTEN]:$NGINX_PORT" ;;
    *) nginx_target="$NGINX_LISTEN:$NGINX_PORT" ;;
  esac

  if [[ -s $REALITIES_FILE ]]; then
    realities_json="$(cat "$REALITIES_FILE")"
  else
    realities_json='{"version":2,"nodes":[]}'
  fi

  if [[ -s $USERS_FILE ]] && jq -e '.users | length > 0' "$USERS_FILE" >/dev/null 2>&1; then
    users_json="$(cat "$USERS_FILE")"
  else
    users_json="$(jq -n --arg u "$UUID" --arg s "$SHORT_ID" '{users:[{name:"default",uuid:$u,short_id:$s,password:""}]}')"
  fi

  mldsa_seed=''
  vless_dec='none'
  if [[ ${PQ_MODE:-none} == mldsa65 ]]; then
    mldsa_seed="$(pq_key_field mldsa65_seed)"
  elif [[ ${PQ_MODE:-none} == vlessenc ]]; then
    vless_dec="$(pq_key_field vless_decryption)"
    [[ -n $vless_dec ]] || vless_dec='none'
  fi

  jq -n \
    --arg domain "$DOMAIN" \
    --argjson enable_self "${ENABLE_REALITY_SELF:-1}" \
    --argjson self_port "$XRAY_SELF_PORT" \
    --arg nginx_target "$nginx_target" \
    --arg priv "$PRIVATE_KEY" \
    --arg sid "$SHORT_ID" \
    --arg mldsa_seed "$mldsa_seed" \
    --arg vless_dec "$vless_dec" \
    --argjson enable_xhttp "${ENABLE_XHTTP:-0}" \
    --argjson xhttp_port "$XRAY_XHTTP_PORT" \
    --arg xhttp_path "${XHTTP_PATH:-}" \
    --arg ws_mode "${WS_MODE:-none}" \
    --argjson ws_port "$XRAY_WS_PORT" \
    --arg ws_path "${WS_PATH:-}" \
    --argjson enable_trojan "${ENABLE_TROJAN:-0}" \
    --argjson trojan_port "$XRAY_TROJAN_PORT" \
    --arg trojan_path "${TROJAN_PATH:-}" \
    --argjson max_time_diff "$MAX_TIME_DIFF" \
    --argjson block_bt "$BLOCK_BITTORRENT" \
    --arg strategy "$strategy" \
    --argjson realities "$realities_json" \
    --argjson users_obj "$users_json" '
    ($users_obj.users | map({ id: .uuid, flow: "xtls-rprx-vision", email: .name })) as $vision_clients |
    ($users_obj.users | map({ id: .uuid, email: .name })) as $plain_vless_clients |
    ($users_obj.users | map({ id: .uuid, alterId: 0, email: .name })) as $vmess_clients |
    ($users_obj.users | map(select((.password // "") != "") | { password: .password, email: .name })) as $trojan_clients |
    ($users_obj.users | map(.short_id) | unique) as $self_sids |
    (
      [{ type: "field", ip: ["geoip:private"], outboundTag: "block" }]
      + (if $block_bt == 1 then [{ type: "field", protocol: ["bittorrent"], outboundTag: "block" }] else [] end)
    ) as $rules |
    (
      (
        if $enable_self == 1 then
          [{
            tag: "reality-self",
            listen: "127.0.0.1",
            port: $self_port,
            protocol: "vless",
            settings: {
              clients: $vision_clients,
              decryption: $vless_dec
            },
            streamSettings: {
              network: "raw",
              security: "reality",
              realitySettings: (
                {
                  target: $nginx_target,
                  xver: 1,
                  serverNames: [$domain],
                  privateKey: $priv,
                  shortIds: (if ($self_sids | length) > 0 then $self_sids else [$sid] end),
                  maxTimeDiff: $max_time_diff
                }
                + (if $mldsa_seed != "" then { mldsa65Seed: $mldsa_seed } else {} end)
              ),
              sockopt: { acceptProxyProtocol: true }
            },
            sniffing: {
              enabled: true,
              destOverride: ["http", "tls", "quic"],
              routeOnly: true
            }
          }]
        else [] end
      )
      + (
        ($realities.nodes // [])
        | map(select(.enabled != false))
        | map({
            tag: .tag,
            listen: "127.0.0.1",
            port: .port,
            protocol: "vless",
            settings: {
              clients: $vision_clients,
              decryption: "none"
            },
            streamSettings: {
              network: "raw",
              security: "reality",
              realitySettings: {
                target: .target,
                xver: 0,
                serverNames: [.sni],
                privateKey: .private_key,
                shortIds: [.short_id],
                maxTimeDiff: $max_time_diff
              },
              sockopt: { acceptProxyProtocol: true }
            },
            sniffing: {
              enabled: true,
              destOverride: ["http", "tls", "quic"],
              routeOnly: true
            }
          })
      )
      + (
        if $enable_xhttp == 1 and $xhttp_path != "" then
          [{
            tag: "xhttp-in",
            listen: "127.0.0.1",
            port: $xhttp_port,
            protocol: "vless",
            settings: {
              clients: $plain_vless_clients,
              decryption: "none"
            },
            streamSettings: {
              network: "xhttp",
              security: "none",
              xhttpSettings: {
                path: $xhttp_path,
                mode: "auto"
              }
            },
            sniffing: {
              enabled: true,
              destOverride: ["http", "tls", "quic"],
              routeOnly: true
            }
          }]
        else [] end
      )
      + (
        if ($ws_mode == "vless" or $ws_mode == "vmess") and $ws_path != "" then
          [{
            tag: "ws-in",
            listen: "127.0.0.1",
            port: $ws_port,
            protocol: $ws_mode,
            settings: (
              if $ws_mode == "vless" then
                { clients: $plain_vless_clients, decryption: "none" }
              else
                { clients: $vmess_clients }
              end
            ),
            streamSettings: {
              network: "ws",
              security: "none",
              wsSettings: { path: $ws_path }
            },
            sniffing: {
              enabled: true,
              destOverride: ["http", "tls", "quic"],
              routeOnly: true
            }
          }]
        else [] end
      )
      + (
        if $enable_trojan == 1 and $trojan_path != "" and ($trojan_clients | length) > 0 then
          [{
            tag: "trojan-ws-in",
            listen: "127.0.0.1",
            port: $trojan_port,
            protocol: "trojan",
            settings: {
              clients: $trojan_clients
            },
            streamSettings: {
              network: "ws",
              security: "none",
              wsSettings: { path: $trojan_path }
            },
            sniffing: {
              enabled: true,
              destOverride: ["http", "tls", "quic"],
              routeOnly: true
            }
          }]
        else [] end
      )
    ) as $inbounds |
    {
      log: { loglevel: "warning" },
      routing: {
        domainStrategy: "IPIfNonMatch",
        rules: $rules
      },
      inbounds: $inbounds,
      outbounds: [
        {
          tag: "direct",
          protocol: "freedom",
          settings: { domainStrategy: $strategy }
        },
        {
          tag: "block",
          protocol: "blackhole"
        }
      ]
    }
  ' >"$dest"
}

# 列出当前所有应监听的 Xray 内部回环端口
list_expected_xray_ports() {
  local -a ports=()
  (( ${ENABLE_REALITY_SELF:-1} )) && ports+=("$XRAY_SELF_PORT")
  (( ${ENABLE_XHTTP:-0} )) && ports+=("$XRAY_XHTTP_PORT")
  [[ ${WS_MODE:-none} != none ]] && ports+=("$XRAY_WS_PORT")
  (( ${ENABLE_TROJAN:-0} )) && ports+=("$XRAY_TROJAN_PORT")
  local p
  for p in $(list_steal_reality_ports); do ports+=("$p"); done
  if ((${#ports[@]} > 0)); then printf '%s\n' "${ports[@]}"; fi
}

# 统一编排 Xray + Nginx（含 443 从旧版 Xray 热切到 Nginx stream，及失败自动回滚）
apply_proxy_stack() {
  local xray_tmp="$WORK_DIR/config.json"
  local strategy inbound_cnt handoff=0 nginx_changed=0 xray_changed=0 p

  ensure_protocol_tokens
  ensure_pq_keys
  strategy="$(resolve_outbound_domain_strategy)"
  build_xray_server_config "$xray_tmp"
  inbound_cnt="$(jq -r '.inbounds | length' "$xray_tmp")"

  if (( inbound_cnt > 0 )); then
    run_logged "$LOG_DIR/xray-config-test.log" "$XRAY_BIN" run -test -c "$xray_tmp" \
      || die "Xray 拒绝了生成的服务端配置（详见 $LOG_DIR/xray-config-test.log）"
    if ! same_content "$xray_tmp" "$XRAY_CONF_DIR/config.json"; then
      xray_changed=1
    fi
  fi

  if listener_procs "$XRAY_PORT" | grep -qx 'xray'; then
    handoff=1
    log "检测到 TCP $XRAY_PORT 当前由旧版 Xray 直接监听，执行平滑热切换 → Nginx stream :$XRAY_PORT"
  fi

  if (( handoff )); then
    if (( inbound_cnt > 0 )); then
      atomic_install 640 "root:$XRAY_USER" "$xray_tmp" "$XRAY_CONF_DIR/config.json"
      if ! systemctl restart xray; then
        rollback_from_snapshot "$LAST_SNAPSHOT_DIR"
        die "443 切换阶段：Xray 重启失败，已自动回滚。"
      fi
    else
      systemctl stop xray >/dev/null 2>&1 || true
    fi

    stage_nginx_ssl_conf || true
    stage_nginx_internal_http_conf || true
    stage_nginx_stream_conf || true
    if ! nginx -t -q 2>"$WORK_DIR/nginx-test.err"; then
      cat "$WORK_DIR/nginx-test.err" >&2 || true
      rollback_from_snapshot "$LAST_SNAPSHOT_DIR"
      die "443 切换阶段：Nginx 配置校验失败，已自动回滚。"
    fi
    systemctl enable nginx >/dev/null 2>&1 || true
    if ! { systemctl is-active --quiet nginx && systemctl reload nginx || systemctl restart nginx; } \
      || ! wait_for_listener "$XRAY_PORT" \
      || ! listener_procs "$XRAY_PORT" | grep -qx 'nginx'; then
      rollback_from_snapshot "$LAST_SNAPSHOT_DIR"
      die "443 切换阶段：Nginx 未能接管公网 TCP $XRAY_PORT，已自动回滚。"
    fi
    ok "已完成 443 端口热切换：Nginx stream 监听 :$XRAY_PORT，Xray 启用 ${inbound_cnt} 个回环入站"
  else
    if stage_nginx_ssl_conf; then nginx_changed=1; fi
    if stage_nginx_internal_http_conf; then nginx_changed=1; fi
    if stage_nginx_stream_conf; then nginx_changed=1; fi

    if ! nginx -t -q 2>"$WORK_DIR/nginx-test.err"; then
      cat "$WORK_DIR/nginx-test.err" >&2 || true
      rollback_from_snapshot "$LAST_SNAPSHOT_DIR"
      die "Nginx 配置校验失败，已自动回滚。"
    fi

    if (( inbound_cnt > 0 )); then
      if (( xray_changed )); then
        atomic_install 640 "root:$XRAY_USER" "$xray_tmp" "$XRAY_CONF_DIR/config.json"
        XRAY_RESTART=1
        ok "已更新 Xray 多协议配置（共 ${inbound_cnt} 个入站，出站：$strategy，BT 拦截：$( (( BLOCK_BITTORRENT )) && echo 开 || echo 关 )）"
      else
        ok "Xray 多协议配置已是最新（共 ${inbound_cnt} 个入站）"
      fi

      if (( XRAY_RESTART )) || ! systemctl is-active --quiet xray; then
        if ! systemctl restart xray; then
          journalctl -u xray -n 20 --no-pager >&2 || true
          rollback_from_snapshot "$LAST_SNAPSHOT_DIR"
          die "xray 启动失败，已自动回滚。"
        fi
        ok "xray 服务已启动（${inbound_cnt} 个回环入站）"
      else
        ok "xray 服务已在运行，无需重启"
      fi
    else
      if systemctl is-active --quiet xray 2>/dev/null; then
        systemctl disable --now xray >/dev/null 2>&1 || true
        ok "当前未启用任何 Xray 协议入站，已停用 xray 服务"
      fi
    fi

    if (( nginx_changed )) || ! systemctl is-active --quiet nginx; then
      systemctl enable nginx >/dev/null 2>&1 || true
      if ! { systemctl is-active --quiet nginx && systemctl reload nginx || systemctl restart nginx; } \
        || ! wait_for_listener "$XRAY_PORT"; then
        rollback_from_snapshot "$LAST_SNAPSHOT_DIR"
        die "nginx 重载失败或未能监听 TCP $XRAY_PORT，已自动回滚。"
      fi
      ok "nginx 已重载（stream :$XRAY_PORT + 伪装与反代 :$NGINX_PORT）"
    else
      ok "nginx 配置无变化"
    fi
  fi

  for p in $(list_expected_xray_ports); do
    if ! wait_for_listener "$p" 25; then
      rollback_from_snapshot "$LAST_SNAPSHOT_DIR"
      die "Xray 回环端口 127.0.0.1:$p 未监听，已自动回滚。"
    fi
  done
}
