#!/usr/bin/env bash
# lib/export.sh -- 基于 nodes.json 的全协议全 4 类客户端导出（URI/Base64、Xray JSON、
# Clash Verge/Mihomo YAML、sing-box JSON）、多用户支持、终端二维码与高熵路径静态聚合订阅发布。
# 严格约束：本模块生成的任何文件与输出均**绝不包含服务端私钥**。
# 依赖：config.sh, lib/common.sh, lib/state.sh, lib/nodes.sh

CLIENT_AUTH_FIELD="${CLIENT_AUTH_FIELD:-publicKey}"

url_encode_path() {
  printf '%s' "$1" | sed 's|/|%2F|g'
}

_format_uri_host() {
  if [[ $1 == *:* && $1 != \[*\] ]]; then printf '[%s]' "$1"; else printf '%s' "$1"; fi
}

# 生成唯一、可读的客户端节点显示名称（支持可选全局 NODE_NAME_PREFIX 别名头，保证在各客户端中绝不重名）
_node_remark_base() { # <id> <proto> <transport> <security> <feature> <sni> [pub_port=0] [engine=""]
  local id=$1 proto=$2 transport=$3 security=$4 feature=$5 sni=$6 pub_port="${7:-0}" engine="${8:-}"
  local prefix="${DOMAIN%%.*}" pq_sfx='' port_sfx='' eng_sfx='' tr_tag='' head_pfx=''
  local user_pfx="${NODE_NAME_PREFIX:-}"
  user_pfx="${user_pfx%-}"
  [[ -n $user_pfx ]] && head_pfx="${user_pfx}-"
  [[ $feature == *vlessenc* || $feature == *mldsa65* ]] && pq_sfx='-PQ'
  if (( pub_port > 0 )); then port_sfx="-P${pub_port}"; fi
  [[ $engine == sing-box && $proto == vless ]] && eng_sfx='-SB'

  case $proto in
    hysteria2)
      printf '%sHysteria2-%s\n' "$head_pfx" "$prefix"
      return 0
      ;;
    tuic)
      printf '%sTUIC5-%s-%s%s\n' "$head_pfx" "$prefix" "$id" "$port_sfx"
      return 0
      ;;
    anytls)
      printf '%sAnyTLS-%s-%s%s\n' "$head_pfx" "${sni%%.*}" "$id" "$port_sfx"
      return 0
      ;;
    shadowtls)
      printf '%sShadowTLS-%s-%s%s\n' "$head_pfx" "$sni" "$id" "$port_sfx"
      return 0
      ;;
  esac

  case $transport in
    tcp) tr_tag='TCP' ;;
    xhttp) tr_tag='XHTTP' ;;
    ws) tr_tag='WS' ;;
    grpc) tr_tag='gRPC' ;;
    *) tr_tag="${transport^^}" ;;
  esac

  case $security in
    reality-self)
      if [[ $transport == tcp ]]; then
        printf '%sReality-Self-%s%s%s%s\n' "$head_pfx" "$prefix" "$eng_sfx" "$pq_sfx" "$port_sfx"
      else
        printf '%sReality-Self-%s-%s%s%s%s\n' "$head_pfx" "$tr_tag" "$prefix" "$eng_sfx" "$pq_sfx" "$port_sfx"
      fi
      ;;
    reality-steal)
      if [[ $transport == tcp ]]; then
        printf '%sReality-%s%s%s%s\n' "$head_pfx" "$sni" "$eng_sfx" "$pq_sfx" "$port_sfx"
      else
        printf '%sReality-%s-%s%s%s%s\n' "$head_pfx" "$tr_tag" "$sni" "$eng_sfx" "$pq_sfx" "$port_sfx"
      fi
      ;;
    *)
      local p_tag
      case $proto in
        vless) p_tag='VLESS' ;;
        vmess) p_tag='VMess' ;;
        trojan) p_tag='Trojan' ;;
        *) p_tag="${proto^^}" ;;
      esac
      printf '%s%s-%s-%s-%s%s%s\n' "$head_pfx" "$p_tag" "$tr_tag" "$prefix" "$id" "$pq_sfx" "$port_sfx"
      ;;
  esac
}

# 通用 Xray-core 客户端 JSON 渲染器（覆盖全部合法组合与单 443 / 独立端口）
render_xray_node_client_json() {
  # <dest> <server> <eff_port> <proto> <transport> <security> <feature> <sni> <path> <auth_field> <pbk> <sid> <uuid> <pass> <vless_enc> <mldsa_verify> <socks> <http>
  local dest=$1 server=$2 eff_port=$3 proto=$4 transport=$5 security=$6 feature=$7 sni=$8 path=$9
  local auth_field=${10} pbk=${11} sid=${12} u_uuid=${13} u_pass=${14} vless_enc=${15} mldsa_verify=${16} socks=${17} http=${18}

  local net=$transport
  [[ $net == tcp ]] && net='raw'
  local enc='none'
  if [[ $proto == vless && $feature == *vlessenc* && -n $vless_enc ]]; then
    enc="$vless_enc"
  fi
  local pqv=''
  if [[ $feature == *mldsa65* && -n $mldsa_verify ]]; then
    pqv="$mldsa_verify"
  fi

  jq -n \
    --arg server "$server" --argjson port "$eff_port" \
    --arg proto "$proto" --arg transport "$transport" --arg net "$net" \
    --arg security "$security" --arg feature "$feature" \
    --arg sni "$sni" --arg path "$path" --arg fp "$XRAY_FINGERPRINT" \
    --arg auth_field "$auth_field" --arg pbk "$pbk" --arg sid "$sid" \
    --arg uuid "$u_uuid" --arg pass "$u_pass" --arg enc "$enc" --arg pqv "$pqv" \
    --argjson socks "$socks" --argjson http "$http" '
    ($security == "reality-self" or $security == "reality-steal") as $is_reality |
    (
      if $proto == "vless" then {
        vnext: [{
          address: $server,
          port: $port,
          users: [(
            { id: $uuid, encryption: $enc }
            + (if ($feature | test("vision")) then { flow: "xtls-rprx-vision" } else {} end)
          )]
        }]
      }
      elif $proto == "vmess" then {
        vnext: [{
          address: $server,
          port: $port,
          users: [{ id: $uuid, security: "auto" }]
        }]
      }
      else {
        servers: [{
          address: $server,
          port: $port,
          password: $pass
        }]
      }
      end
    ) as $out_settings |
    (
      if $transport == "grpc" then ["h2"]
      elif ($transport == "ws" or $transport == "tcp") then ["http/1.1"]
      else ["h2", "http/1.1"]
      end
    ) as $alpn |
    (
      {
        network: $net,
        security: (if $is_reality then "reality" else "tls" end)
      }
      + (if $is_reality then {
          realitySettings: (
            {
              serverName: $sni,
              fingerprint: $fp,
              ($auth_field): $pbk,
              shortId: $sid,
              spiderX: "/"
            }
            + (if $pqv != "" then { mldsa65Verify: $pqv } else {} end)
          )
        } else {
          tlsSettings: {
            serverName: $sni,
            fingerprint: $fp,
            alpn: $alpn
          }
        } end)
      + (if $transport == "xhttp" then { xhttpSettings: { path: $path, mode: "auto" } } else {} end)
      + (if $transport == "ws" then { wsSettings: { path: $path, headers: { Host: $sni } } } else {} end)
      + (if $transport == "grpc" then { grpcSettings: { serviceName: $path } } else {} end)
    ) as $stream |
    {
      log: { loglevel: "warning" },
      inbounds: [
        { tag: "socks-in", listen: "127.0.0.1", port: $socks, protocol: "socks", settings: { auth: "noauth", udp: true }, sniffing: { enabled: true, destOverride: ["http", "tls"] } },
        { tag: "http-in", listen: "127.0.0.1", port: $http, protocol: "http" }
      ],
      outbounds: [
        {
          tag: "proxy",
          protocol: $proto,
          settings: $out_settings,
          streamSettings: $stream
        },
        { tag: "direct", protocol: "freedom" },
        { tag: "block", protocol: "blackhole" }
      ]
    }
  ' >"$dest"
}

detect_client_auth_field() {
  if [[ ! -x ${XRAY_BIN:-} ]] || ! command -v jq >/dev/null 2>&1; then
    CLIENT_AUTH_FIELD='publicKey'
    return 0
  fi
  local field probe_file="${WORK_DIR:-/tmp}/xray-probe.$$.json"
  for field in publicKey password; do
    render_xray_node_client_json "$probe_file" "${PUBLIC_IP:-127.0.0.1}" "$XRAY_PORT" vless tcp reality-self vision "$DOMAIN" "" \
      "$field" "$PUBLIC_KEY" "$SHORT_ID" "$UUID" "" "none" "" 18080 18081
    if "$XRAY_BIN" run -test -c "$probe_file" >/dev/null 2>&1; then
      rm -f "$probe_file"
      CLIENT_AUTH_FIELD=$field
      return 0
    fi
  done
  rm -f "$probe_file"
  CLIENT_AUTH_FIELD='publicKey'
}

# 渲染单节点 sing-box 客户端测试 JSON（供 verify.sh 对 AnyTLS / TUIC v5 / ShadowTLS v3 / sing-box REALITY 实测 E2E）
render_singbox_node_e2e_json() {
  # <dest> <server> <eff_port> <proto> <transport> <security> <feature> <sni> <path> <pbk> <sid> <u_uuid> <u_pass> <ss_key> <socks>
  local dest=$1 server=$2 eff_port=$3 proto=$4 transport=$5 security=$6 feature=$7 sni=$8 path=$9
  local pbk=${10} sid=${11} u_uuid=${12} u_pass=${13} ss_key=${14} socks=${15}

  jq -n \
    --arg server "$server" --argjson port "$eff_port" \
    --arg proto "$proto" --arg transport "$transport" --arg security "$security" --arg feature "$feature" \
    --arg sni "$sni" --arg path "$path" --arg fp "$XRAY_FINGERPRINT" \
    --arg pbk "$pbk" --arg sid "$sid" --arg uuid "$u_uuid" --arg pass "$u_pass" --arg ss_key "$ss_key" \
    --argjson socks "$socks" '
    (
      if $proto == "anytls" then [{
        type: "anytls",
        tag: "proxy",
        server: $server,
        server_port: $port,
        password: $pass,
        tls: {
          enabled: true,
          server_name: $sni,
          utls: { enabled: true, fingerprint: $fp }
        }
      }]
      elif $proto == "tuic" then [{
        type: "tuic",
        tag: "proxy",
        server: $server,
        server_port: $port,
        uuid: $uuid,
        password: $pass,
        congestion_control: "bbr",
        udp_relay_mode: "native",
        tls: {
          enabled: true,
          server_name: $sni,
          alpn: ["h3"]
        }
      }]
      elif $proto == "shadowtls" then [
        {
          type: "shadowsocks",
          tag: "proxy",
          method: "2022-blake3-aes-128-gcm",
          password: $ss_key,
          detour: "st-out"
        },
        {
          type: "shadowtls",
          tag: "st-out",
          server: $server,
          server_port: $port,
          version: 3,
          password: $pass,
          tls: {
            enabled: true,
            server_name: $sni,
            utls: { enabled: true, fingerprint: $fp }
          }
        }
      ]
      else [(
        {
          type: "vless",
          tag: "proxy",
          server: $server,
          server_port: $port,
          uuid: $uuid,
          tls: {
            enabled: true,
            server_name: $sni,
            utls: { enabled: true, fingerprint: $fp },
            reality: { enabled: true, public_key: $pbk, short_id: $sid }
          }
        }
        + (if ($feature | test("vision")) then { flow: "xtls-rprx-vision" } else {} end)
        + (if $transport == "grpc" then { transport: { type: "grpc", service_name: $path } } else {} end)
      )]
      end
    ) as $outs |
    {
      log: { level: "warn" },
      inbounds: [{ type: "socks", tag: "socks-in", listen: "127.0.0.1", listen_port: $socks }],
      outbounds: ($outs + [{ type: "direct", tag: "direct" }]),
      route: { final: "proxy" }
    }
  ' >"$dest"
}

# 通用节点分享链接构造器（覆盖 Xray / Hysteria2 / sing-box 全协议组合及独立公网端口）
build_node_uri() {
  # <server> <eff_port> <proto> <transport> <security> <feature> <sni> <path> <pbk> <sid> <u_name> <u_uuid> <u_pass> <vless_enc> <mldsa_verify> <remark> [ss_key=""]
  local server=$1 eff_port=$2 proto=$3 transport=$4 security=$5 feature=$6 sni=$7 path=$8
  local pbk=$9 sid=${10} u_name=${11} u_uuid=${12} u_pass=${13} vless_enc=${14} mldsa_verify=${15} remark=${16} ss_key="${17:-}"
  local host ep query
  host="$(_format_uri_host "$server")"

  case $proto in
    hysteria2)
      printf 'hysteria2://%s:%s@%s:%s/?sni=%s#%s\n' "$u_name" "$u_pass" "$host" "$HY2_PORT" "$DOMAIN" "$remark"
      ;;
    anytls)
      printf 'anytls://%s@%s:%s/?sni=%s&insecure=0#%s\n' "$u_pass" "$host" "$eff_port" "$sni" "$remark"
      ;;
    tuic)
      printf 'tuic://%s:%s@%s:%s/?congestion_control=bbr&udp_relay_mode=native&alpn=h3&sni=%s&allow_insecure=0#%s\n' \
        "$u_uuid" "$u_pass" "$host" "$eff_port" "$sni" "$remark"
      ;;
    shadowtls)
      local ss_user_b64 plug_q
      ss_user_b64="$(printf '2022-blake3-aes-128-gcm:%s' "$ss_key" | base64 -w 0)"
      plug_q="shadow-tls%3Bhost%3D${sni}%3Bpassword%3D${u_pass}%3Bversion%3D3"
      printf 'ss://%s@%s:%s?plugin=%s#%s\n' "$ss_user_b64" "$host" "$eff_port" "$plug_q" "$remark"
      ;;
    vless)
      local enc='none'
      [[ $feature == *vlessenc* && -n $vless_enc ]] && enc="$vless_enc"
      query="encryption=${enc}"
      [[ $feature == *vision* ]] && query+="&flow=xtls-rprx-vision"

      if [[ $security == reality-self || $security == reality-steal ]]; then
        query+="&security=reality&sni=${sni}&fp=${XRAY_FINGERPRINT}&pbk=${pbk}&sid=${sid}&spx=%2F"
        if [[ $feature == *mldsa65* && -n $mldsa_verify ]]; then query+="&pqv=${mldsa_verify}"; fi
      else
        local alpn='h2%2Chttp%2F1.1'
        [[ $transport == ws || $transport == tcp ]] && alpn='http%2F1.1'
        [[ $transport == grpc ]] && alpn='h2'
        query+="&security=tls&sni=${sni}&fp=${XRAY_FINGERPRINT}&alpn=${alpn}"
      fi

      case $transport in
        tcp)
          query+="&type=tcp&headerType=none"
          ;;
        xhttp)
          ep="$(url_encode_path "$path")"
          query+="&type=xhttp&path=${ep}&mode=auto"
          ;;
        ws)
          ep="$(url_encode_path "$path")"
          query+="&type=ws&host=${sni}&path=${ep}"
          ;;
        grpc)
          ep="$(url_encode_path "$path")"
          query+="&type=grpc&serviceName=${ep}&mode=gun"
          ;;
      esac
      printf 'vless://%s@%s:%s?%s#%s\n' "$u_uuid" "$host" "$eff_port" "$query" "$remark"
      ;;
    vmess)
      local json
      if [[ $transport == grpc ]]; then
        json="$(jq -cn --arg ps "$remark" --arg add "$server" --arg port "$eff_port" --arg id "$u_uuid" \
          --arg sni "$sni" --arg path "$path" '{
          v: "2", ps: $ps, add: $add, port: $port, id: $id, aid: "0", scy: "auto",
          net: "grpc", type: "gun", host: $sni, path: $path, tls: "tls", sni: $sni, alpn: "h2"
        }')"
      elif [[ $transport == tcp ]]; then
        json="$(jq -cn --arg ps "$remark" --arg add "$server" --arg port "$eff_port" --arg id "$u_uuid" \
          --arg sni "$sni" '{
          v: "2", ps: $ps, add: $add, port: $port, id: $id, aid: "0", scy: "auto",
          net: "tcp", type: "none", host: $sni, path: "", tls: "tls", sni: $sni, alpn: "http/1.1"
        }')"
      else
        json="$(jq -cn --arg ps "$remark" --arg add "$server" --arg port "$eff_port" --arg id "$u_uuid" \
          --arg sni "$sni" --arg path "$path" '{
          v: "2", ps: $ps, add: $add, port: $port, id: $id, aid: "0", scy: "auto",
          net: "ws", type: "none", host: $sni, path: $path, tls: "tls", sni: $sni, alpn: "http/1.1"
        }')"
      fi
      printf 'vmess://%s\n' "$(printf '%s' "$json" | base64 -w 0)"
      ;;
    trojan)
      ep="$(url_encode_path "$path")"
      if [[ $transport == grpc ]]; then
        printf 'trojan://%s@%s:%s?security=tls&sni=%s&fp=%s&alpn=h2&type=grpc&serviceName=%s&mode=gun#%s\n' \
          "$u_pass" "$host" "$eff_port" "$sni" "$XRAY_FINGERPRINT" "$ep" "$remark"
      elif [[ $transport == tcp ]]; then
        printf 'trojan://%s@%s:%s?security=tls&sni=%s&fp=%s&alpn=http%%2F1.1&type=tcp&headerType=none#%s\n' \
          "$u_pass" "$host" "$eff_port" "$sni" "$XRAY_FINGERPRINT" "$remark"
      else
        printf 'trojan://%s@%s:%s?security=tls&sni=%s&fp=%s&alpn=http%%2F1.1&type=ws&host=%s&path=%s#%s\n' \
          "$u_pass" "$host" "$eff_port" "$sni" "$XRAY_FINGERPRINT" "$sni" "$ep" "$remark"
      fi
      ;;
  esac
}

# 读取 nodes.json 中所有已启用节点（ASCII 0x1F 分隔 13 字段：id engine proto transport security feature sni port pub_port path pbk sid ss_key）
_iter_enabled_nodes_tsv() {
  if declare -F migrate_legacy_to_nodes >/dev/null 2>&1; then
    migrate_legacy_to_nodes
  fi
  [[ -s ${NODES_FILE:-} ]] && command -v jq >/dev/null 2>&1 || return 0
  jq -r '.nodes[] | select(.enabled != false) | [
    (.id // ""),
    (.engine // (if .proto == "hysteria2" then "hy2" elif (.proto == "anytls" or .proto == "tuic" or .proto == "shadowtls") then "sing-box" else "xray" end)),
    (.proto // ""), (.transport // ""), (.security // ""), (.feature // "none"),
    (.sni // ""), ((.port // 0) | tostring), ((.public_port // 0) | tostring),
    (.path // ""), (.public_key // ""), (.short_id // ""), (.ss_key // "")
  ] | join("\u001f")' "$NODES_FILE" 2>/dev/null || true
}

# 生成 Clash Verge / Mihomo 全协议 YAML（由 nodes.json 驱动，支持 Xray + Hysteria2 + sing-box 全协议，自动跳过后量子）
write_clash_mihomo_yaml() { # <输出文件> <ip_addr> <u_name> <u_uuid> <u_sid> <u_pass>
  local dest=$1 ip_addr=$2 u_name=$3 u_uuid=$4 u_sid=$5 u_pass=$6
  local tmp="$dest.tmp.$$"
  local proxies_tmp="$dest.proxies.$$"
  local has_ip_node=0
  if [[ -n $ip_addr && $ip_addr != "$DOMAIN" ]]; then has_ip_node=1; fi
  local -a all_names=() primary_names=()

  local id engine proto tr sec feat sni port pub_port eff_port path pbk sid ss_key eff_sid remark_base
  local at_entry at_srv at_name at_prim
  local -a at_targets=()
  {
    while IFS=$'\x1f' read -r id engine proto tr sec feat sni port pub_port path pbk sid ss_key; do
      [[ -n $id ]] || continue
      if [[ $feat == *vlessenc* || $feat == *mldsa65* ]]; then
        printf '  # 提示：节点 [%s] (%s+%s+%s+%s) 启用了后量子特性，标准版 Mihomo 暂不兼容，已跳过。\n\n' \
          "$id" "$proto" "$tr" "$sec" "$feat"
        continue
      fi

      if [[ -z $sni ]]; then
        if [[ $tr == tcp || $proto == tuic || $proto == anytls ]]; then sni="$DOMAIN"; else sni="${CDN_DOMAIN:-$DOMAIN}"; fi
      fi
      if (( ${pub_port:-0} > 0 )); then eff_port="$pub_port"; else eff_port="$XRAY_PORT"; fi
      remark_base="$(_node_remark_base "$id" "$proto" "$tr" "$sec" "$feat" "$sni" "${pub_port:-0}" "$engine")"

      if [[ $proto == hysteria2 ]]; then
        [[ -n $u_pass ]] || continue
        local hy_srv="${ip_addr:-$DOMAIN}"
        all_names+=("$remark_base")
        primary_names+=("$remark_base")
        cat <<EOF
  - name: "${remark_base}"
    type: hysteria2
    server: ${hy_srv}
    port: ${HY2_PORT}
    password: "${u_name}:${u_pass}"
    sni: ${DOMAIN}
    udp: true

EOF
        continue
      fi

      if [[ $proto == tuic ]]; then
        [[ -n $u_pass ]] || continue
        local tuic_srv="${ip_addr:-$DOMAIN}"
        all_names+=("$remark_base")
        primary_names+=("$remark_base")
        cat <<EOF
  - name: "${remark_base}"
    type: tuic
    server: ${tuic_srv}
    port: ${eff_port}
    uuid: ${u_uuid}
    password: "${u_pass}"
    sni: ${sni}
    alpn:
      - h3
    reduce-rtt: true
    udp-relay-mode: native
    congestion-controller: bbr
    skip-cert-verify: false

EOF
        continue
      fi

      if [[ $proto == anytls ]]; then
        [[ -n $u_pass ]] || continue
        at_targets=()
        if [[ -n $ip_addr && $ip_addr != "$sni" ]]; then
          at_targets+=("${ip_addr}|${remark_base}|1")
          at_targets+=("${sni}|${remark_base}-domain|0")
        else
          at_targets+=("${sni}|${remark_base}|1")
        fi
        for at_entry in "${at_targets[@]}"; do
          IFS='|' read -r at_srv at_name at_prim <<<"$at_entry"
          all_names+=("$at_name")
          (( at_prim )) && primary_names+=("$at_name")
          cat <<EOF
  - name: "${at_name}"
    type: anytls
    server: ${at_srv}
    port: ${eff_port}
    password: "${u_pass}"
    client-fingerprint: ${XRAY_FINGERPRINT}
    udp: true
    sni: ${sni}
    alpn:
      - h2
      - http/1.1
    skip-cert-verify: false

EOF
        done
        continue
      fi

      if [[ $proto == shadowtls ]]; then
        [[ -n $u_pass && -n $ss_key ]] || continue
        local st_srv="${ip_addr:-$DOMAIN}"
        all_names+=("$remark_base")
        primary_names+=("$remark_base")
        cat <<EOF
  - name: "${remark_base}"
    type: shadowsocks
    server: ${st_srv}
    port: ${eff_port}
    cipher: 2022-blake3-aes-128-gcm
    password: "${ss_key}"
    udp: true
    plugin: shadow-tls
    plugin-opts:
      host: ${sni}
      password: "${u_pass}"
      version: 3
    client-fingerprint: ${XRAY_FINGERPRINT}

EOF
        continue
      fi

      if [[ $sec == reality-self || $sec == reality-steal ]]; then
        [[ -n $pbk ]] || pbk="$PUBLIC_KEY"
        if [[ $sec == reality-self ]]; then eff_sid="$u_sid"; else eff_sid="$sid"; fi
        [[ -n $eff_sid ]] || eff_sid="$SHORT_ID"

        local -a targets=()
        if (( has_ip_node )); then
          targets+=("${ip_addr}|${remark_base}|1")
          targets+=("${DOMAIN}|${remark_base}-domain|0")
        else
          targets+=("${DOMAIN}|${remark_base}|1")
        fi

        local entry srv_addr p_name is_prim
        for entry in "${targets[@]}"; do
          IFS='|' read -r srv_addr p_name is_prim <<<"$entry"
          all_names+=("$p_name")
          (( is_prim )) && primary_names+=("$p_name")
          cat <<EOF
  - name: "${p_name}"
    type: vless
    server: ${srv_addr}
    port: ${eff_port}
    uuid: ${u_uuid}
    network: ${tr}
    tls: true
    udp: true
EOF
          [[ $feat == *vision* ]] && printf '    flow: xtls-rprx-vision\n'
          cat <<EOF
    servername: ${sni}
    client-fingerprint: ${XRAY_FINGERPRINT}
    reality-opts:
      public-key: ${pbk}
      short-id: ${eff_sid}
EOF
          if [[ $tr == xhttp ]]; then
            cat <<EOF
    xhttp-opts:
      path: "${path}"
      mode: auto
EOF
          elif [[ $tr == grpc ]]; then
            cat <<EOF
    grpc-opts:
      grpc-service-name: "${path}"
EOF
          fi
          printf '\n'
        done
        continue
      fi

      # 标准 TLS 传输（vless / vmess / trojan × tcp / xhttp / ws / grpc）
      if [[ $proto == trojan && -z $u_pass ]]; then continue; fi
      all_names+=("$remark_base")
      primary_names+=("$remark_base")
      case $proto in
        vless)
          cat <<EOF
  - name: "${remark_base}"
    type: vless
    server: ${sni}
    port: ${eff_port}
    uuid: ${u_uuid}
    network: ${tr}
    tls: true
    udp: true
EOF
          [[ $feat == *vision* ]] && printf '    flow: xtls-rprx-vision\n'
          cat <<EOF
    servername: ${sni}
    client-fingerprint: ${XRAY_FINGERPRINT}
EOF
          ;;
        vmess)
          cat <<EOF
  - name: "${remark_base}"
    type: vmess
    server: ${sni}
    port: ${eff_port}
    uuid: ${u_uuid}
    alterId: 0
    cipher: auto
    network: ${tr}
    tls: true
    udp: true
    servername: ${sni}
    client-fingerprint: ${XRAY_FINGERPRINT}
EOF
          ;;
        trojan)
          cat <<EOF
  - name: "${remark_base}"
    type: trojan
    server: ${sni}
    port: ${eff_port}
    password: "${u_pass}"
    network: ${tr}
    sni: ${sni}
    udp: true
    client-fingerprint: ${XRAY_FINGERPRINT}
EOF
          ;;
      esac

      case $tr in
        tcp)
          cat <<EOF
    alpn:
      - http/1.1

EOF
          ;;
        xhttp)
          cat <<EOF
    alpn:
      - h2
      - http/1.1
    xhttp-opts:
      path: "${path}"
      mode: auto

EOF
          ;;
        ws)
          cat <<EOF
    alpn:
      - http/1.1
    ws-opts:
      path: "${path}"
      headers:
        Host: ${sni}

EOF
          ;;
        grpc)
          cat <<EOF
    alpn:
      - h2
    grpc-opts:
      grpc-service-name: "${path}"

EOF
          ;;
      esac
    done < <(_iter_enabled_nodes_tsv)
  } >"$proxies_tmp"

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

EOF
    if ((${#all_names[@]} > 0)); then
      printf 'proxies:\n'
      cat "$proxies_tmp"
    else
      printf 'proxies: []\n'
      cat "$proxies_tmp"
      printf '\n'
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
  rm -f "$proxies_tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$dest"
}

# 生成 sing-box / Nekobox 全兼容协议 JSON（由 nodes.json 驱动，自动过滤后量子与 XHTTP）
write_singbox_json() { # <输出文件> <primary_addr> <u_name> <u_uuid> <u_sid> <u_pass>
  local dest=$1 primary_addr=$2 u_name=$3 u_uuid=$4 u_sid=$5 u_pass=$6
  local tmp="$dest.tmp.$$"
  local nodes_json='{"version":4,"nodes":[]}' tls_host="${CDN_DOMAIN:-$DOMAIN}" prefix="${DOMAIN%%.*}"
  if declare -F migrate_legacy_to_nodes >/dev/null 2>&1; then
    migrate_legacy_to_nodes
  fi
  [[ -s ${NODES_FILE:-} ]] && nodes_json="$(cat "$NODES_FILE")"

  local user_pfx="${NODE_NAME_PREFIX:-}"
  user_pfx="${user_pfx%-}"

  jq -n \
    --arg server "$primary_addr" --arg domain "$DOMAIN" --arg tls_host "$tls_host" --arg prefix "$prefix" \
    --arg name_prefix "$user_pfx" \
    --argjson port "$XRAY_PORT" --argjson hy2_port "$HY2_PORT" \
    --arg uname "$u_name" --arg uuid "$u_uuid" --arg sid "$u_sid" --arg pass "$u_pass" \
    --arg fp "$XRAY_FINGERPRINT" --arg pbk "$PUBLIC_KEY" \
    --argjson nodes_obj "$nodes_json" '
    def tr_label:
      if . == "tcp" then "TCP"
      elif . == "ws" then "WS"
      elif . == "grpc" then "gRPC"
      else ascii_upcase end;
    def proto_label:
      if . == "vless" then "VLESS"
      elif . == "vmess" then "VMess"
      elif . == "trojan" then "Trojan"
      else ascii_upcase end;
    def node_tag($prefix; $npfx):
      (if $npfx != "" then ($npfx + "-") else "" end) as $hpfx |
      (if (.public_port // 0) > 0 then ("-P" + (.public_port | tostring)) else "" end) as $psfx |
      (if ((.engine // "") == "sing-box" and .proto == "vless") then "-SB" else "" end) as $esfx |
      $hpfx + (
        if .proto == "hysteria2" then ("Hysteria2-" + $prefix)
        elif .proto == "tuic" then ("TUIC5-" + $prefix + "-" + (.id // "") + $psfx)
        elif .proto == "anytls" then ("AnyTLS-" + (((.sni // $prefix) | split(".")[0])) + "-" + (.id // "") + $psfx)
        elif .proto == "shadowtls" then ("ShadowTLS-" + (.sni // "") + "-" + (.id // "") + $psfx)
        elif .security == "reality-self" then
          ((if .transport == "tcp" then ("Reality-Self-" + $prefix) else ("Reality-Self-" + (.transport | tr_label) + "-" + $prefix) end) + $esfx + $psfx)
        elif .security == "reality-steal" then
          ((if .transport == "tcp" then ("Reality-" + (.sni // "")) else ("Reality-" + (.transport | tr_label) + "-" + (.sni // "")) end) + $esfx + $psfx)
        else
          ((.proto | proto_label) + "-" + (.transport | tr_label) + "-" + $prefix + "-" + (.id // "") + $psfx)
        end
      );

    (
      ($nodes_obj.nodes // [])
      | map(select(
          .enabled != false
          and (((.feature // "none") | test("vlessenc|mldsa65")) | not)
          and (.transport != "xhttp")
          and (if (.proto == "hysteria2" or .proto == "trojan" or .proto == "anytls" or .proto == "tuic" or .proto == "shadowtls") then ($pass != "") else true end)
          and (if .proto == "shadowtls" then ((.ss_key // "") != "") else true end)
        ))
      | map(
          . as $n |
          ($n | node_tag($prefix; $name_prefix)) as $tag |
          (if ($n.sni // "") != "" then $n.sni elif ($n.transport == "tcp" or $n.proto == "tuic" or $n.proto == "anytls") then $domain else $tls_host end) as $nsni |
          (if ($n.public_port // 0) > 0 then $n.public_port else $port end) as $eport |
          if $n.proto == "hysteria2" then {
            tag: $tag,
            outbounds: [{
              type: "hysteria2",
              tag: $tag,
              server: $server,
              server_port: $hy2_port,
              password: ($uname + ":" + $pass),
              tls: { enabled: true, server_name: $domain }
            }]
          }
          elif $n.proto == "tuic" then {
            tag: $tag,
            outbounds: [{
              type: "tuic",
              tag: $tag,
              server: $server,
              server_port: $eport,
              uuid: $uuid,
              password: $pass,
              congestion_control: "bbr",
              udp_relay_mode: "native",
              tls: { enabled: true, server_name: $nsni, alpn: ["h3"] }
            }]
          }
          elif $n.proto == "anytls" then {
            tag: $tag,
            outbounds: [{
              type: "anytls",
              tag: $tag,
              server: (if $server != "" and $server != $domain then $server else $nsni end),
              server_port: $eport,
              password: $pass,
              tls: { enabled: true, server_name: $nsni, utls: { enabled: true, fingerprint: $fp } }
            }]
          }
          elif $n.proto == "shadowtls" then {
            tag: $tag,
            outbounds: [
              {
                type: "shadowsocks",
                tag: $tag,
                method: "2022-blake3-aes-128-gcm",
                password: $n.ss_key,
                detour: ($tag + "-st")
              },
              {
                type: "shadowtls",
                tag: ($tag + "-st"),
                server: $server,
                server_port: $eport,
                version: 3,
                password: $pass,
                tls: { enabled: true, server_name: $nsni, utls: { enabled: true, fingerprint: $fp } }
              }
            ]
          }
          elif ($n.security == "reality-self" or $n.security == "reality-steal") then {
            tag: $tag,
            outbounds: [(
              {
                type: "vless",
                tag: $tag,
                server: $server,
                server_port: $eport,
                uuid: $uuid,
                tls: {
                  enabled: true,
                  server_name: $nsni,
                  utls: { enabled: true, fingerprint: $fp },
                  reality: {
                    enabled: true,
                    public_key: (if ($n.public_key // "") != "" then $n.public_key else $pbk end),
                    short_id: (if $n.security == "reality-self" then $sid else ($n.short_id // $sid) end)
                  }
                }
              }
              + (if (($n.feature // "") | test("vision")) then { flow: "xtls-rprx-vision" } else {} end)
              + (if $n.transport == "grpc" then { transport: { type: "grpc", service_name: $n.path } } else {} end)
            )]
          }
          else {
            tag: $tag,
            outbounds: [(
              (
                if $n.proto == "vless" then (
                  { type: "vless", tag: $tag, server: $nsni, server_port: $eport, uuid: $uuid }
                  + (if (($n.feature // "") | test("vision")) then { flow: "xtls-rprx-vision" } else {} end)
                )
                elif $n.proto == "vmess" then { type: "vmess", tag: $tag, server: $nsni, server_port: $eport, uuid: $uuid, security: "auto" }
                else { type: "trojan", tag: $tag, server: $nsni, server_port: $eport, password: $pass }
                end
              )
              + {
                tls: {
                  enabled: true,
                  server_name: $nsni,
                  alpn: (if $n.transport == "grpc" then ["h2"] else ["http/1.1"] end),
                  utls: { enabled: true, fingerprint: $fp }
                }
              }
              + (
                if $n.transport == "grpc" then { transport: { type: "grpc", service_name: $n.path } }
                elif $n.transport == "ws" then { transport: { type: "ws", path: $n.path, headers: { Host: $nsni } } }
                else {}
                end
              )
            )]
          }
          end
        )
    ) as $proxy_entries |
    ($proxy_entries | map(.tag)) as $tags |
    ($proxy_entries | map(.outbounds) | add // []) as $proxy_outbounds |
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
  rm -f "$out_dir"/xray-client*.json

  local primary_addr="${ip_addr:-$DOMAIN}"
  local pq_enc pq_verify
  pq_enc="$(pq_key_field vless_encryption)"
  pq_verify="$(pq_key_field mldsa65_verify)"

  local tmp_links="$out_dir/links.txt.tmp.$$"
  local tmp_raw_uris="$out_dir/uris.raw.$$"
  : >"$tmp_raw_uris"

  local primary_uri='' primary_dom_uri='' steal_cnt=0 total_nodes=0 first_xray_json=''
  local id engine proto tr sec feat sni port pub_port eff_port path pbk sid ss_key eff_sid remark_base
  local at_entry at_srv at_name at_prim
  local -a at_targets=()
  local u_ip u_dom slug x_file feat_label port_label

  {
    echo "# self_reality_xray_deploy 客户端分享链接（用户：${u_name}，不含服务端私钥）"
    echo "# 生成时间：$(date -u +%Y-%m-%dT%H:%M:%SZ) | 主域名：$DOMAIN${CDN_DOMAIN:+ | CDN子域名：$CDN_DOMAIN} | 主入口端口：$XRAY_PORT"

    while IFS=$'\x1f' read -r id engine proto tr sec feat sni port pub_port path pbk sid ss_key; do
      [[ -n $id ]] || continue
      if [[ -z $sni ]]; then
        if [[ $tr == tcp || $proto == tuic || $proto == anytls ]]; then sni="$DOMAIN"; else sni="${CDN_DOMAIN:-$DOMAIN}"; fi
      fi
      if (( ${pub_port:-0} > 0 )); then
        eff_port="$pub_port"
        if [[ $proto == tuic ]]; then
          port_label="独立公网 UDP ${eff_port}"
        else
          port_label="独立公网 TCP ${eff_port}"
        fi
      else
        eff_port="$XRAY_PORT"
        port_label="共用 TCP ${XRAY_PORT}"
      fi
      remark_base="$(_node_remark_base "$id" "$proto" "$tr" "$sec" "$feat" "$sni" "${pub_port:-0}" "$engine")"
      feat_label=""
      [[ $feat != none ]] && feat_label=" | 特性: $feat"
      total_nodes=$((total_nodes + 1))

      if [[ $proto == hysteria2 ]]; then
        [[ -n $u_pass ]] || continue
        u_ip="$(build_node_uri "$primary_addr" "$HY2_PORT" hysteria2 quic tls none "$DOMAIN" "" "" "" "$u_name" "$u_uuid" "$u_pass" "" "" "$remark_base")"
        u_dom="$(build_node_uri "$DOMAIN" "$HY2_PORT" hysteria2 quic tls none "$DOMAIN" "" "" "" "$u_name" "$u_uuid" "$u_pass" "" "" "${remark_base}-domain")"
        [[ -z $primary_uri ]] && primary_uri="$u_ip" && primary_dom_uri="$u_dom"
        printf '%s\n' "$u_ip" >>"$tmp_raw_uris"
        echo
        echo "# === [${id} · Hysteria2 (hy2) · UDP $HY2_PORT 晚高峰抗丢包提速] ==="
        echo "$u_ip"
        if [[ $primary_addr != "$DOMAIN" ]]; then
          printf '%s\n' "$u_dom" >>"$tmp_raw_uris"
          echo "$u_dom"
        fi
        continue
      fi

      if [[ $proto == tuic ]]; then
        [[ -n $u_pass ]] || continue
        u_ip="$(build_node_uri "$primary_addr" "$eff_port" tuic quic tls none "$sni" "" "" "" "$u_name" "$u_uuid" "$u_pass" "" "" "$remark_base")"
        u_dom="$(build_node_uri "$DOMAIN" "$eff_port" tuic quic tls none "$sni" "" "" "" "$u_name" "$u_uuid" "$u_pass" "" "" "${remark_base}-domain")"
        [[ -z $primary_uri ]] && primary_uri="$u_ip" && primary_dom_uri="$u_dom"
        printf '%s\n' "$u_ip" >>"$tmp_raw_uris"
        echo
        echo "# === [${id} · TUIC v5 (sing-box) · ${port_label}] SNI: ${sni} ==="
        echo "$u_ip"
        if [[ $primary_addr != "$DOMAIN" ]]; then
          printf '%s\n' "$u_dom" >>"$tmp_raw_uris"
          echo "$u_dom"
        fi
        continue
      fi

      if [[ $proto == anytls ]]; then
        [[ -n $u_pass ]] || continue
        local anytls_srv="${ip_addr:-$sni}"
        u_ip="$(build_node_uri "$anytls_srv" "$eff_port" anytls tcp tls none "$sni" "" "" "" "$u_name" "$u_uuid" "$u_pass" "" "" "$remark_base")"
        if [[ $anytls_srv != "$sni" ]]; then
          u_dom="$(build_node_uri "$sni" "$eff_port" anytls tcp tls none "$sni" "" "" "" "$u_name" "$u_uuid" "$u_pass" "" "" "${remark_base}-domain")"
        else
          u_dom="$u_ip"
        fi
        if [[ -z $primary_uri ]]; then primary_uri="$u_ip"; primary_dom_uri="$u_dom"; fi
        printf '%s\n' "$u_ip" >>"$tmp_raw_uris"
        echo
        echo "# === [${id} · AnyTLS (sing-box) · ${port_label}] SNI: ${sni} ==="
        echo "$u_ip"
        if [[ $anytls_srv != "$sni" ]]; then
          printf '%s\n' "$u_dom" >>"$tmp_raw_uris"
          echo "$u_dom"
        fi
        continue
      fi

      if [[ $proto == shadowtls ]]; then
        [[ -n $u_pass && -n $ss_key ]] || continue
        steal_cnt=$((steal_cnt + 1))
        u_ip="$(build_node_uri "$primary_addr" "$eff_port" shadowtls tcp steal none "$sni" "" "" "" "$u_name" "$u_uuid" "$u_pass" "" "" "$remark_base" "$ss_key")"
        u_dom="$(build_node_uri "$DOMAIN" "$eff_port" shadowtls tcp steal none "$sni" "" "" "" "$u_name" "$u_uuid" "$u_pass" "" "" "${remark_base}-domain" "$ss_key")"
        [[ -z $primary_uri ]] && primary_uri="$u_ip" && primary_dom_uri="$u_dom"
        printf '%s\n' "$u_ip" >>"$tmp_raw_uris"
        echo
        echo "# === [${id} · ShadowTLS v3 + SS-2022 (sing-box) · ${port_label}] 借用大站 SNI: ${sni} ==="
        echo "$u_ip"
        if [[ $primary_addr != "$DOMAIN" ]]; then
          printf '%s\n' "$u_dom" >>"$tmp_raw_uris"
          echo "$u_dom"
        fi
        continue
      fi

      if [[ $sec == reality-self || $sec == reality-steal ]]; then
        [[ -n $pbk ]] || pbk="$PUBLIC_KEY"
        if [[ $sec == reality-self ]]; then eff_sid="$u_sid"; else eff_sid="$sid"; fi
        [[ -n $eff_sid ]] || eff_sid="$SHORT_ID"

        u_ip="$(build_node_uri "$primary_addr" "$eff_port" "$proto" "$tr" "$sec" "$feat" "$sni" "$path" "$pbk" "$eff_sid" "$u_name" "$u_uuid" "$u_pass" "$pq_enc" "$pq_verify" "$remark_base")"
        u_dom="$(build_node_uri "$DOMAIN" "$eff_port" "$proto" "$tr" "$sec" "$feat" "$sni" "$path" "$pbk" "$eff_sid" "$u_name" "$u_uuid" "$u_pass" "$pq_enc" "$pq_verify" "${remark_base}-domain")"

        if [[ $sec == reality-self ]]; then
          if (( ${pub_port:-0} == 0 )); then
            primary_uri="$u_ip"
            primary_dom_uri="$u_dom"
          elif [[ -z $primary_uri ]]; then
            primary_uri="$u_ip"
            primary_dom_uri="$u_dom"
          fi
          echo
          echo "# === [${id} · 自偷 REALITY] ${proto^^}+${tr^^} | SNI: ${sni}${feat_label}（${port_label}）==="
        else
          steal_cnt=$((steal_cnt + 1))
          [[ -z $primary_uri ]] && primary_uri="$u_ip" && primary_dom_uri="$u_dom"
          echo
          echo "# === [${id} · 外部大站 REALITY #${steal_cnt}] ${proto^^}+${tr^^} | SNI: ${sni}${feat_label}（${port_label}）==="
        fi

        printf '%s\n' "$u_ip" >>"$tmp_raw_uris"
        echo "$u_ip"
        if [[ $primary_addr != "$DOMAIN" ]]; then
          printf '%s\n' "$u_dom" >>"$tmp_raw_uris"
          echo "$u_dom"
        fi

        if command -v jq >/dev/null 2>&1; then
          if [[ $sec == reality-self && ${pub_port:-0} == 0 ]]; then
            x_file="$out_dir/xray-client.json"
          elif [[ $sec == reality-self ]]; then
            x_file="$out_dir/xray-client-${id}-self-p${eff_port}.json"
          else
            slug="$(sni_to_slug "$sni")"
            x_file="$out_dir/xray-client-${id}-${slug}.json"
          fi
          render_xray_node_client_json "$x_file" "$primary_addr" "$eff_port" "$proto" "$tr" "$sec" "$feat" "$sni" "$path" \
            "$CLIENT_AUTH_FIELD" "$pbk" "$eff_sid" "$u_uuid" "$u_pass" "$pq_enc" "$pq_verify" 10808 10809
          chmod 600 "$x_file"
          if [[ -z $first_xray_json ]]; then first_xray_json="$x_file"; fi
        fi
        continue
      fi

      # 标准 TLS 节点（vless / vmess / trojan × tcp / xhttp / ws / grpc，单 443 或独立公网端口）
      if [[ $proto == trojan && -z $u_pass ]]; then continue; fi
      u_dom="$(build_node_uri "$sni" "$eff_port" "$proto" "$tr" tls "$feat" "$sni" "$path" "" "" "$u_name" "$u_uuid" "$u_pass" "$pq_enc" "$pq_verify" "$remark_base")"
      if [[ -z $primary_uri ]]; then primary_uri="$u_dom"; primary_dom_uri="$u_dom"; fi
      printf '%s\n' "$u_dom" >>"$tmp_raw_uris"
      echo
      echo "# === [${id} · ${proto^^}+${tr^^}+TLS（${port_label}）] Host: ${sni}${feat_label} ==="
      echo "$u_dom"

      if command -v jq >/dev/null 2>&1; then
        x_file="$out_dir/xray-client-${id}-${proto}-${tr}.json"
        render_xray_node_client_json "$x_file" "$sni" "$eff_port" "$proto" "$tr" tls "$feat" "$sni" "$path" \
          "$CLIENT_AUTH_FIELD" "" "" "$u_uuid" "$u_pass" "$pq_enc" "$pq_verify" 10808 10809
        chmod 600 "$x_file"
        if [[ -z $first_xray_json ]]; then first_xray_json="$x_file"; fi
      fi
    done < <(_iter_enabled_nodes_tsv)
  } >"$tmp_links"
  chmod 600 "$tmp_links"
  mv -f "$tmp_links" "$out_dir/links.txt"

  # 若未启用 reality-self 但有其他 Xray 节点，将首个 Xray 节点同步为默认 xray-client.json，便于 `srd export xray`
  if [[ ! -f $out_dir/xray-client.json && -n $first_xray_json && -f $first_xray_json ]]; then
    cp -f "$first_xray_json" "$out_dir/xray-client.json"
    chmod 600 "$out_dir/xray-client.json"
  fi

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
  if [[ -f $EXPORT_DIR/sing-box.json ]]; then
    install -m 644 "$EXPORT_DIR/sing-box.json" "$SUB_WEB_DIR/sing-box.json"
  fi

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
        if [[ -f $udir/sing-box.json ]]; then
          install -m 644 "$udir/sing-box.json" "$SUB_WEB_DIR/$uname/sing-box.json"
        fi
      fi
    done < <(jq -r '.users[].name' "$USERS_FILE" 2>/dev/null || true)
  fi
}

# 刷新所有用户的全套客户端导出（并同步静态订阅）
generate_all_client_exports() {
  local ip_addr="${PUBLIC_IP:-}"
  [[ -n $ip_addr ]] || ip_addr="$(public_ipv4)"
  detect_client_auth_field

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

_uri_display_tag() {
  local u=$1
  if [[ $u == vmess://* ]]; then
    local ps=''
    if command -v jq >/dev/null 2>&1; then
      ps="$(printf '%s' "${u#vmess://}" | base64 -d 2>/dev/null | jq -r '.ps // empty' 2>/dev/null || true)"
    fi
    printf '%s\n' "${ps:-VMess}"
  else
    printf '%s\n' "${u##*#}"
  fi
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
  mapfile -t uris < <(grep -E '^(vless|vmess|trojan|hysteria2|anytls|tuic|ss)://' "$out_dir/links.txt" || true)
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
        tag="$(_uri_display_tag "$u")"
        _render_one_qr "扫码导入（${tag}）" "$u"
      done
      ;;
    *)
      local u matched=0 want="${mode,,}" tag
      for u in "${uris[@]}"; do
        tag="$(_uri_display_tag "$u")"
        if [[ ${u,,} == *"$want"* || ${tag,,} == *"$want"* ]]; then
          _render_one_qr "扫码导入（${tag}）" "$u"
          matched=1
          break
        fi
      done
      (( matched )) || die "未找到包含 “$mode” 的节点链接（可用：ip / domain / all / 协议、节点ID或 SNI 关键词）"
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
  local xf
  for xf in "$out_dir"/xray-client*.json; do
    [[ -f $xf ]] || continue
    printf '  · Xray-core 客户端配置           : %s\n' "$xf"
  done
  printf '  · Clash Verge / Mihomo YAML      : %s/clash-mihomo.yaml\n' "$out_dir"
  printf '  · sing-box / Nekobox JSON        : %s/sing-box.json\n' "$out_dir"
  print_subscription_urls "$u_name"
  printf '\n%s\n' "${C_DIM}日常管理：srd status | srd node list | srd node add | srd show | srd qr all | srd user list | srd site | srd sub url | srd log -f${C_RESET}"
}
