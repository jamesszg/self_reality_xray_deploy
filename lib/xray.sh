#!/usr/bin/env bash
# lib/xray.sh -- Xray 安装、凭据生成、jq 声明式多入站配置构建，以及 443 端口热切换与回滚编排。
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

download_xray() { # download_xray <版本号，不带前导 v>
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

# 从 `xray x25519` 输出解析私钥/公钥（兼容各版本标签名变化）
x25519_field() { # x25519_field <命令输出> <privatekey|publickey>
  awk -F': *' -v want="$2" '{
    label = tolower($1); gsub(/[^a-z0-9]/, "", label)
    if (label == want || (want == "publickey" && label ~ /^password/)) { v = $2; gsub(/[\r ]/, "", v); print v; exit }
  }' <<<"$1"
}

# 生成一对新的 x25519 密钥与 8 位十六进制 short_id，输出格式：PRIV<tab>PUB<tab>SID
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
}

# 使用 jq 声明式生成完整的 Xray 服务端配置：
#   - 入站 1：reality-self（127.0.0.1:$XRAY_SELF_PORT，acceptProxyProtocol=true，xver=1 → 本机 Nginx 伪装站）
#   - 入站 2..N：realities.json 中所有已启用外部大站（127.0.0.1:10444+，acceptProxyProtocol=true，xver=0 → 外部大站:443）
build_xray_server_config() { # build_xray_server_config <输出文件>
  local dest=$1
  local strategy nginx_target realities_json users_json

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
    users_json="$(jq -n --arg u "$UUID" --arg s "$SHORT_ID" '{users:[{name:"default",uuid:$u,short_id:$s}]}')"
  fi

  jq -n \
    --arg domain "$DOMAIN" \
    --argjson self_port "$XRAY_SELF_PORT" \
    --arg nginx_target "$nginx_target" \
    --arg priv "$PRIVATE_KEY" \
    --arg sid "$SHORT_ID" \
    --argjson max_time_diff "$MAX_TIME_DIFF" \
    --argjson block_bt "$BLOCK_BITTORRENT" \
    --arg strategy "$strategy" \
    --argjson realities "$realities_json" \
    --argjson users_obj "$users_json" '
    ($users_obj.users | map({ id: .uuid, flow: "xtls-rprx-vision" })) as $clients |
    ($users_obj.users | map(.short_id) | unique) as $self_sids |
    (
      [{ type: "field", ip: ["geoip:private"], outboundTag: "block" }]
      + (if $block_bt == 1 then [{ type: "field", protocol: ["bittorrent"], outboundTag: "block" }] else [] end)
    ) as $rules |
    (
      [
        {
          tag: "reality-self",
          listen: "127.0.0.1",
          port: $self_port,
          protocol: "vless",
          settings: {
            clients: $clients,
            decryption: "none"
          },
          streamSettings: {
            network: "raw",
            security: "reality",
            realitySettings: {
              target: $nginx_target,
              xver: 1,
              serverNames: [$domain],
              privateKey: $priv,
              shortIds: (if ($self_sids | length) > 0 then $self_sids else [$sid] end),
              maxTimeDiff: $max_time_diff
            },
            sockopt: {
              acceptProxyProtocol: true
            }
          },
          sniffing: {
            enabled: true,
            destOverride: ["http", "tls", "quic"],
            routeOnly: true
          }
        }
      ]
      + (
        ($realities.nodes // [])
        | map(select(.enabled != false))
        | map({
            tag: .tag,
            listen: "127.0.0.1",
            port: .port,
            protocol: "vless",
            settings: {
              clients: $clients,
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
              sockopt: {
                acceptProxyProtocol: true
              }
            },
            sniffing: {
              enabled: true,
              destOverride: ["http", "tls", "quic"],
              routeOnly: true
            }
          })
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

# 统一编排 Xray 与 Nginx（含 443 从旧版 Xray 平滑热切换到 Nginx stream，及失败自动回滚）
apply_proxy_stack() {
  local xray_tmp="$WORK_DIR/config.json"
  local strategy steal_cnt handoff=0 nginx_changed=0 xray_changed=0 p

  strategy="$(resolve_outbound_domain_strategy)"
  steal_cnt="$(realities_enabled_count)"

  build_xray_server_config "$xray_tmp"
  run_logged "$LOG_DIR/xray-config-test.log" "$XRAY_BIN" run -test -c "$xray_tmp" \
    || die "Xray 拒绝了生成的服务端配置（详见 $LOG_DIR/xray-config-test.log）"

  if ! same_content "$xray_tmp" "$XRAY_CONF_DIR/config.json"; then
    xray_changed=1
  fi

  # 检测公网 $XRAY_PORT 当前是否仍由旧版 Xray 直接监听（需做 443 端口归属热切换）
  if listener_procs "$XRAY_PORT" | grep -qx 'xray'; then
    handoff=1
    log "检测到 TCP $XRAY_PORT 当前由旧版 Xray 直接监听，将执行平滑热切换：Xray → 127.0.0.1:$XRAY_SELF_PORT，Nginx stream → :$XRAY_PORT"
  fi

  if (( handoff )); then
    # 1) 先切 Xray 释放公网 443 并监听回环 10443+
    atomic_install 640 "root:$XRAY_USER" "$xray_tmp" "$XRAY_CONF_DIR/config.json"
    if ! systemctl restart xray || ! wait_for_listener "$XRAY_SELF_PORT"; then
      rollback_from_snapshot "$LAST_SNAPSHOT_DIR"
      die "443 切换阶段：Xray 未能在回环 127.0.0.1:$XRAY_SELF_PORT 启动，已自动回滚至原配置。"
    fi
    # 2) 立刻写入 Nginx 8443(proxy_protocol) + 443(stream) 并接管公网 443
    stage_nginx_ssl_conf || true
    stage_nginx_stream_conf || true
    if ! nginx -t -q 2>"$WORK_DIR/nginx-test.err"; then
      cat "$WORK_DIR/nginx-test.err" >&2 || true
      rollback_from_snapshot "$LAST_SNAPSHOT_DIR"
      die "443 切换阶段：Nginx stream 配置校验失败，已自动回滚至原配置。"
    fi
    systemctl enable nginx >/dev/null 2>&1 || true
    if ! { systemctl is-active --quiet nginx && systemctl reload nginx || systemctl restart nginx; } \
      || ! wait_for_listener "$XRAY_PORT" \
      || ! listener_procs "$XRAY_PORT" | grep -qx 'nginx'; then
      rollback_from_snapshot "$LAST_SNAPSHOT_DIR"
      die "443 切换阶段：Nginx 未能接管公网 TCP $XRAY_PORT，已自动回滚至原配置。"
    fi
    ok "已完成 443 端口热切换：Nginx stream 监听 :$XRAY_PORT，Xray 监听回环 :$XRAY_SELF_PORT（外加 $steal_cnt 个优选大站 REALITY）"
  else
    # 常规部署或 Phase 2 热更新：先写入并预检 Nginx，再同步 Xray 与 Nginx
    if stage_nginx_ssl_conf; then nginx_changed=1; fi
    if stage_nginx_stream_conf; then nginx_changed=1; fi

    if ! nginx -t -q 2>"$WORK_DIR/nginx-test.err"; then
      cat "$WORK_DIR/nginx-test.err" >&2 || true
      rollback_from_snapshot "$LAST_SNAPSHOT_DIR"
      die "Nginx 配置校验失败，已自动回滚至变更前状态。"
    fi

    if (( xray_changed )); then
      atomic_install 640 "root:$XRAY_USER" "$xray_tmp" "$XRAY_CONF_DIR/config.json"
      XRAY_RESTART=1
      ok "已更新 Xray 多入站配置（出站策略：$strategy，BT 拦截：$( (( BLOCK_BITTORRENT )) && echo 开 || echo 关 )，外部大站 REALITY：$steal_cnt 个）"
    else
      ok "Xray 多入站配置已是最新（外部大站 REALITY：$steal_cnt 个）"
    fi

    if (( XRAY_RESTART )) || ! systemctl is-active --quiet xray; then
      if ! systemctl restart xray || ! wait_for_listener "$XRAY_SELF_PORT"; then
        journalctl -u xray -n 20 --no-pager >&2 || true
        rollback_from_snapshot "$LAST_SNAPSHOT_DIR"
        die "xray 未能在回环端口 127.0.0.1:$XRAY_SELF_PORT 启动，已自动回滚。"
      fi
      ok "xray 服务已启动（主自偷 127.0.0.1:$XRAY_SELF_PORT，共 $((1 + steal_cnt)) 个 REALITY 入站）"
    else
      ok "xray 服务已在运行，无需重启"
    fi

    if (( nginx_changed )) || ! systemctl is-active --quiet nginx; then
      systemctl enable nginx >/dev/null 2>&1 || true
      if ! { systemctl is-active --quiet nginx && systemctl reload nginx || systemctl restart nginx; } \
        || ! wait_for_listener "$XRAY_PORT"; then
        rollback_from_snapshot "$LAST_SNAPSHOT_DIR"
        die "nginx 重载失败或未能监听 TCP $XRAY_PORT，已自动回滚。"
      fi
      ok "nginx 已重载（stream :$XRAY_PORT SNI 分流 + 伪装站 $NGINX_LISTEN:$NGINX_PORT）"
    else
      ok "nginx TLS 与 stream 配置无变化"
    fi
  fi

  # 校验所有已启用的外部大站 REALITY 回环端口均已成功监听
  for p in $(list_steal_reality_ports); do
    if ! wait_for_listener "$p" 25; then
      rollback_from_snapshot "$LAST_SNAPSHOT_DIR"
      die "外部大站 REALITY 回环端口 127.0.0.1:$p 未监听，已自动回滚。"
    fi
  done
}
