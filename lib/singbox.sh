#!/usr/bin/env bash
# lib/singbox.sh -- sing-box 服务端引擎管理（按需安装、官方 SHA-256 校验、
# 1.12–1.14+ 原生 JSON 配置构建，支持 AnyTLS / TUIC v5 / ShadowTLS v3+SS2022 / VLESS REALITY）。
# 依赖：config.sh, lib/common.sh, lib/state.sh, lib/nodes.sh, lib/hy2.sh

SINGBOX_RESTART="${SINGBOX_RESTART:-0}"

detect_singbox_arch() {
  case "$(uname -m)" in
    x86_64 | amd64) echo amd64 ;;
    aarch64 | arm64) echo arm64 ;;
    armv7l) echo armv7 ;;
    i686 | i386) echo 386 ;;
    riscv64) echo riscv64 ;;
    s390x) echo s390x ;;
    *) die "sing-box 不支持的 CPU 架构：$(uname -m)" ;;
  esac
}

singbox_installed_version() {
  [[ -x $SINGBOX_BIN ]] || return 0
  "$SINGBOX_BIN" version 2>/dev/null | awk '/^sing-box version / { print $3; exit }' | sed 's/^v//'
}

singbox_latest_version() {
  local tag=''
  tag="$(curl -fsSL --connect-timeout 10 --max-time 25 -H 'Accept: application/vnd.github+json' \
    https://api.github.com/repos/SagerNet/sing-box/releases/latest 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ -z $tag ]]; then
    tag="$(curl -fsS -I -o /dev/null --connect-timeout 10 --max-time 25 -w '%{redirect_url}' \
      https://github.com/SagerNet/sing-box/releases/latest 2>/dev/null \
      | sed -nE 's|^.*/tag/(v?[0-9][0-9A-Za-z.-]+)$|\1|p' || true)"
  fi
  printf '%s\n' "${tag#v}"
}

download_singbox() { # download_singbox <ver>
  local ver="${1#v}" arch asset url api_url expected=''
  arch="$(detect_singbox_arch)"
  asset="sing-box-${ver}-linux-${arch}.tar.gz"
  url="https://github.com/SagerNet/sing-box/releases/download/v${ver}/${asset}"
  api_url="https://api.github.com/repos/SagerNet/sing-box/releases/tags/v${ver}"

  log "下载 sing-box v${ver}（${asset}）"
  curl -sSfL --connect-timeout 15 --max-time 600 --retry 3 --retry-delay 3 -o "$WORK_DIR/sing-box.tar.gz" "$url" \
    || die "下载 sing-box 失败：$url"

  if command -v jq >/dev/null 2>&1; then
    expected="$(curl -fsSL --connect-timeout 8 --max-time 20 -H 'Accept: application/vnd.github+json' "$api_url" 2>/dev/null \
      | jq -r --arg name "$asset" '.assets[]? | select(.name == $name) | (.digest // empty)' 2>/dev/null \
      | sed 's/^sha256://' | tr -d ' \r\n' || true)"
  fi
  if [[ $expected =~ ^[0-9a-fA-F]{64}$ ]]; then
    printf '%s  %s\n' "$expected" "$WORK_DIR/sing-box.tar.gz" | sha256sum -c --strict - >/dev/null \
      || die "${asset} 的 SHA-256 校验不一致"
    ok "sing-box 二进制归档 SHA-256 完整性校验通过"
  else
    warn "未能从 GitHub API 获取 ${asset} 的 SHA-256 摘要，跳过摘要校验并改为运行时自检。"
  fi

  local sb_dir="$WORK_DIR/singbox-extract"
  rm -rf "$sb_dir"
  mkdir -p "$sb_dir"
  tar -xzf "$WORK_DIR/sing-box.tar.gz" -C "$sb_dir" --no-same-owner || die "解压 ${asset} 失败"
  local bin_path
  bin_path="$(find "$sb_dir" -maxdepth 3 -type f -name 'sing-box' | head -n 1 || true)"
  [[ -n $bin_path && -f $bin_path ]] || die "${asset} 中未找到 sing-box 可执行文件"
  chmod 755 "$bin_path"
  "$bin_path" version >/dev/null 2>&1 || die "下载的 sing-box 二进制无法在本系统运行"
  atomic_install 755 root:root "$bin_path" "$SINGBOX_BIN"
  SINGBOX_RESTART=1
}

ensure_singbox_service_unit() {
  if ! getent group "$CERT_GROUP" >/dev/null 2>&1; then
    groupadd --system "$CERT_GROUP"
  fi
  if ! id -u "$SINGBOX_USER" >/dev/null 2>&1; then
    useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$SINGBOX_USER"
  fi
  usermod -aG "$CERT_GROUP" "$SINGBOX_USER" >/dev/null 2>&1 || true
  if declare -F ensure_cert_group_and_perms >/dev/null 2>&1; then
    ensure_cert_group_and_perms
  fi
  install -d -m 750 -o root -g "$SINGBOX_USER" "$SINGBOX_CONF_DIR"

  render "$HERE/templates/sing-box.service" "$WORK_DIR/sing-box.service" \
    "SINGBOX_USER=$SINGBOX_USER" "CERT_GROUP=$CERT_GROUP" "SINGBOX_BIN=$SINGBOX_BIN" "SINGBOX_CONF=$SINGBOX_CONF"
  if ! same_content "$WORK_DIR/sing-box.service" "$SINGBOX_UNIT"; then
    install -m 644 -o root -g root "$WORK_DIR/sing-box.service" "$SINGBOX_UNIT"
    systemctl daemon-reload
    SINGBOX_RESTART=1
  fi
}

install_singbox() {
  ensure_singbox_service_unit

  local have want
  have="$(singbox_installed_version)"
  want="${SINGBOX_VERSION#v}"
  if [[ -z $want ]]; then
    want="$(singbox_latest_version)"
    if [[ -z $want ]]; then
      [[ -n $have ]] || die "无法查询最新版 sing-box，且本机未安装。请检查到 github.com 的连通性，或用 SINGBOX_VERSION=<版本> 指定版本。"
      warn "无法查询最新版 sing-box，保留已安装的 $have"
      want=$have
    fi
  fi
  if [[ -n $have && $have == "$want" ]]; then
    ok "sing-box $have 已安装"
  else
    download_singbox "$want"
    ok "sing-box $(singbox_installed_version) 安装完成${have:+（替换了 $have）}"
  fi

  systemctl daemon-reload
  systemctl enable sing-box >/dev/null 2>&1
}

# 生成 sing-box 1.12–1.14+ 原生服务端配置（零废弃字段：路由 action 嗅探与私有 IP 拦截）
build_singbox_server_config() { # build_singbox_server_config <输出文件>
  local dest=$1
  local nodes_json users_json max_td_sec=60
  if [[ -s ${NODES_FILE:-} ]]; then
    nodes_json="$(cat "$NODES_FILE")"
  else
    nodes_json='{"version":4,"nodes":[]}'
  fi
  if [[ -s $USERS_FILE ]] && jq -e '.users | length > 0' "$USERS_FILE" >/dev/null 2>&1; then
    users_json="$(cat "$USERS_FILE")"
  else
    users_json="$(jq -n --arg u "${UUID:-}" --arg s "${SHORT_ID:-}" '{users:[{name:"default",uuid:$u,short_id:$s,password:""}]}')"
  fi
  if [[ ${MAX_TIME_DIFF:-60000} =~ ^[0-9]+$ ]]; then
    max_td_sec=$(( MAX_TIME_DIFF / 1000 ))
  fi

  jq -n \
    --arg sb_listen "$XRAY_LISTEN" \
    --arg cert_fullchain "$CERT_FULLCHAIN" \
    --arg cert_privkey "$CERT_PRIVKEY" \
    --argjson nopp_port "$NGINX_NOPP_PORT" \
    --argjson max_td_sec "$max_td_sec" \
    --argjson block_bt "$BLOCK_BITTORRENT" \
    --argjson nodes_obj "$nodes_json" \
    --argjson users_obj "$users_json" '
    def node_engine:
      if (.engine // "") != "" then .engine
      elif .proto == "hysteria2" then "hy2"
      elif (.proto == "anytls" or .proto == "tuic" or .proto == "shadowtls") then "sing-box"
      else "xray" end;

    ($users_obj.users | map(select((.password // "") != "") | { name: .name, password: .password })) as $pw_users |
    ($users_obj.users | map(select((.uuid // "") != "" and (.password // "") != "") | { name: .name, uuid: .uuid, password: .password })) as $tuic_users |
    ($users_obj.users | map({ name: .name, uuid: .uuid, flow: "xtls-rprx-vision" })) as $vision_users |
    ($users_obj.users | map({ name: .name, uuid: .uuid })) as $plain_vless_users |
    ($users_obj.users | map(.short_id) | unique) as $user_sids |
    (
      ($nodes_obj.nodes // [])
      | map(select(.enabled != false and (node_engine == "sing-box")))
      | map(
          . as $n |
          ($n.feature // "none") as $feat |
          (($n.public_port // 0) > 0) as $is_standalone |
          (if $is_standalone then $n.public_port else $n.port end) as $lport |
          if $n.proto == "anytls" then [{
            type: "anytls",
            tag: $n.tag,
            listen: (if $is_standalone then $sb_listen else "127.0.0.1" end),
            listen_port: $lport,
            users: $pw_users,
            tls: {
              enabled: true,
              server_name: $n.sni,
              certificate_path: $cert_fullchain,
              key_path: $cert_privkey
            }
          }]
          elif $n.proto == "tuic" then [{
            type: "tuic",
            tag: $n.tag,
            listen: $sb_listen,
            listen_port: $lport,
            users: $tuic_users,
            congestion_control: "bbr",
            auth_timeout: "3s",
            zero_rtt_handshake: false,
            heartbeat: "10s",
            tls: {
              enabled: true,
              server_name: $n.sni,
              alpn: ["h3"],
              certificate_path: $cert_fullchain,
              key_path: $cert_privkey
            }
          }]
          elif $n.proto == "shadowtls" then [
            {
              type: "shadowtls",
              tag: $n.tag,
              listen: (if $is_standalone then $sb_listen else "127.0.0.1" end),
              listen_port: $lport,
              version: 3,
              users: $pw_users,
              handshake: {
                server: $n.sni,
                server_port: 443
              },
              strict_mode: true,
              detour: ($n.tag + "-ss")
            },
            {
              type: "shadowsocks",
              tag: ($n.tag + "-ss"),
              listen: "127.0.0.1",
              network: "tcp",
              method: "2022-blake3-aes-128-gcm",
              password: $n.ss_key,
              multiplex: { enabled: true }
            }
          ]
          elif $n.proto == "vless" then [(
            {
              type: "vless",
              tag: $n.tag,
              listen: (if $is_standalone then $sb_listen else "127.0.0.1" end),
              listen_port: $lport,
              users: (if ($feat | test("vision")) then $vision_users else $plain_vless_users end),
              tls: {
                enabled: true,
                server_name: $n.sni,
                reality: (
                  {
                    enabled: true,
                    handshake: (
                      if $n.security == "reality-self" then { server: "127.0.0.1", server_port: $nopp_port }
                      else { server: $n.sni, server_port: 443 }
                      end
                    ),
                    private_key: $n.private_key,
                    short_id: (
                      if $n.security == "reality-self" and ($user_sids | length) > 0 then $user_sids
                      else [$n.short_id]
                      end
                    )
                  }
                  + (if $max_td_sec > 0 then { max_time_difference: (($max_td_sec | tostring) + "s") } else {} end)
                )
              }
            }
            + (if $n.transport == "grpc" then { transport: { type: "grpc", service_name: $n.path } } else {} end)
          )]
          else [] end
        )
      | add // []
    ) as $inbounds |
    {
      log: { level: "warn", timestamp: true },
      inbounds: $inbounds,
      outbounds: [{ type: "direct", tag: "direct" }],
      route: {
        rules: (
          [
            { action: "sniff" },
            { ip_is_private: true, action: "reject" }
          ]
          + (if $block_bt == 1 then [{ protocol: "bittorrent", action: "reject" }] else [] end)
        ),
        final: "direct"
      }
    }
  ' >"$dest"
}

# 按 nodes.json 中 sing-box 节点按需启停 sing-box.service（带配置预检与自动回滚）
apply_singbox_service() {
  if ! nodes_has_singbox; then
    if systemctl is-active --quiet sing-box 2>/dev/null; then
      systemctl disable --now sing-box >/dev/null 2>&1 || true
      ok "当前未启用任何 sing-box 节点，已停用 sing-box 服务"
    fi
    return 0
  fi

  install_singbox
  local tmp="$WORK_DIR/singbox-config.json"
  build_singbox_server_config "$tmp"
  local inb_cnt
  inb_cnt="$(jq -r '.inbounds | length' "$tmp")"
  if (( inb_cnt == 0 )); then
    systemctl disable --now sing-box >/dev/null 2>&1 || true
    return 0
  fi

  if ! run_logged "$LOG_DIR/singbox-config-test.log" "$SINGBOX_BIN" check -c "$tmp"; then
    rollback_from_snapshot "$LAST_SNAPSHOT_DIR" || true
    die "sing-box 拒绝了生成的服务端配置，已自动回滚（详见 $LOG_DIR/singbox-config-test.log）"
  fi

  if ! same_content "$tmp" "$SINGBOX_CONF"; then
    atomic_install 640 "root:$SINGBOX_USER" "$tmp" "$SINGBOX_CONF"
    SINGBOX_RESTART=1
  fi

  if (( SINGBOX_RESTART )) || ! systemctl is-active --quiet sing-box; then
    if ! systemctl restart sing-box; then
      journalctl -u sing-box -n 20 --no-pager >&2 || true
      rollback_from_snapshot "$LAST_SNAPSHOT_DIR" || true
      die "sing-box 启动失败，已自动回滚。"
    fi
    ok "sing-box 服务已启动（共 ${inb_cnt} 个入站，已共享 ssl-cert 证书）"
  else
    ok "sing-box 服务已在运行，无需重启"
  fi

  local p i ok_udp
  for p in $(nodes_list_singbox_loopback_ports) $(nodes_list_singbox_standalone_tcp_ports); do
    [[ -n $p ]] || continue
    if ! wait_for_listener "$p" 25; then
      rollback_from_snapshot "$LAST_SNAPSHOT_DIR" || true
      die "sing-box TCP 端口 :$p 未监听，已自动回滚。"
    fi
  done
  for p in $(nodes_list_standalone_udp_ports); do
    [[ -n $p ]] || continue
    ok_udp=0
    for ((i = 0; i < 30; i++)); do
      if ss -Hlun "sport = :$p" 2>/dev/null | grep -q .; then ok_udp=1; break; fi
      sleep 0.2
    done
    if (( ! ok_udp )); then
      journalctl -u sing-box -n 20 --no-pager >&2 || true
      rollback_from_snapshot "$LAST_SNAPSHOT_DIR" || true
      die "sing-box UDP 端口 :$p 未监听，已自动回滚。"
    fi
  done
}
