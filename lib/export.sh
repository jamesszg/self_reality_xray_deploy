#!/usr/bin/env bash
# lib/export.sh -- 多 REALITY 全 4 类客户端配置导出（v2rayN/Shadowrocket 链接、Base64、
# Xray JSON、Clash Verge/Mihomo YAML、sing-box JSON）及终端二维码。
# 严格约束：本模块生成的任何文件与输出均**绝不包含服务端私钥**。
# 依赖：config.sh, lib/common.sh, lib/state.sh

CLIENT_AUTH_FIELD="${CLIENT_AUTH_FIELD:-publicKey}"

# 探测本机 Xray 客户端配置支持的 REALITY 公钥字段名（publicKey 或 password）
detect_client_auth_field() {
  if [[ ! -x ${XRAY_BIN:-} ]]; then
    CLIENT_AUTH_FIELD='publicKey'
    return 0
  fi
  local field probe_file="${WORK_DIR:-/tmp}/xray-probe.$$.json"
  for field in publicKey password; do
    render_xray_client_json "$probe_file" "${PUBLIC_IP:-127.0.0.1}" "$DOMAIN" "$field" "$PUBLIC_KEY" "$SHORT_ID" 18080 18081
    if "$XRAY_BIN" run -test -c "$probe_file" >/dev/null 2>&1; then
      rm -f "$probe_file"
      CLIENT_AUTH_FIELD=$field
      return 0
    fi
  done
  rm -f "$probe_file"
  die "已安装的 xray 拒绝生成的客户端配置（publicKey 和 password 均不接受）"
}

render_xray_client_json() { # render_xray_client_json <输出文件> <服务器地址> <sni> <认证字段> <pbk> <sid> <socks端口> <http端口>
  render "$HERE/templates/xray-client.json" "$1" \
    "SERVER_ADDRESS=$2" "XRAY_PORT=$XRAY_PORT" "UUID=$UUID" "DOMAIN=$3" \
    "XRAY_FINGERPRINT=$XRAY_FINGERPRINT" "REALITY_AUTH_FIELD=$4" "PUBLIC_KEY=$5" \
    "SHORT_ID=$6" "SOCKS_PORT=$7" "HTTP_PORT=$8"
}

# 生成 VLESS REALITY 分享链接
build_vless_uri() { # build_vless_uri <服务器地址> <sni> <pbk> <sid> <节点备注>
  local server=$1 sni=$2 pbk=$3 sid=$4 remark=$5
  local host="$server"
  if [[ $host == *:* && $host != \[*\] ]]; then
    host="[$host]"
  fi
  local query="encryption=none&flow=xtls-rprx-vision&security=reality&sni=${sni}&fp=${XRAY_FINGERPRINT}&pbk=${pbk}&sid=${sid}&spx=%2F&type=tcp&headerType=none"
  printf 'vless://%s@%s:%s?%s#%s\n' "$UUID" "$host" "$XRAY_PORT" "$query" "$remark"
}

# 收集当前所有已启用的 REALITY 节点记录（每行 TAB 分隔：kind\tsni\tpbk\tsid\tremark_base）
_collect_reality_export_nodes() {
  local self_remark="Reality-Self-${DOMAIN%%.*}"
  printf 'self\t%s\t%s\t%s\t%s\n' "$DOMAIN" "$PUBLIC_KEY" "$SHORT_ID" "$self_remark"

  if [[ -s ${REALITIES_FILE:-} ]] && command -v jq >/dev/null 2>&1; then
    while IFS=$'\t' read -r sni pbk sid; do
      [[ -n $sni && -n $pbk && -n $sid ]] || continue
      printf 'steal\t%s\t%s\t%s\tReality-%s\n' "$sni" "$pbk" "$sid" "$sni"
    done < <(jq -r '.nodes[] | select(.enabled != false) | [.sni, .public_key, .short_id] | @tsv' "$REALITIES_FILE" 2>/dev/null || true)
  fi
}

# 生成 Clash Verge / Mihomo YAML 配置（自动包含自偷 + 全部外部大站 REALITY，以及 Proxy / Auto 组）
write_clash_mihomo_yaml() { # write_clash_mihomo_yaml <输出文件> <ip_addr>
  local dest=$1 ip_addr=$2
  local tmp="$dest.tmp.$$"
  local has_ip_node=0
  if [[ -n $ip_addr && $ip_addr != "$DOMAIN" ]]; then has_ip_node=1; fi

  local -a all_names=() primary_names=()
  local kind sni pbk sid remark_base

  {
    cat <<'EOF'
# Clash Verge / Mihomo (Clash Meta) 配置 —— 由 self_reality_xray_deploy 自动生成
mixed-port: 7890
allow-lan: false
mode: rule
log-level: warning
ipv6: false

dns:
  enable: true
  enhanced-mode: fake-ip
  nameserver:
    - 223.5.5.5
    - 119.29.29.29
  fallback:
    - https://1.1.1.1/dns-query
    - https://8.8.8.8/dns-query

proxies:
EOF
    while IFS=$'\t' read -r kind sni pbk sid remark_base; do
      [[ -n $sni ]] || continue
      if (( has_ip_node )); then
        all_names+=("$remark_base")
        primary_names+=("$remark_base")
        cat <<EOF
  - name: "${remark_base}"
    type: vless
    server: ${ip_addr}
    port: ${XRAY_PORT}
    uuid: ${UUID}
    network: tcp
    tls: true
    udp: true
    flow: xtls-rprx-vision
    servername: ${sni}
    client-fingerprint: ${XRAY_FINGERPRINT}
    reality-opts:
      public-key: ${pbk}
      short-id: ${sid}

EOF
      fi

      local dom_name="${remark_base}-domain"
      all_names+=("$dom_name")
      if (( ! has_ip_node )); then
        primary_names+=("$dom_name")
      fi
      cat <<EOF
  - name: "${dom_name}"
    type: vless
    server: ${DOMAIN}
    port: ${XRAY_PORT}
    uuid: ${UUID}
    network: tcp
    tls: true
    udp: true
    flow: xtls-rprx-vision
    servername: ${sni}
    client-fingerprint: ${XRAY_FINGERPRINT}
    reality-opts:
      public-key: ${pbk}
      short-id: ${sid}

EOF
    done < <(_collect_reality_export_nodes)

    cat <<'EOF'
proxy-groups:
  - name: Proxy
    type: select
    proxies:
      - Auto
EOF
    local n
    for n in "${all_names[@]}"; do
      printf '      - "%s"\n' "$n"
    done
    cat <<'EOF'
      - DIRECT

  - name: Auto
    type: url-test
    url: https://www.gstatic.com/generate_204
    interval: 300
    tolerance: 50
    proxies:
EOF
    for n in "${primary_names[@]}"; do
      printf '      - "%s"\n' "$n"
    done
    cat <<'EOF'

rules:
  - GEOIP,LAN,DIRECT,no-resolve
  - GEOIP,CN,DIRECT
  - MATCH,Proxy
EOF
  } >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$dest"
}

# 生成 sing-box / Nekobox JSON 配置（自动包含全部 REALITY 节点 + Proxy / Auto 策略组）
write_singbox_json() { # write_singbox_json <输出文件> <primary_addr>
  local dest=$1 primary_addr=$2
  local tmp="$dest.tmp.$$"
  local realities_json='{"nodes":[]}'
  if [[ -s ${REALITIES_FILE:-} ]]; then
    realities_json="$(cat "$REALITIES_FILE")"
  fi

  jq -n \
    --arg server "$primary_addr" \
    --arg domain "$DOMAIN" \
    --argjson port "$XRAY_PORT" \
    --arg uuid "$UUID" \
    --arg fp "$XRAY_FINGERPRINT" \
    --arg pbk "$PUBLIC_KEY" \
    --arg sid "$SHORT_ID" \
    --arg self_tag "Reality-Self-${DOMAIN%%.*}" \
    --argjson realities "$realities_json" '
    (
      [
        {
          type: "vless",
          tag: $self_tag,
          server: $server,
          server_port: $port,
          uuid: $uuid,
          flow: "xtls-rprx-vision",
          tls: {
            enabled: true,
            server_name: $domain,
            utls: { enabled: true, fingerprint: $fp },
            reality: { enabled: true, public_key: $pbk, short_id: $sid }
          }
        }
      ]
      + (
        ($realities.nodes // [])
        | map(select(.enabled != false))
        | map({
            type: "vless",
            tag: ("Reality-" + .sni),
            server: $server,
            server_port: $port,
            uuid: $uuid,
            flow: "xtls-rprx-vision",
            tls: {
              enabled: true,
              server_name: .sni,
              utls: { enabled: true, fingerprint: $fp },
              reality: { enabled: true, public_key: .public_key, short_id: .short_id }
            }
          })
      )
    ) as $proxy_outbounds |
    ($proxy_outbounds | map(.tag)) as $tags |
    {
      log: { level: "warn" },
      inbounds: [
        {
          type: "mixed",
          tag: "mixed-in",
          listen: "127.0.0.1",
          listen_port: 2080
        }
      ],
      outbounds: (
        [
          {
            type: "selector",
            tag: "Proxy",
            outbounds: (["Auto"] + $tags + ["direct"]),
            default: $self_tag
          },
          {
            type: "urltest",
            tag: "Auto",
            outbounds: $tags,
            url: "https://www.gstatic.com/generate_204",
            interval: "5m",
            tolerance: 50
          }
        ]
        + $proxy_outbounds
        + [{ type: "direct", tag: "direct" }]
      ),
      route: {
        final: "Proxy",
        rules: [
          { ip_is_private: true, outbound: "direct" }
        ]
      }
    }
  ' >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$dest"
}

# 生成全部 4 类客户端文件到 $EXPORT_DIR（不含任何服务端私钥）
generate_all_client_exports() {
  local ip_addr="${PUBLIC_IP:-}"
  if [[ -z $ip_addr ]]; then
    ip_addr="$(public_ipv4)"
  fi
  local primary_addr="${ip_addr:-$DOMAIN}"

  [[ -d $EXPORT_DIR ]] || install -d -m 700 "$EXPORT_DIR"
  detect_client_auth_field

  # 清理已删除外部大站残留的旧 xray-client-*.json
  rm -f "$EXPORT_DIR"/xray-client-*.json

  local tmp_links="$EXPORT_DIR/links.txt.tmp.$$"
  local tmp_raw_uris="$EXPORT_DIR/uris.raw.$$"
  : >"$tmp_raw_uris"

  EXPORT_URI_IP=''
  EXPORT_URI_DOMAIN=''
  EXPORT_STEAL_COUNT=0

  {
    echo "# self_reality_xray_deploy 客户端分享链接（不含服务端私钥）"
    echo "# 生成时间：$(date -u +%Y-%m-%dT%H:%M:%SZ) | 主域名：$DOMAIN | 公网入口端口：$XRAY_PORT"

    local kind sni pbk sid remark_base u_ip u_dom slug
    while IFS=$'\t' read -r kind sni pbk sid remark_base; do
      [[ -n $sni ]] || continue
      u_ip="$(build_vless_uri "$primary_addr" "$sni" "$pbk" "$sid" "$remark_base")"
      u_dom="$(build_vless_uri "$DOMAIN" "$sni" "$pbk" "$sid" "${remark_base}-domain")"
      printf '%s\n%s\n' "$u_ip" "$u_dom" >>"$tmp_raw_uris"

      echo
      if [[ $kind == self ]]; then
        EXPORT_URI_IP="$u_ip"
        EXPORT_URI_DOMAIN="$u_dom"
        echo "# === [主力 · 自偷 REALITY] SNI: $sni ==="
        echo "# IP 直连版："
        echo "$u_ip"
        echo "# 域名版（换 IP 时链接不变）："
        echo "$u_dom"
        render_xray_client_json "$EXPORT_DIR/xray-client.json" "$primary_addr" "$sni" "$CLIENT_AUTH_FIELD" "$pbk" "$sid" 10808 10809
        chmod 600 "$EXPORT_DIR/xray-client.json"
      else
        EXPORT_STEAL_COUNT=$((EXPORT_STEAL_COUNT + 1))
        slug="$(sni_to_slug "$sni")"
        echo "# === [外部大站 REALITY #${EXPORT_STEAL_COUNT}] SNI: $sni（同走 443 端口）==="
        echo "# IP 直连版："
        echo "$u_ip"
        echo "# 域名版（经主域名解析至本机，SNI 保持 $sni）："
        echo "$u_dom"
        render_xray_client_json "$EXPORT_DIR/xray-client-${slug}.json" "$primary_addr" "$sni" "$CLIENT_AUTH_FIELD" "$pbk" "$sid" 10808 10809
        chmod 600 "$EXPORT_DIR/xray-client-${slug}.json"
      fi
    done < <(_collect_reality_export_nodes)
  } >"$tmp_links"
  chmod 600 "$tmp_links"
  mv -f "$tmp_links" "$EXPORT_DIR/links.txt"

  # Base64 批量订阅文本
  local tmp_b64="$EXPORT_DIR/links.b64.tmp.$$"
  base64 -w 0 <"$tmp_raw_uris" >"$tmp_b64"
  printf '\n' >>"$tmp_b64"
  chmod 600 "$tmp_b64"
  mv -f "$tmp_b64" "$EXPORT_DIR/links.b64"
  rm -f "$tmp_raw_uris"

  # Clash Verge / Mihomo YAML 与 sing-box JSON
  write_clash_mihomo_yaml "$EXPORT_DIR/clash-mihomo.yaml" "$ip_addr"
  write_singbox_json "$EXPORT_DIR/sing-box.json" "$primary_addr"
}

# 打印终端二维码（支持 ip / domain / all / 指定外部大站 SNI）
print_qr_codes() { # print_qr_codes [ip|domain|all|<sni>]
  local mode="${1:-ip}"
  if ! command -v qrencode >/dev/null 2>&1; then
    warn "未安装 qrencode，无法在终端渲染二维码（可执行 apt-get install -y qrencode 安装）。"
    printf '%s\n' "${EXPORT_URI_IP:-}"
    return 0
  fi

  local ip_addr="${PUBLIC_IP:-}"
  [[ -n $ip_addr ]] || ip_addr="$(public_ipv4)"
  local primary_addr="${ip_addr:-$DOMAIN}"

  case $mode in
    ip | self)
      printf '%s\n' "${C_BOLD}== 扫码导入（自偷 REALITY 主力 · IP 直连版）==${C_RESET}"
      qrencode -t ansiutf8 -m 1 "$EXPORT_URI_IP"
      if (( ${EXPORT_STEAL_COUNT:-0} > 0 )); then
        printf '%s\n' "${C_DIM}提示：当前还启用了 ${EXPORT_STEAL_COUNT} 个外部大站 REALITY，运行 “${CLI_NAME} qr all” 或 “${CLI_NAME} qr <SNI>” 查看其余二维码。${C_RESET}"
      fi
      ;;
    domain)
      printf '%s\n' "${C_BOLD}== 扫码导入（自偷 REALITY 主力 · 域名版）==${C_RESET}"
      qrencode -t ansiutf8 -m 1 "$EXPORT_URI_DOMAIN"
      ;;
    all)
      local kind sni pbk sid remark_base u
      while IFS=$'\t' read -r kind sni pbk sid remark_base; do
        [[ -n $sni ]] || continue
        u="$(build_vless_uri "$primary_addr" "$sni" "$pbk" "$sid" "$remark_base")"
        printf '\n%s\n' "${C_BOLD}== 扫码导入（${remark_base} · SNI: ${sni}）==${C_RESET}"
        qrencode -t ansiutf8 -m 1 "$u"
      done < <(_collect_reality_export_nodes)
      ;;
    *)
      local want="${mode,,}" found=0 kind sni pbk sid remark_base u
      while IFS=$'\t' read -r kind sni pbk sid remark_base; do
        if [[ ${sni,,} == "$want" ]]; then
          u="$(build_vless_uri "$primary_addr" "$sni" "$pbk" "$sid" "$remark_base")"
          printf '%s\n' "${C_BOLD}== 扫码导入（${remark_base} · SNI: ${sni}）==${C_RESET}"
          qrencode -t ansiutf8 -m 1 "$u"
          found=1
          break
        fi
      done < <(_collect_reality_export_nodes)
      (( found )) || die "未找到匹配 “$mode” 的已启用 REALITY 节点（可用：ip / domain / all / 具体 SNI 域名）"
      ;;
  esac
}

# 简洁展示分享链接与已生成文件路径（绝不打印服务端私钥）
print_client_summary() {
  section "客户端连接信息（已全部生成至 $EXPORT_DIR，不含服务端私钥）"
  cat "$EXPORT_DIR/links.txt"
  printf '\n%s\n' "${C_BOLD}已生成的全部客户端配置文件（共 $((1 + ${EXPORT_STEAL_COUNT:-0})) 个 REALITY 节点）：${C_RESET}"
  printf '  · v2rayN / Shadowrocket 分享链接 : %s\n' "$EXPORT_DIR/links.txt"
  printf '  · Base64 批量导入订阅文本        : %s\n' "$EXPORT_DIR/links.b64"
  printf '  · Xray-core 客户端配置（主节点） : %s\n' "$EXPORT_DIR/xray-client.json"
  if (( ${EXPORT_STEAL_COUNT:-0} > 0 )); then
    printf '  · Xray-core 外部大站节点配置     : %s/xray-client-*.json\n' "$EXPORT_DIR"
  fi
  printf '  · Clash Verge / Mihomo YAML      : %s\n' "$EXPORT_DIR/clash-mihomo.yaml"
  printf '  · sing-box / Nekobox JSON        : %s\n' "$EXPORT_DIR/sing-box.json"
  printf '\n%s\n' "${C_DIM}日常管理命令：srd status | srd show | srd qr [all|<sni>] | srd reality list/add/del | srd log -f${C_RESET}"
}
