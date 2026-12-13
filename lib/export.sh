#!/usr/bin/env bash
# lib/export.sh -- 全协议（REALITY 自偷/大站 + Hysteria2 + XHTTP + WS + Trojan + 后量子）
# 全 4 类客户端导出（URI/Base64、Xray JSON、Clash Verge/Mihomo YAML、sing-box JSON）、
# 多用户支持、终端二维码与高熵路径静态聚合订阅发布。
# 严格约束：本模块生成的任何文件与输出均**绝不包含服务端私钥**。
# 依赖：config.sh, lib/common.sh, lib/state.sh

CLIENT_AUTH_FIELD="${CLIENT_AUTH_FIELD:-publicKey}"

url_encode_path() {
  printf '%s' "$1" | sed 's|/|%2F|g'
}

detect_client_auth_field() {
  if [[ ! -x ${XRAY_BIN:-} ]]; then
    CLIENT_AUTH_FIELD='publicKey'
    return 0
  fi
  local field probe_file="${WORK_DIR:-/tmp}/xray-probe.$$.json"
  for field in publicKey password; do
    render_xray_client_json "$probe_file" "${PUBLIC_IP:-127.0.0.1}" "$DOMAIN" "$field" "$PUBLIC_KEY" "$SHORT_ID" "$UUID" "none" "" 18080 18081
    if "$XRAY_BIN" run -test -c "$probe_file" >/dev/null 2>&1; then
      rm -f "$probe_file"
      CLIENT_AUTH_FIELD=$field
      return 0
    fi
  done
  rm -f "$probe_file"
  CLIENT_AUTH_FIELD='publicKey'
}

# 生成 Xray-core 客户端 JSON（支持自定义用户 UUID、可选 mldsa65Verify 与 VLESS Encryption）
render_xray_client_json() { # <输出文件> <server> <sni> <auth_field> <pbk> <sid> <uuid> <vless_enc> <mldsa_verify> <socks> <http>
  local dest=$1 server=$2 sni=$3 auth_field=$4 pbk=$5 sid=$6 u_uuid=$7 vless_enc=$8 mldsa_verify=$9 socks=${10} http=${11}
  jq -n \
    --arg server "$server" --argjson port "$XRAY_PORT" --arg uuid "$u_uuid" \
    --arg enc "$vless_enc" --arg sni "$sni" --arg fp "$XRAY_FINGERPRINT" \
    --arg auth_field "$auth_field" --arg pbk "$pbk" --arg sid "$sid" \
    --arg mldsa_verify "$mldsa_verify" --argjson socks "$socks" --argjson http "$http" '{
      log: { loglevel: "warning" },
      inbounds: [
        { tag: "socks-in", listen: "127.0.0.1", port: $socks, protocol: "socks", settings: { auth: "noauth", udp: true }, sniffing: { enabled: true, destOverride: ["http", "tls"] } },
        { tag: "http-in", listen: "127.0.0.1", port: $http, protocol: "http" }
      ],
      outbounds: [
        {
          tag: "proxy",
          protocol: "vless",
          settings: {
            vnext: [{
              address: $server,
              port: $port,
              users: [{ id: $uuid, encryption: $enc, flow: "xtls-rprx-vision" }]
            }]
          },
          streamSettings: {
            network: "raw",
            security: "reality",
            realitySettings: (
              {
                serverName: $sni,
                fingerprint: $fp,
                ($auth_field): $pbk,
                shortId: $sid,
                spiderX: "/"
              }
              + (if $mldsa_verify != "" then { mldsa65Verify: $mldsa_verify } else {} end)
            )
          }
        },
        { tag: "direct", protocol: "freedom" },
        { tag: "block", protocol: "blackhole" }
      ]
    }' >"$dest"
}

render_xray_xhttp_client_json() { # <输出文件> <server> <sni> <uuid> <path> <socks> <http>
  local dest=$1 server=$2 sni=$3 u_uuid=$4 path=$5 socks=$6 http=$7
  jq -n \
    --arg server "$server" --argjson port "$XRAY_PORT" --arg uuid "$u_uuid" \
    --arg sni "$sni" --arg fp "$XRAY_FINGERPRINT" --arg path "$path" \
    --argjson socks "$socks" --argjson http "$http" '{
      log: { loglevel: "warning" },
      inbounds: [
        { tag: "socks-in", listen: "127.0.0.1", port: $socks, protocol: "socks", settings: { auth: "noauth", udp: true } },
        { tag: "http-in", listen: "127.0.0.1", port: $http, protocol: "http" }
      ],
      outbounds: [
        {
          tag: "proxy",
          protocol: "vless",
          settings: {
            vnext: [{
              address: $server,
              port: $port,
              users: [{ id: $uuid, encryption: "none" }]
            }]
          },
          streamSettings: {
            network: "xhttp",
            security: "tls",
            tlsSettings: { serverName: $sni, fingerprint: $fp, alpn: ["h2", "http/1.1"] },
            xhttpSettings: { path: $path, mode: "auto" }
          }
        },
        { tag: "direct", protocol: "freedom" },
        { tag: "block", protocol: "blackhole" }
      ]
    }' >"$dest"
}

_format_uri_host() {
  if [[ $1 == *:* && $1 != \[*\] ]]; then printf '[%s]' "$1"; else printf '%s' "$1"; fi
}

build_vless_uri() { # <server> <sni> <pbk> <sid> <remark> [uuid] [enc] [pqv]
  local server=$1 sni=$2 pbk=$3 sid=$4 remark=$5
  local u_uuid="${6:-$UUID}" enc="${7:-none}" pqv="${8:-}"
  local host query
  host="$(_format_uri_host "$server")"
  query="encryption=${enc}&flow=xtls-rprx-vision&security=reality&sni=${sni}&fp=${XRAY_FINGERPRINT}&pbk=${pbk}&sid=${sid}&spx=%2F&type=tcp&headerType=none"
  [[ -n $pqv ]] && query+="&pqv=${pqv}"
  printf 'vless://%s@%s:%s?%s#%s\n' "$u_uuid" "$host" "$XRAY_PORT" "$query" "$remark"
}

build_hy2_uri() { # <server> <user> <pass> <remark>
  local host
  host="$(_format_uri_host "$1")"
  printf 'hysteria2://%s:%s@%s:%s/?sni=%s#%s\n' "$2" "$3" "$host" "$HY2_PORT" "$DOMAIN" "$4"
}

build_xhttp_uri() { # <host> <uuid> <path> <remark>
  local ep
  ep="$(url_encode_path "$3")"
  printf 'vless://%s@%s:%s?encryption=none&security=tls&sni=%s&fp=%s&alpn=h2%%2Chttp%%2F1.1&type=xhttp&path=%s&mode=auto#%s\n' \
    "$2" "$1" "$XRAY_PORT" "$1" "$XRAY_FINGERPRINT" "$ep" "$4"
}

build_ws_vless_uri() { # <host> <uuid> <path> <remark>
  local ep
  ep="$(url_encode_path "$3")"
  printf 'vless://%s@%s:%s?encryption=none&security=tls&sni=%s&fp=%s&type=ws&host=%s&path=%s#%s\n' \
    "$2" "$1" "$XRAY_PORT" "$1" "$XRAY_FINGERPRINT" "$1" "$ep" "$4"
}

build_ws_vmess_uri() { # <host> <uuid> <path> <remark>
  local json
  json="$(jq -cn --arg ps "$4" --arg add "$1" --arg port "$XRAY_PORT" --arg id "$2" --arg path "$3" '{
    v: "2", ps: $ps, add: $add, port: $port, id: $id, aid: "0", scy: "auto",
    net: "ws", type: "none", host: $add, path: $path, tls: "tls", sni: $add
  }')"
  printf 'vmess://%s\n' "$(printf '%s' "$json" | base64 -w 0)"
}

build_trojan_ws_uri() { # <host> <pass> <path> <remark>
  local ep
  ep="$(url_encode_path "$3")"
  printf 'trojan://%s@%s:%s?security=tls&sni=%s&type=ws&host=%s&path=%s#%s\n' \
    "$2" "$1" "$XRAY_PORT" "$1" "$1" "$ep" "$4"
}

# 收集所有已启用的 REALITY 节点（TAB：kind\tsni\tpbk\tsid\tremark_base）
_collect_reality_export_nodes() { # [user_sid]
  local user_sid="${1:-$SHORT_ID}"
  if [[ ${ENABLE_REALITY_SELF:-1} == 1 ]]; then
    printf 'self\t%s\t%s\t%s\tReality-Self-%s\n' "$DOMAIN" "$PUBLIC_KEY" "$user_sid" "${DOMAIN%%.*}"
  fi
  if [[ -s ${REALITIES_FILE:-} ]] && command -v jq >/dev/null 2>&1; then
    while IFS=$'\t' read -r sni pbk sid; do
      [[ -n $sni && -n $pbk && -n $sid ]] || continue
      printf 'steal\t%s\t%s\t%s\tReality-%s\n' "$sni" "$pbk" "$sid" "$sni"
    done < <(jq -r '.nodes[] | select(.enabled != false) | [.sni, .public_key, .short_id] | @tsv' "$REALITIES_FILE" 2>/dev/null || true)
  fi
}

# 生成 Clash Verge / Mihomo 全协议 YAML（覆盖 REALITY / Hysteria2 / XHTTP / WS / Trojan）
write_clash_mihomo_yaml() { # <输出文件> <ip_addr> <u_name> <u_uuid> <u_sid> <u_pass>
  local dest=$1 ip_addr=$2 u_name=$3 u_uuid=$4 u_sid=$5 u_pass=$6
  local tmp="$dest.tmp.$$"
  local has_ip_node=0
  if [[ -n $ip_addr && $ip_addr != "$DOMAIN" ]]; then has_ip_node=1; fi
  local prefix="${DOMAIN%%.*}" tls_host="${CDN_DOMAIN:-$DOMAIN}"
  local -a all_names=() primary_names=()
  local kind sni pbk sid remark_base

  {
    cat <<EOF
# Clash Verge / Mihomo (Clash Meta) 全协议配置 —— 由 self_reality_xray_deploy 自动生成（用户：${u_name}）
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
    # 1. REALITY 节点（自偷 + 外部大站；若主自偷启用了后量子则注释提醒，以免破坏标准 Mihomo）
    while IFS=$'\t' read -r kind sni pbk sid remark_base; do
      [[ -n $sni ]] || continue
      if [[ $kind == self && ${PQ_MODE:-none} != none ]]; then
        printf '  # 提示：主自偷 REALITY 已启用后量子（%s），标准版 Mihomo 暂不兼容，已跳过该条目。\n\n' "$PQ_MODE"
        continue
      fi
      if (( has_ip_node )); then
        all_names+=("$remark_base")
        primary_names+=("$remark_base")
        cat <<EOF
  - name: "${remark_base}"
    type: vless
    server: ${ip_addr}
    port: ${XRAY_PORT}
    uuid: ${u_uuid}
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
      (( ! has_ip_node )) && primary_names+=("$dom_name")
      cat <<EOF
  - name: "${dom_name}"
    type: vless
    server: ${DOMAIN}
    port: ${XRAY_PORT}
    uuid: ${u_uuid}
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
    done < <(_collect_reality_export_nodes "$u_sid")

    # 2. Hysteria2
    if [[ ${ENABLE_HY2:-0} == 1 && -n $u_pass ]]; then
      local hy_srv="${ip_addr:-$DOMAIN}" hy_name="Hysteria2-${prefix}"
      all_names+=("$hy_name")
      primary_names+=("$hy_name")
      cat <<EOF
  - name: "${hy_name}"
    type: hysteria2
    server: ${hy_srv}
    port: ${HY2_PORT}
    password: "${u_name}:${u_pass}"
    sni: ${DOMAIN}
    udp: true

EOF
    fi

    # 3. VLESS + XHTTP + TLS
    if [[ ${ENABLE_XHTTP:-0} == 1 && -n ${XHTTP_PATH:-} ]]; then
      local xh_name="VLESS-XHTTP-${prefix}"
      all_names+=("$xh_name")
      primary_names+=("$xh_name")
      cat <<EOF
  - name: "${xh_name}"
    type: vless
    server: ${tls_host}
    port: ${XRAY_PORT}
    uuid: ${u_uuid}
    network: xhttp
    tls: true
    udp: true
    servername: ${tls_host}
    client-fingerprint: ${XRAY_FINGERPRINT}
    xhttp-opts:
      path: "${XHTTP_PATH}"
      mode: auto

EOF
    fi

    # 4. VLESS / VMess + WebSocket + TLS
    if [[ ${WS_MODE:-none} == vless && -n ${WS_PATH:-} ]]; then
      local ws_name="VLESS-WS-${prefix}"
      all_names+=("$ws_name")
      primary_names+=("$ws_name")
      cat <<EOF
  - name: "${ws_name}"
    type: vless
    server: ${tls_host}
    port: ${XRAY_PORT}
    uuid: ${u_uuid}
    network: ws
    tls: true
    udp: true
    servername: ${tls_host}
    client-fingerprint: ${XRAY_FINGERPRINT}
    ws-opts:
      path: "${WS_PATH}"
      headers:
        Host: ${tls_host}

EOF
    elif [[ ${WS_MODE:-none} == vmess && -n ${WS_PATH:-} ]]; then
      local ws_name="VMess-WS-${prefix}"
      all_names+=("$ws_name")
      primary_names+=("$ws_name")
      cat <<EOF
  - name: "${ws_name}"
    type: vmess
    server: ${tls_host}
    port: ${XRAY_PORT}
    uuid: ${u_uuid}
    alterId: 0
    cipher: auto
    network: ws
    tls: true
    udp: true
    servername: ${tls_host}
    client-fingerprint: ${XRAY_FINGERPRINT}
    ws-opts:
      path: "${WS_PATH}"
      headers:
        Host: ${tls_host}

EOF
    fi

    # 5. Trojan + WebSocket + TLS
    if [[ ${ENABLE_TROJAN:-0} == 1 && -n ${TROJAN_PATH:-} && -n $u_pass ]]; then
      local tj_name="Trojan-WS-${prefix}"
      all_names+=("$tj_name")
      primary_names+=("$tj_name")
      cat <<EOF
  - name: "${tj_name}"
    type: trojan
    server: ${tls_host}
    port: ${XRAY_PORT}
    password: "${u_pass}"
    network: ws
    sni: ${tls_host}
    udp: true
    ws-opts:
      path: "${TROJAN_PATH}"
      headers:
        Host: ${tls_host}

EOF
    fi

    cat <<'EOF'
proxy-groups:
  - name: Proxy
    type: select
    proxies:
EOF
    if ((${#primary_names[@]} > 0)); then
      printf '      - Auto\n'
    fi
    local n
    for n in "${all_names[@]}"; do
      printf '      - "%s"\n' "$n"
    done
    cat <<'EOF'
      - DIRECT
EOF
    if ((${#primary_names[@]} > 0)); then
      cat <<'EOF'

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
    fi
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

# 生成 sing-box / Nekobox 全兼容协议 JSON
write_singbox_json() { # <输出文件> <primary_addr> <u_name> <u_uuid> <u_sid> <u_pass>
  local dest=$1 primary_addr=$2 u_name=$3 u_uuid=$4 u_sid=$5 u_pass=$6
  local tmp="$dest.tmp.$$"
  local realities_json='{"nodes":[]}' tls_host="${CDN_DOMAIN:-$DOMAIN}" prefix="${DOMAIN%%.*}"
  [[ -s ${REALITIES_FILE:-} ]] && realities_json="$(cat "$REALITIES_FILE")"

  jq -n \
    --arg server "$primary_addr" --arg domain "$DOMAIN" --arg tls_host "$tls_host" --arg prefix "$prefix" \
    --argjson port "$XRAY_PORT" --argjson hy2_port "$HY2_PORT" \
    --arg uname "$u_name" --arg uuid "$u_uuid" --arg sid "$u_sid" --arg pass "$u_pass" \
    --arg fp "$XRAY_FINGERPRINT" --arg pbk "$PUBLIC_KEY" \
    --argjson enable_self "${ENABLE_REALITY_SELF:-1}" --arg pq_mode "${PQ_MODE:-none}" \
    --argjson enable_hy2 "${ENABLE_HY2:-0}" \
    --arg ws_mode "${WS_MODE:-none}" --arg ws_path "${WS_PATH:-}" \
    --argjson enable_trojan "${ENABLE_TROJAN:-0}" --arg trojan_path "${TROJAN_PATH:-}" \
    --argjson realities "$realities_json" '
    (
      (if $enable_self == 1 and $pq_mode == "none" then [{
        type: "vless",
        tag: ("Reality-Self-" + $prefix),
        server: $server,
        server_port: $port,
        uuid: $uuid,
        flow: "xtls-rprx-vision",
        tls: {
          enabled: true, server_name: $domain,
          utls: { enabled: true, fingerprint: $fp },
          reality: { enabled: true, public_key: $pbk, short_id: $sid }
        }
      }] else [] end)
      + (
        ($realities.nodes // []) | map(select(.enabled != false)) | map({
          type: "vless",
          tag: ("Reality-" + .sni),
          server: $server,
          server_port: $port,
          uuid: $uuid,
          flow: "xtls-rprx-vision",
          tls: {
            enabled: true, server_name: .sni,
            utls: { enabled: true, fingerprint: $fp },
            reality: { enabled: true, public_key: .public_key, short_id: .short_id }
          }
        })
      )
      + (if $enable_hy2 == 1 and $pass != "" then [{
        type: "hysteria2",
        tag: ("Hysteria2-" + $prefix),
        server: $server,
        server_port: $hy2_port,
        password: ($uname + ":" + $pass),
        tls: { enabled: true, server_name: $domain }
      }] else [] end)
      + (if ($ws_mode == "vless" or $ws_mode == "vmess") and $ws_path != "" then [{
        type: $ws_mode,
        tag: (($ws_mode | ascii_upcase) + "-WS-" + $prefix),
        server: $tls_host,
        server_port: $port,
        uuid: $uuid,
        tls: { enabled: true, server_name: $tls_host, utls: { enabled: true, fingerprint: $fp } },
        transport: { type: "ws", path: $ws_path, headers: { Host: $tls_host } }
      }] else [] end)
      + (if $enable_trojan == 1 and $trojan_path != "" and $pass != "" then [{
        type: "trojan",
        tag: ("Trojan-WS-" + $prefix),
        server: $tls_host,
        server_port: $port,
        password: $pass,
        tls: { enabled: true, server_name: $tls_host, utls: { enabled: true, fingerprint: $fp } },
        transport: { type: "ws", path: $trojan_path, headers: { Host: $tls_host } }
      }] else [] end)
    ) as $proxy_outbounds |
    ($proxy_outbounds | map(.tag)) as $tags |
    {
      log: { level: "warn" },
      inbounds: [{ type: "mixed", tag: "mixed-in", listen: "127.0.0.1", listen_port: 2080 }],
      outbounds: (
        (if ($tags | length) > 0 then [
          { type: "selector", tag: "Proxy", outbounds: (["Auto"] + $tags + ["direct"]), default: $tags[0] },
          { type: "urltest", tag: "Auto", outbounds: $tags, url: "https://www.gstatic.com/generate_204", interval: "5m", tolerance: 50 }
        ] else [
          { type: "selector", tag: "Proxy", outbounds: ["direct"], default: "direct" }
        ] end)
        + $proxy_outbounds
        + [{ type: "direct", tag: "direct" }]
      ),
      route: {
        final: "Proxy",
        rules: [{ ip_is_private: true, outbound: "direct" }]
      }
    }
  ' >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$dest"
}

# 为指定用户生成全部客户端文件到对应目录（default → $EXPORT_DIR；其他用户 → $EXPORT_DIR/users/<name>）
generate_user_exports() { # generate_user_exports <user_name> <ip_addr>
  local u_name=$1 ip_addr=$2
  local rec name u_uuid u_sid u_pass out_dir
  rec="$(get_user_record "$u_name")"
  [[ -n $rec ]] || die "找不到用户：$u_name"
  IFS=$'\t' read -r name u_uuid u_sid u_pass <<<"$rec"

  if [[ $u_name == default ]]; then
    out_dir="$EXPORT_DIR"
  else
    out_dir="$EXPORT_DIR/users/$u_name"
  fi
  [[ -d $out_dir ]] || install -d -m 700 "$out_dir"
  rm -f "$out_dir"/xray-client-*.json

  local primary_addr="${ip_addr:-$DOMAIN}" tls_host="${CDN_DOMAIN:-$DOMAIN}" prefix="${DOMAIN%%.*}"
  local pq_enc='none' pq_verify=''
  if [[ ${PQ_MODE:-none} == mldsa65 ]]; then
    pq_verify="$(pq_key_field mldsa65_verify)"
  elif [[ ${PQ_MODE:-none} == vlessenc ]]; then
    pq_enc="$(pq_key_field vless_encryption)"
    [[ -n $pq_enc ]] || pq_enc='none'
  fi

  local tmp_links="$out_dir/links.txt.tmp.$$"
  local tmp_raw_uris="$out_dir/uris.raw.$$"
  : >"$tmp_raw_uris"

  local primary_uri='' primary_dom_uri='' steal_cnt=0 total_nodes=0

  {
    echo "# self_reality_xray_deploy 客户端分享链接（用户：${u_name}，不含服务端私钥）"
    echo "# 生成时间：$(date -u +%Y-%m-%dT%H:%M:%SZ) | 主域名：$DOMAIN${CDN_DOMAIN:+ | CDN子域名：$CDN_DOMAIN} | 入口端口：$XRAY_PORT"

    # 1. REALITY 节点（自偷 + 外部大站）
    local kind sni pbk sid remark_base u_ip u_dom slug
    while IFS=$'\t' read -r kind sni pbk sid remark_base; do
      [[ -n $sni ]] || continue
      total_nodes=$((total_nodes + 1))
      if [[ $kind == self ]]; then
        u_ip="$(build_vless_uri "$primary_addr" "$sni" "$pbk" "$sid" "$remark_base" "$u_uuid" "$pq_enc" "$pq_verify")"
        u_dom="$(build_vless_uri "$DOMAIN" "$sni" "$pbk" "$sid" "${remark_base}-domain" "$u_uuid" "$pq_enc" "$pq_verify")"
        primary_uri="$u_ip"
        primary_dom_uri="$u_dom"
        printf '%s\n%s\n' "$u_ip" "$u_dom" >>"$tmp_raw_uris"
        echo
        echo "# === [主力 · 自偷 REALITY] SNI: $sni${PQ_MODE:+ (PQ: $PQ_MODE)} ==="
        echo "$u_ip"
        echo "$u_dom"
        if command -v jq >/dev/null 2>&1; then
          render_xray_client_json "$out_dir/xray-client.json" "$primary_addr" "$sni" "$CLIENT_AUTH_FIELD" "$pbk" "$sid" "$u_uuid" "$pq_enc" "$pq_verify" 10808 10809
          chmod 600 "$out_dir/xray-client.json"
        fi
      else
        steal_cnt=$((steal_cnt + 1))
        slug="$(sni_to_slug "$sni")"
        u_ip="$(build_vless_uri "$primary_addr" "$sni" "$pbk" "$sid" "$remark_base" "$u_uuid" "none" "")"
        u_dom="$(build_vless_uri "$DOMAIN" "$sni" "$pbk" "$sid" "${remark_base}-domain" "$u_uuid" "none" "")"
        [[ -z $primary_uri ]] && primary_uri="$u_ip" && primary_dom_uri="$u_dom"
        printf '%s\n%s\n' "$u_ip" "$u_dom" >>"$tmp_raw_uris"
        echo
        echo "# === [外部大站 REALITY #${steal_cnt}] SNI: $sni（共用 TCP $XRAY_PORT）==="
        echo "$u_ip"
        echo "$u_dom"
        if command -v jq >/dev/null 2>&1; then
          render_xray_client_json "$out_dir/xray-client-${slug}.json" "$primary_addr" "$sni" "$CLIENT_AUTH_FIELD" "$pbk" "$sid" "$u_uuid" "none" "" 10808 10809
          chmod 600 "$out_dir/xray-client-${slug}.json"
        fi
      fi
    done < <(_collect_reality_export_nodes "$u_sid")

    # 2. Hysteria2
    if [[ ${ENABLE_HY2:-0} == 1 && -n $u_pass ]]; then
      total_nodes=$((total_nodes + 1))
      local hy_ip hy_dom
      hy_ip="$(build_hy2_uri "$primary_addr" "$u_name" "$u_pass" "Hysteria2-${prefix}")"
      hy_dom="$(build_hy2_uri "$DOMAIN" "$u_name" "$u_pass" "Hysteria2-${prefix}-domain")"
      [[ -z $primary_uri ]] && primary_uri="$hy_ip" && primary_dom_uri="$hy_dom"
      printf '%s\n' "$hy_ip" >>"$tmp_raw_uris"
      echo
      echo "# === [Hysteria2 · UDP $HY2_PORT 晚高峰抗丢包提速] ==="
      echo "$hy_ip"
      if [[ $primary_addr != "$DOMAIN" ]]; then
        printf '%s\n' "$hy_dom" >>"$tmp_raw_uris"
        echo "$hy_dom"
      fi
    fi

    # 3. VLESS + XHTTP + TLS
    if [[ ${ENABLE_XHTTP:-0} == 1 && -n ${XHTTP_PATH:-} ]]; then
      total_nodes=$((total_nodes + 1))
      local xh_uri
      xh_uri="$(build_xhttp_uri "$tls_host" "$u_uuid" "$XHTTP_PATH" "VLESS-XHTTP-${prefix}")"
      [[ -z $primary_uri ]] && primary_uri="$xh_uri" && primary_dom_uri="$xh_uri"
      printf '%s\n' "$xh_uri" >>"$tmp_raw_uris"
      echo
      echo "# === [VLESS + XHTTP + TLS（支持过 Cloudflare CDN）] Host: $tls_host ==="
      echo "$xh_uri"
      if command -v jq >/dev/null 2>&1; then
        render_xray_xhttp_client_json "$out_dir/xray-client-xhttp.json" "$tls_host" "$tls_host" "$u_uuid" "$XHTTP_PATH" 10808 10809
        chmod 600 "$out_dir/xray-client-xhttp.json"
      fi
    fi

    # 4. VLESS / VMess + WS + TLS
    if [[ ${WS_MODE:-none} == vless && -n ${WS_PATH:-} ]]; then
      total_nodes=$((total_nodes + 1))
      local ws_uri
      ws_uri="$(build_ws_vless_uri "$tls_host" "$u_uuid" "$WS_PATH" "VLESS-WS-${prefix}")"
      [[ -z $primary_uri ]] && primary_uri="$ws_uri" && primary_dom_uri="$ws_uri"
      printf '%s\n' "$ws_uri" >>"$tmp_raw_uris"
      echo
      echo "# === [VLESS + WebSocket + TLS（CDN 兼容）] Host: $tls_host ==="
      echo "$ws_uri"
    elif [[ ${WS_MODE:-none} == vmess && -n ${WS_PATH:-} ]]; then
      total_nodes=$((total_nodes + 1))
      local vm_uri
      vm_uri="$(build_ws_vmess_uri "$tls_host" "$u_uuid" "$WS_PATH" "VMess-WS-${prefix}")"
      [[ -z $primary_uri ]] && primary_uri="$vm_uri" && primary_dom_uri="$vm_uri"
      printf '%s\n' "$vm_uri" >>"$tmp_raw_uris"
      echo
      echo "# === [VMess + WebSocket + TLS（CDN 兼容）] Host: $tls_host ==="
      echo "$vm_uri"
    fi

    # 5. Trojan + WS + TLS
    if [[ ${ENABLE_TROJAN:-0} == 1 && -n ${TROJAN_PATH:-} && -n $u_pass ]]; then
      total_nodes=$((total_nodes + 1))
      local tj_uri
      tj_uri="$(build_trojan_ws_uri "$tls_host" "$u_pass" "$TROJAN_PATH" "Trojan-WS-${prefix}")"
      [[ -z $primary_uri ]] && primary_uri="$tj_uri" && primary_dom_uri="$tj_uri"
      printf '%s\n' "$tj_uri" >>"$tmp_raw_uris"
      echo
      echo "# === [Trojan + WebSocket + TLS（CDN 兼容）] Host: $tls_host ==="
      echo "$tj_uri"
    fi
  } >"$tmp_links"
  chmod 600 "$tmp_links"
  mv -f "$tmp_links" "$out_dir/links.txt"

  local tmp_b64="$out_dir/links.b64.tmp.$$"
  base64 -w 0 <"$tmp_raw_uris" >"$tmp_b64"
  printf '\n' >>"$tmp_b64"
  chmod 600 "$tmp_b64"
  mv -f "$tmp_b64" "$out_dir/links.b64"
  rm -f "$tmp_raw_uris"

  write_clash_mihomo_yaml "$out_dir/clash-mihomo.yaml" "$ip_addr" "$u_name" "$u_uuid" "$u_sid" "$u_pass"
  if command -v jq >/dev/null 2>&1; then
    write_singbox_json "$out_dir/sing-box.json" "$primary_addr" "$u_name" "$u_uuid" "$u_sid" "$u_pass"
  fi

  if [[ $u_name == default ]]; then
    EXPORT_URI_IP="$primary_uri"
    EXPORT_URI_DOMAIN="$primary_dom_uri"
    EXPORT_STEAL_COUNT="$steal_cnt"
    EXPORT_TOTAL_NODES="$total_nodes"
  fi
}

# 将全部用户的客户端配置同步发布到高熵路径静态订阅目录（不含任何私钥）
publish_static_subscriptions() {
  if [[ ${ENABLE_SUB:-0} != 1 || -z ${SUB_TOKEN:-} ]]; then
    rm -rf "$SUB_WEB_DIR"
    return 0
  fi

  install -d -m 755 -o root -g root "$SUB_WEB_DIR"
  find "$SUB_WEB_DIR" -mindepth 1 -delete

  # default 用户挂在根路径 /<SUB_TOKEN>/
  install -m 644 "$EXPORT_DIR/links.b64" "$SUB_WEB_DIR/sub.txt"
  install -m 644 "$EXPORT_DIR/clash-mihomo.yaml" "$SUB_WEB_DIR/clash.yaml"
  [[ -f $EXPORT_DIR/sing-box.json ]] && install -m 644 "$EXPORT_DIR/sing-box.json" "$SUB_WEB_DIR/sing-box.json"

  # 其余多用户挂在 /<SUB_TOKEN>/<username>/
  if [[ -s $USERS_FILE ]] && command -v jq >/dev/null 2>&1; then
    local uname udir
    while IFS= read -r uname; do
      [[ -n $uname && $uname != default ]] || continue
      udir="$EXPORT_DIR/users/$uname"
      if [[ -d $udir ]]; then
        install -d -m 755 "$SUB_WEB_DIR/$uname"
        install -m 644 "$udir/links.b64" "$SUB_WEB_DIR/$uname/sub.txt"
        install -m 644 "$udir/clash-mihomo.yaml" "$SUB_WEB_DIR/$uname/clash.yaml"
        [[ -f $udir/sing-box.json ]] && install -m 644 "$udir/sing-box.json" "$SUB_WEB_DIR/$uname/sing-box.json"
      fi
    done < <(jq -r '.users[].name' "$USERS_FILE" 2>/dev/null || true)
  fi
}

# 刷新所有用户的全套客户端导出（并同步静态订阅）
generate_all_client_exports() {
  local ip_addr="${PUBLIC_IP:-}"
  [[ -n $ip_addr ]] || ip_addr="$(public_ipv4)"
  detect_client_auth_field

  # 清理已删除用户的旧导出目录
  if [[ -d $EXPORT_DIR/users ]]; then
    rm -rf "$EXPORT_DIR/users"
  fi

  generate_user_exports default "$ip_addr"

  if [[ -s $USERS_FILE ]] && command -v jq >/dev/null 2>&1; then
    local uname
    while IFS= read -r uname; do
      [[ -n $uname && $uname != default ]] || continue
      generate_user_exports "$uname" "$ip_addr"
    done < <(jq -r '.users[].name' "$USERS_FILE" 2>/dev/null || true)
  fi

  publish_static_subscriptions
}

# 安全渲染单个终端二维码（避免后量子超长链接撑爆屏幕）
_render_one_qr() { # _render_one_qr <标题> <uri>
  local title=$1 uri=$2
  printf '\n%s\n' "${C_BOLD}== ${title} ==${C_RESET}"
  if (( ${#uri} > 1200 )); then
    warn "该节点链接长度 ${#uri} 字符（含后量子长密钥），超出手机清晰扫码阈值；请直接复制链接或使用 xray-client.json。"
    printf '%s\n' "$uri"
    return 0
  fi
  qrencode -t ansiutf8 -m 1 "$uri"
}

print_qr_codes() { # print_qr_codes [ip|domain|all|<关键词>] [user=default]
  local mode="${1:-ip}" u_name="${2:-default}"
  local out_dir="$EXPORT_DIR"
  [[ $u_name != default ]] && out_dir="$EXPORT_DIR/users/$u_name"
  [[ -f $out_dir/links.txt ]] || die "找不到用户 $u_name 的导出链接文件"

  if ! command -v qrencode >/dev/null 2>&1; then
    warn "未安装 qrencode，无法在终端渲染二维码（可执行 apt-get install -y qrencode 安装）。"
    cat "$out_dir/links.txt"
    return 0
  fi

  local -a uris=()
  mapfile -t uris < <(grep -E '^(vless|vmess|trojan|hysteria2)://' "$out_dir/links.txt" || true)
  ((${#uris[@]} > 0)) || die "未找到可用的节点链接"

  case $mode in
    ip | self)
      _render_one_qr "扫码导入（主力节点 · 用户 ${u_name}）" "${uris[0]}"
      if ((${#uris[@]} > 1)); then
        printf '%s\n' "${C_DIM}提示：当前共有 ${#uris[@]} 条可用链接，运行 “${CLI_NAME} qr all” 或 “${CLI_NAME} qr <关键词>” 查看其余二维码。${C_RESET}"
      fi
      ;;
    domain)
      local dom_u
      dom_u="$(printf '%s\n' "${uris[@]}" | grep -E -- '-domain$' | head -n 1 || true)"
      _render_one_qr "扫码导入（域名版 · 用户 ${u_name}）" "${dom_u:-${uris[0]}}"
      ;;
    all)
      local u tag
      for u in "${uris[@]}"; do
        tag="${u##*#}"
        [[ $u == vmess://* ]] && tag="VMess-WS"
        _render_one_qr "扫码导入（${tag}）" "$u"
      done
      ;;
    *)
      local u matched=0 want="${mode,,}" tag
      for u in "${uris[@]}"; do
        if [[ ${u,,} == *"$want"* ]]; then
          tag="${u##*#}"
          [[ $u == vmess://* ]] && tag="VMess-WS"
          _render_one_qr "扫码导入（${tag}）" "$u"
          matched=1
          break
        fi
      done
      (( matched )) || die "未找到包含 “$mode” 的节点链接（可用：ip / domain / all / 协议或 SNI 关键词）"
      ;;
  esac
}

print_subscription_urls() { # print_subscription_urls [user=default]
  local u_name="${1:-default}"
  if [[ ${ENABLE_SUB:-0} != 1 || -z ${SUB_TOKEN:-} ]]; then
    log "静态聚合订阅未开启（可运行 “${CLI_NAME} sub on” 开启）"
    return 0
  fi
  local base="https://${TLS_HOST}${HTTPS_PORT_SUFFIX}/${SUB_TOKEN}"
  [[ $u_name != default ]] && base="${base}/${u_name}"
  printf '\n%s\n' "${C_BOLD}静态聚合订阅地址（用户：${u_name}，客户端直接粘贴订阅，不含私钥）：${C_RESET}"
  printf '  · v2rayN / Shadowrocket (Base64) : %s/sub.txt\n' "$base"
  printf '  · Clash Verge / Mihomo (YAML)    : %s/clash.yaml\n' "$base"
  printf '  · sing-box / Nekobox (JSON)      : %s/sing-box.json\n' "$base"
}

print_client_summary() { # print_client_summary [user=default]
  local u_name="${1:-default}"
  local out_dir="$EXPORT_DIR"
  [[ $u_name != default ]] && out_dir="$EXPORT_DIR/users/$u_name"

  section "客户端连接信息（用户：${u_name}，保存至 ${out_dir}，不含服务端私钥）"
  cat "$out_dir/links.txt"
  printf '\n%s\n' "${C_BOLD}已生成的全部客户端配置文件：${C_RESET}"
  printf '  · v2rayN / Shadowrocket 分享链接 : %s/links.txt\n' "$out_dir"
  printf '  · Base64 批量导入订阅文本        : %s/links.b64\n' "$out_dir"
  [[ -f $out_dir/xray-client.json ]] && printf '  · Xray-core 客户端配置（主节点） : %s/xray-client.json\n' "$out_dir"
  [[ -f $out_dir/xray-client-xhttp.json ]] && printf '  · Xray-core XHTTP 客户端配置     : %s/xray-client-xhttp.json\n' "$out_dir"
  printf '  · Clash Verge / Mihomo YAML      : %s/clash-mihomo.yaml\n' "$out_dir"
  printf '  · sing-box / Nekobox JSON        : %s/sing-box.json\n' "$out_dir"
  print_subscription_urls "$u_name"
  printf '\n%s\n' "${C_DIM}日常管理：srd status | srd show | srd qr all | srd user list | srd reality list | srd proto list | srd site | srd sub url | srd log -f${C_RESET}"
}
