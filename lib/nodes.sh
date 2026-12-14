#!/usr/bin/env bash
# lib/nodes.sh -- 声明式多节点注册表（nodes.json）、协议组合兼容性校验器，
# 以及交互式「添加式节点构建器」（快捷模板 + 协议/传输/安全/特性自由搭配）。
# 依赖：config.sh, lib/common.sh, lib/state.sh

ensure_nodes_file() {
  ensure_state_dirs
  if [[ ! -s $NODES_FILE ]]; then
    local tmp="$NODES_FILE.tmp.$$"
    printf '{\n  "version": 4,\n  "nodes": []\n}\n' >"$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$NODES_FILE"
  fi
}

nodes_count() {
  [[ -s $NODES_FILE ]] || { echo 0; return 0; }
  jq -r '[.nodes[] | select(.enabled != false)] | length' "$NODES_FILE" 2>/dev/null || echo 0
}

nodes_has_hy2() {
  [[ -s $NODES_FILE ]] || return 1
  jq -e '.nodes[] | select(.enabled != false and .proto == "hysteria2")' "$NODES_FILE" >/dev/null 2>&1
}

nodes_has_tls_transport() {
  [[ -s $NODES_FILE ]] || return 1
  jq -e '.nodes[] | select(.enabled != false and .security == "tls" and .proto != "hysteria2" and .transport != "tcp")' "$NODES_FILE" >/dev/null 2>&1
}

nodes_has_reality_self() {
  [[ -s $NODES_FILE ]] || return 1
  jq -e '.nodes[] | select(.enabled != false and .security == "reality-self")' "$NODES_FILE" >/dev/null 2>&1
}

nodes_has_shared_reality_self() {
  [[ -s $NODES_FILE ]] || return 1
  jq -e '.nodes[] | select(.enabled != false and .security == "reality-self" and (.public_port // 0) == 0)' "$NODES_FILE" >/dev/null 2>&1
}

nodes_has_xray() {
  [[ -s $NODES_FILE ]] || return 1
  jq -e '.nodes[] | select(.enabled != false and .proto != "hysteria2")' "$NODES_FILE" >/dev/null 2>&1
}

nodes_has_standalone_tls() {
  [[ -s $NODES_FILE ]] || return 1
  jq -e '.nodes[] | select(.enabled != false and .security == "tls" and .proto != "hysteria2" and (.public_port // 0) > 0)' "$NODES_FILE" >/dev/null 2>&1
}

nodes_has_standalone_tls_fallback() {
  [[ -s $NODES_FILE ]] || return 1
  jq -e '.nodes[] | select(.enabled != false and .security == "tls" and .transport == "tcp" and (.proto == "vless" or .proto == "trojan") and (.public_port // 0) > 0 and (((.feature // "none") | test("vlessenc")) | not))' "$NODES_FILE" >/dev/null 2>&1
}

nodes_steal_count() {
  if [[ -s $NODES_FILE ]] && command -v jq >/dev/null 2>&1; then
    jq -r '[.nodes[] | select(.enabled != false and .security == "reality-steal")] | length' "$NODES_FILE" 2>/dev/null || echo 0
    return 0
  fi
  realities_enabled_count
}

nodes_has_steal_sni() { # nodes_has_steal_sni <sni>
  local sni="${1:-}"
  sni="${sni,,}"
  [[ -n $sni && -s $NODES_FILE ]] || return 1
  jq -e --arg s "$sni" '.nodes[] | select(.enabled != false and .security == "reality-steal" and ((.sni // "") | ascii_downcase) == $s)' "$NODES_FILE" >/dev/null 2>&1
}

nodes_has_shared_steal_sni() { # nodes_has_shared_steal_sni <sni>
  local sni="${1:-}"
  sni="${sni,,}"
  [[ -n $sni && -s $NODES_FILE ]] || return 1
  jq -e --arg s "$sni" '.nodes[] | select(.enabled != false and .security == "reality-steal" and (.public_port // 0) == 0 and ((.sni // "") | ascii_downcase) == $s)' "$NODES_FILE" >/dev/null 2>&1
}

# 列出单 443 架构下的 Xray 内部回环端口（public_port == 0）
nodes_list_xray_ports() {
  if [[ -s $NODES_FILE ]] && command -v jq >/dev/null 2>&1; then
    jq -r '.nodes[] | select(.enabled != false and .proto != "hysteria2" and (.public_port // 0) == 0 and (.port // 0) > 0) | .port' "$NODES_FILE" 2>/dev/null || true
  fi
}

# 列出独立公网端口适配节点的公网 TCP 端口（public_port > 0）
nodes_list_standalone_ports() {
  if [[ -s $NODES_FILE ]] && command -v jq >/dev/null 2>&1; then
    jq -r '.nodes[] | select(.enabled != false and .proto != "hysteria2" and (.public_port // 0) > 0) | .public_port' "$NODES_FILE" 2>/dev/null || true
  fi
}

# 生成唯一节点 ID（n1, n2, ...）
_next_node_id() {
  ensure_nodes_file
  local max_n
  max_n="$(jq -r '[.nodes[] | (.id // "") | select(test("^n[0-9]+$")) | sub("^n";"") | tonumber] | max // 0' "$NODES_FILE" 2>/dev/null || echo 0)"
  printf 'n%s\n' $((max_n + 1))
}

# 分配不冲突的本地回环端口（10443 优先留给 reality-self；其余从 10444 起避开所有已占端口）
allocate_node_port() { # allocate_node_port <security>
  local sec=$1
  ensure_nodes_file
  local used
  used="$(jq -r '.nodes[] | (.port // empty), (.public_port // empty)' "$NODES_FILE" 2>/dev/null || true)"

  if [[ $sec == reality-self ]] && ! grep -qx "$XRAY_SELF_PORT" <<<"$used"; then
    printf '%s\n' "$XRAY_SELF_PORT"
    return 0
  fi

  local p=$XRAY_STEAL_PORT_START
  while :; do
    if (( p != XRAY_PORT && p != NGINX_PORT && p != XRAY_SELF_PORT && p != 80 && p != NGINX_INTERNAL_HTTP_PORT )) \
      && ! grep -qx "$p" <<<"$used" \
      && [[ -z $(ss -Hltn "sport = :$p" 2>/dev/null || true) ]]; then
      printf '%s\n' "$p"
      return 0
    fi
    p=$((p + 1))
    (( p < 65000 )) || die "无法分配空闲的回环端口"
  done
}

# 从独立端口候选池（2053 / 2083 / 2087 / 2096）随机分配一个空闲公网端口；池满时顺延空闲端口
allocate_standalone_port() {
  ensure_nodes_file
  local used
  used="$(jq -r '.nodes[] | (.public_port // empty), (.port // empty)' "$NODES_FILE" 2>/dev/null || true)"

  local -a pool=("${STANDALONE_PORT_POOL[@]}") avail=()
  local p
  for p in "${pool[@]}"; do
    if (( p != XRAY_PORT && p != NGINX_PORT && p != XRAY_SELF_PORT && p != 80 && p != NGINX_INTERNAL_HTTP_PORT )) \
      && ! grep -qx "$p" <<<"$used" \
      && [[ -z $(ss -Hltn "sport = :$p" 2>/dev/null || true) ]]; then
      avail+=("$p")
    fi
  done
  if ((${#avail[@]} > 0)); then
    local idx=$(( RANDOM % ${#avail[@]} ))
    printf '%s\n' "${avail[$idx]}"
    return 0
  fi

  p=2097
  while :; do
    if (( p != XRAY_PORT && p != NGINX_PORT && p != XRAY_SELF_PORT && p != 80 && p != NGINX_INTERNAL_HTTP_PORT )) \
      && ! grep -qx "$p" <<<"$used" \
      && [[ -z $(ss -Hltn "sport = :$p" 2>/dev/null || true) ]]; then
      printf '%s\n' "$p"
      return 0
    fi
    p=$((p + 1))
    (( p < 65000 )) || die "无法分配空闲的独立公网端口"
  done
}

validate_standalone_port() { # validate_standalone_port <port>
  local p="${1:-}"
  check_port "$p" || return 1
  if (( p == 80 || p == XRAY_PORT || p == NGINX_PORT || p == NGINX_INTERNAL_HTTP_PORT || p == XRAY_SELF_PORT )); then
    printf '  ✗ 端口 %s 已被系统保留（80 / %s / %s / %s / %s），请换其他端口（如 2053/2083/2087/2096）。\n' \
      "$p" "$XRAY_PORT" "$NGINX_PORT" "$NGINX_INTERNAL_HTTP_PORT" "$XRAY_SELF_PORT" >&2
    return 1
  fi
  if [[ -s $NODES_FILE ]] && command -v jq >/dev/null 2>&1; then
    if jq -e --argjson p "$p" '.nodes[] | select(.enabled != false and ((.public_port // 0) == $p or (.port // 0) == $p))' "$NODES_FILE" >/dev/null 2>&1; then
      printf '  ✗ 端口 %s 已被节点列表中的其他节点占用，请换一个端口。\n' "$p" >&2
      return 1
    fi
  fi
  return 0
}

# ---- 协议组合兼容性校验器（三态返回） ---------------------------------------
# 校验 <proto> <transport> <security> <feature> [sni]：
#   返回 0 : 完美适配单 443 复用架构
#   返回 1 : 协议/核心本质不支持，彻底拒绝（不可强加）
#   返回 2 : 协议组合本身受 Xray 支持，仅与当前单 443 架构冲突（可通过独立端口适配流强制添加），
#            同时将冲突原因写入全局变量 COMBO_ADAPT_REASON。
COMBO_ADAPT_REASON=''

validate_node_combo() { # validate_node_combo <proto> <transport> <security> <feature> [sni]
  COMBO_ADAPT_REASON=''
  local proto="${1:-}" transport="${2:-}" security="${3:-}" feature="${4:-}" sni="${5:-}"
  proto="${proto,,}" transport="${transport,,}" security="${security,,}" feature="${feature,,}" sni="${sni,,}"

  case $proto in
    vless | vmess | trojan | hysteria2) ;;
    *) printf '  ✗ 本质不支持：未知协议 %s（可选：vless / vmess / trojan / hysteria2）\n' "$proto" >&2; return 1 ;;
  esac

  # 1. Hysteria2 专属规则（本质约束）
  if [[ $proto == hysteria2 ]]; then
    if [[ $transport != quic ]]; then
      printf '  ✗ 本质不支持：Hysteria2 仅支持 quic (UDP) 传输，不支持 %s。\n' "$transport" >&2
      return 1
    fi
    if [[ $security != tls ]]; then
      printf '  ✗ 本质不支持：Hysteria2 仅支持标准 tls 安全层，不支持 %s。\n' "$security" >&2
      return 1
    fi
    if [[ $feature != none ]]; then
      printf '  ✗ 本质不支持：Hysteria2 不支持 Xray 专属特性（%s），请将特性设为 none。\n' "$feature" >&2
      return 1
    fi
    if nodes_has_hy2; then
      printf '  ✗ Hysteria2 (UDP %s) 已在待部署节点列表中，无需重复添加。\n' "$HY2_PORT" >&2
      return 1
    fi
    return 0
  fi

  # 2. Xray 合法枚举值校验（本质约束）
  case $transport in
    tcp | xhttp | ws | grpc) ;;
    *) printf '  ✗ 本质不支持：%s 不支持 %s 传输（可选：tcp / xhttp / ws / grpc）。\n' "$proto" "$transport" >&2; return 1 ;;
  esac

  case $security in
    reality-self | reality-steal | tls) ;;
    *) printf '  ✗ 本质不支持：未知安全层 %s（可选：reality-self / reality-steal / tls）。\n' "$security" >&2; return 1 ;;
  esac

  case $feature in
    none | vision | vlessenc | mldsa65 | vision+vlessenc | vision+mldsa65) ;;
    *) printf '  ✗ 本质不支持：未知特性 %s（可选：none / vision / vlessenc / mldsa65 / vision+vlessenc / vision+mldsa65）。\n' "$feature" >&2; return 1 ;;
  esac

  # 3. REALITY 本质约束：仅 VLESS 支持，且不支持 WebSocket
  if [[ $security == reality-self || $security == reality-steal ]]; then
    if [[ $proto != vless ]]; then
      printf '  ✗ 本质不支持：REALITY 安全层仅支持 VLESS 协议，%s 协议无法使用 REALITY（请改选 tls）。\n' "${proto^^}" >&2
      return 1
    fi
    if [[ $transport == ws ]]; then
      printf '  ✗ 本质不支持：WebSocket (ws) 协议机制上不能与 REALITY 搭配（请改选 tcp / xhttp / grpc，或安全层改选 tls）。\n' >&2
      return 1
    fi
  fi

  # 4. XHTTP 本质约束：仅支持 VLESS
  if [[ $transport == xhttp && $proto != vless ]]; then
    printf '  ✗ 本质不支持：%s 不支持 XHTTP 传输（XHTTP 仅适用于 VLESS；%s 请改选 tcp / ws / grpc）。\n' "${proto^^}" "${proto^^}" >&2
    return 1
  fi

  # 5. 特性本质约束：vision / vlessenc / mldsa65
  if [[ $feature != none && $proto != vless ]]; then
    printf '  ✗ 本质不支持：%s 不支持特性 “%s”（vision / vlessenc / mldsa65 均为 VLESS 专属特性）。\n' "${proto^^}" "$feature" >&2
    return 1
  fi
  if [[ $feature == *vision* && $transport != tcp ]]; then
    printf '  ✗ 本质不支持：XTLS-Vision 流控仅支持 TCP (raw) 传输，%s 传输不可启用 vision。\n' "$transport" >&2
    return 1
  fi
  if [[ $feature == *mldsa65* && $security != reality-self && $security != reality-steal ]]; then
    printf '  ✗ 本质不支持：ML-DSA-65 后量子签名仅适用于 REALITY 安全层，普通 TLS 请改用 vlessenc 或 none。\n' >&2
    return 1
  fi
  if [[ $feature == *vlessenc* && $transport != tcp && $transport != xhttp && $transport != ws && $transport != grpc ]]; then
    printf '  ✗ 本质不支持：VLESS Encryption 不支持当前传输方式。\n' >&2
    return 1
  fi

  # 6. 本质 SNI 误填校验
  if [[ $security == reality-steal && -n $sni ]]; then
    if [[ -n ${DOMAIN:-} && $sni == "$DOMAIN" ]]; then
      printf '  ✗ %s 是主域名，请改选 reality-self 而非 reality-steal。\n' "$sni" >&2
      return 1
    fi
    if [[ -n ${CDN_DOMAIN:-} && $sni == "$CDN_DOMAIN" ]]; then
      printf '  ✗ %s 是已绑定的 CDN 子域名，不能作为外部大站 reality-steal SNI。\n' "$sni" >&2
      return 1
    fi
  fi

  # ---- 以下为「协议本身可行，但与当前单 443 架构冲突」→ 返回 2 触发独立端口适配流 ----

  # 7. 裸 TCP + TLS（如 Trojan+TCP+TLS、VLESS+TCP(Vision)+TLS、VMess+TCP+TLS）
  if [[ $security == tls && $transport == tcp ]]; then
    COMBO_ADAPT_REASON="单 443 端口复用伪装站时，裸 TCP + TLS 无法在 Nginx 8443 上按 HTTP 路径分流"
    return 2
  fi

  # 8. 单 443 Nginx stream 上同一 SNI 已被占用（但可通过独立公网端口新增同 SNI REALITY）
  if [[ $security == reality-self ]]; then
    if nodes_has_shared_reality_self; then
      COMBO_ADAPT_REASON="单 443 分流层上主域名 ${DOMAIN:-主域名} 已绑定一个自偷 REALITY 节点（同 SNI 无法共用 443）"
      return 2
    fi
  elif [[ $security == reality-steal && -n $sni ]]; then
    if nodes_has_shared_steal_sni "$sni"; then
      COMBO_ADAPT_REASON="单 443 分流层上外部大站 ${sni} 已绑定一个 REALITY 节点（同 SNI 无法共用 443）"
      return 2
    fi
  fi

  return 0
}

# 向 nodes.json 追加一条待部署/已部署节点记录（第 11 参数 public_port > 0 表示独立公网端口适配节点）
append_node_record() { # <proto> <transport> <security> <feature> [sni] [port=0] [path=""] [priv=""] [pub=""] [sid=""] [public_port=0]
  local proto="${1:-}" transport="${2:-}" security="${3:-}" feature="${4:-}"
  local sni="${5:-}" port="${6:-0}" path="${7:-}" priv="${8:-}" pub="${9:-}" sid="${10:-}" pub_port="${11:-0}"
  proto="${proto,,}" transport="${transport,,}" security="${security,,}" feature="${feature,,}" sni="${sni,,}"

  ensure_nodes_file
  local id tag target=''
  id="$(_next_node_id)"
  if (( pub_port > 0 )); then
    port="$pub_port"
  fi

  case $security in
    reality-self)
      sni="${sni:-$DOMAIN}"
      tag="${proto}-${transport}-reality-self-${id}"
      target="127.0.0.1:${NGINX_PORT}"
      ;;
    reality-steal)
      tag="${proto}-${transport}-reality-$(sni_to_slug "$sni")-${id}"
      target="${sni}:443"
      ;;
    tls)
      if [[ $proto == hysteria2 ]]; then
        sni="${sni:-$DOMAIN}"
        tag="hysteria2-udp-${id}"
        port="${port:-$HY2_PORT}"
      else
        if [[ $transport == tcp ]]; then
          sni="${sni:-$DOMAIN}"
        else
          sni="${sni:-${CDN_DOMAIN:-$DOMAIN}}"
        fi
        tag="${proto}-${transport}-tls-${id}"
      fi
      ;;
  esac
  if (( pub_port > 0 )); then
    tag="${tag}-p${pub_port}"
  fi

  local tmp="$NODES_FILE.tmp.$$"
  jq --arg id "$id" --arg tag "$tag" --arg proto "$proto" --arg transport "$transport" \
     --arg security "$security" --arg feature "$feature" --arg sni "$sni" --arg target "$target" \
     --argjson port "$port" --argjson pub_port "$pub_port" --arg path "$path" \
     --arg priv "$priv" --arg pub "$pub" --arg sid "$sid" \
     --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    .nodes += [{
      id: $id,
      tag: $tag,
      proto: $proto,
      transport: $transport,
      security: $security,
      feature: $feature,
      sni: $sni,
      target: $target,
      port: $port,
      public_port: $pub_port,
      path: $path,
      private_key: $priv,
      public_key: $pub,
      short_id: $sid,
      enabled: true,
      created_at: $created
    }]
  ' "$NODES_FILE" >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$NODES_FILE"
  printf '%s\n' "$id"
}

node_match_count() { # node_match_count <id_or_sni_or_tag>
  local key="${1:-}"
  key="${key,,}"
  [[ -n $key && -s $NODES_FILE ]] || { echo 0; return 0; }
  jq -r --arg k "$key" '[.nodes[] | select(((.id // "") | ascii_downcase) == $k or ((.sni // "") | ascii_downcase) == $k or ((.tag // "") | ascii_downcase) == $k)] | length' "$NODES_FILE" 2>/dev/null || echo 0
}

remove_node_by_id() { # remove_node_by_id <id_or_sni>
  local key="${1:-}"
  key="${key,,}"
  ensure_nodes_file
  local tmp="$NODES_FILE.tmp.$$"
  jq --arg k "$key" '
    .nodes |= map(select(((.id // "") | ascii_downcase) != $k and ((.sni // "") | ascii_downcase) != $k and ((.tag // "") | ascii_downcase) != $k))
  ' "$NODES_FILE" >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$NODES_FILE"
}

clear_all_nodes() {
  ensure_state_dirs
  local tmp="$NODES_FILE.tmp.$$"
  printf '{\n  "version": 4,\n  "nodes": []\n}\n' >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$NODES_FILE"
}

# 将历史 Phase 1/2/3 的扁平开关（settings.env + realities.json）平滑迁移进 nodes.json（仅在 nodes.json 为空时执行）
migrate_legacy_to_nodes() {
  ensure_nodes_file
  command -v jq >/dev/null 2>&1 || return 0
  local cnt
  cnt="$(jq -r '.nodes | length' "$NODES_FILE" 2>/dev/null || echo 0)"
  (( cnt > 0 )) && return 0

  # 按当前开关生成对应节点（保留已有路径与 realities.json 密钥/端口）
  if [[ ${ENABLE_REALITY_SELF:-1} == 1 ]]; then
    local feat="vision"
    [[ ${PQ_MODE:-none} == vlessenc ]] && feat="vision+vlessenc"
    [[ ${PQ_MODE:-none} == mldsa65 ]] && feat="vision+mldsa65"
    append_node_record vless tcp reality-self "$feat" "$DOMAIN" "$XRAY_SELF_PORT" "" "${PRIVATE_KEY:-}" "${PUBLIC_KEY:-}" "${SHORT_ID:-}" >/dev/null
  fi

  if [[ -s ${REALITIES_FILE:-} ]]; then
    local sni port priv pub sid
    while IFS=$'\x1f' read -r sni port priv pub sid; do
      [[ -n $sni ]] || continue
      append_node_record vless tcp reality-steal vision "$sni" "${port:-0}" "" "$priv" "$pub" "$sid" >/dev/null
    done < <(jq -r '.nodes[] | select(.enabled != false) | [(.sni // ""), ((.port // 0)|tostring), (.private_key // ""), (.public_key // ""), (.short_id // "")] | join("\u001f")' "$REALITIES_FILE" 2>/dev/null || true)
  fi

  if [[ ${ENABLE_HY2:-0} == 1 ]]; then
    append_node_record hysteria2 quic tls none "$DOMAIN" "$HY2_PORT" >/dev/null
  fi
  if [[ ${ENABLE_XHTTP:-0} == 1 ]]; then
    append_node_record vless xhttp tls none "${CDN_DOMAIN:-$DOMAIN}" "$XRAY_XHTTP_PORT" "${XHTTP_PATH:-}" >/dev/null
  fi
  if [[ ${WS_MODE:-none} == vless || ${WS_MODE:-none} == vmess ]]; then
    append_node_record "$WS_MODE" ws tls none "${CDN_DOMAIN:-$DOMAIN}" "$XRAY_WS_PORT" "${WS_PATH:-}" >/dev/null
  fi
  if [[ ${ENABLE_TROJAN:-0} == 1 ]]; then
    append_node_record trojan ws tls none "${CDN_DOMAIN:-$DOMAIN}" "$XRAY_TROJAN_PORT" "${TROJAN_PATH:-}" >/dev/null
  fi
}

# 将 nodes.json 的状态反向同步到兼容开关（便于 status / firewall / verify 快速判断）
sync_flags_from_nodes() {
  [[ -s $NODES_FILE ]] || return 0
  command -v jq >/dev/null 2>&1 || return 0

  if nodes_has_reality_self; then ENABLE_REALITY_SELF=1; else ENABLE_REALITY_SELF=0; fi
  if nodes_has_hy2; then ENABLE_HY2=1; else ENABLE_HY2=0; fi
  if jq -e '.nodes[] | select(.enabled != false and .transport == "xhttp" and .security == "tls")' "$NODES_FILE" >/dev/null 2>&1; then
    ENABLE_XHTTP=1
  else
    ENABLE_XHTTP=0
  fi
  if jq -e '.nodes[] | select(.enabled != false and .proto == "trojan")' "$NODES_FILE" >/dev/null 2>&1; then
    ENABLE_TROJAN=1
  else
    ENABLE_TROJAN=0
  fi
  local ws_p
  ws_p="$(jq -r '.nodes[] | select(.enabled != false and .transport == "ws" and (.proto == "vless" or .proto == "vmess")) | .proto' "$NODES_FILE" | head -n 1 || true)"
  WS_MODE="${ws_p:-none}"
  local pq_f
  pq_f="$(jq -r '.nodes[] | select(.enabled != false and ((.feature // "none") | test("vlessenc|mldsa65"))) | .feature' "$NODES_FILE" | head -n 1 || true)"
  case $pq_f in
    *vlessenc*) PQ_MODE=vlessenc ;;
    *mldsa65*) PQ_MODE=mldsa65 ;;
    *) PQ_MODE=none ;;
  esac
}

# 安装完 Xray 与主凭据后，为 nodes.json 中所有尚未分配端口/路径/密钥的节点补齐运行参数
materialize_nodes_state() {
  migrate_legacy_to_nodes
  ensure_nodes_file

  local id proto transport security feature sni port pub_port path priv pub sid
  local -a ids=()
  mapfile -t ids < <(jq -r '.nodes[].id' "$NODES_FILE")

  local nginx_target="127.0.0.1:${NGINX_PORT}"
  case $NGINX_LISTEN in
    0.0.0.0) nginx_target="127.0.0.1:$NGINX_PORT" ;;
    ::) nginx_target="[::1]:$NGINX_PORT" ;;
    *:*) nginx_target="[$NGINX_LISTEN]:$NGINX_PORT" ;;
    *) nginx_target="$NGINX_LISTEN:$NGINX_PORT" ;;
  esac

  for id in "${ids[@]}"; do
    IFS=$'\x1f' read -r proto transport security feature sni port pub_port path priv pub sid < <(
      jq -r --arg id "$id" '.nodes[] | select(.id == $id) | [
        (.proto // ""), (.transport // ""), (.security // ""), (.feature // "none"), (.sni // ""),
        ((.port // 0)|tostring), ((.public_port // 0)|tostring),
        (.path // ""), (.private_key // ""), (.public_key // ""), (.short_id // "")
      ] | join("\u001f")' "$NODES_FILE"
    )
    local target=""

    # 1. 补齐 SNI、目标与端口
    if [[ $proto == hysteria2 ]]; then
      sni="$DOMAIN"
      port="$HY2_PORT"
      pub_port=0
    elif [[ $security == reality-self ]]; then
      sni="$DOMAIN"
      target="$nginx_target"
      if (( pub_port > 0 )); then
        port="$pub_port"
      else
        port="$XRAY_SELF_PORT"
      fi
      # 自偷主力继承 $CRED_FILE 凭据，保证老链接永不失效
      priv="$PRIVATE_KEY"
      pub="$PUBLIC_KEY"
      sid="$SHORT_ID"
      # 若选了 mldsa65 但证书链 < 3500B，自动平滑降级为 vlessenc 避免静默失败
      if [[ $feature == *mldsa65* ]]; then
        local der_bytes
        der_bytes="$(cert_chain_der_bytes "$CERT_FULLCHAIN")"
        if (( der_bytes > 0 && der_bytes < 3500 )); then
          warn "节点 $id：自偷证书链约 ${der_bytes}B（< 3500B），Xray ML-DSA-65 会静默失败，已自动切换为 vlessenc (ML-KEM-768)。"
          feature="${feature//mldsa65/vlessenc}"
        fi
      fi
    elif [[ $security == reality-steal ]]; then
      target="${sni}:443"
      if (( pub_port > 0 )); then
        port="$pub_port"
      elif (( port == 0 )); then
        port="$(allocate_node_port reality-steal)"
      fi
      if [[ ! $priv =~ ^[A-Za-z0-9_-]{43}$ || ! $pub =~ ^[A-Za-z0-9_-]{43}$ || -z $sid ]]; then
        local keyset
        keyset="$(generate_reality_keyset)"
        IFS=$'\t' read -r priv pub sid <<<"$keyset"
      fi
      if [[ $feature == *mldsa65* ]]; then
        local r_der
        r_der="$(remote_cert_chain_der_bytes "$sni" 443)"
        if (( r_der > 0 && r_der < 3500 )); then
          warn "节点 $id：外部大站 $sni 证书链约 ${r_der}B（< 3500B），Xray ML-DSA-65 会静默失败，已自动切换为 vlessenc (ML-KEM-768)。"
          feature="${feature//mldsa65/vlessenc}"
        fi
      fi
    else
      # 普通 TLS 传输（xhttp / ws / grpc 可走 CDN 子域名；独立端口裸 tcp+tls 仅直连主域名）
      if [[ $transport == tcp ]]; then
        sni="$DOMAIN"
      else
        sni="${CDN_DOMAIN:-$DOMAIN}"
      fi
      if (( pub_port > 0 )); then
        port="$pub_port"
      elif (( port == 0 )); then
        port="$(allocate_node_port tls)"
      fi
    fi

    # 2. 补齐传输路径（xhttp / ws / grpc）
    if [[ $transport == xhttp && -z $path ]]; then
      path="/xh-$(gen_random_token 6)"
    elif [[ $transport == ws && -z $path ]]; then
      path="/ws-$(gen_random_token 6)"
    elif [[ $transport == grpc && -z $path ]]; then
      path="gr-$(gen_random_token 6)"
    fi

    local tmp="$NODES_FILE.tmp.$$"
    jq --arg id "$id" --arg sni "$sni" --arg target "$target" --arg feature "$feature" \
       --argjson port "$port" --argjson pub_port "$pub_port" --arg path "$path" \
       --arg priv "$priv" --arg pub "$pub" --arg sid "$sid" '
      .nodes |= map(if .id == $id then
        .sni = $sni | .target = $target | .feature = $feature | .port = $port | .public_port = $pub_port |
        .path = $path | .private_key = $priv | .public_key = $pub | .short_id = $sid
      else . end)
    ' "$NODES_FILE" >"$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$NODES_FILE"
  done

  sync_flags_from_nodes
  # 若有任意节点启用了 vlessenc / mldsa65，确保后量子密钥已生成
  if jq -e '.nodes[] | select(.enabled != false and ((.feature // "none") | test("vlessenc|mldsa65")))' "$NODES_FILE" >/dev/null 2>&1; then
    ensure_pq_keys_for_nodes
  fi
}

# 打印当前节点列表（供交互构建器与 `srd node list` 共用）
print_nodes_table() {
  ensure_nodes_file
  local cnt
  cnt="$(nodes_count)"
  printf '\n%s\n' "${C_BOLD}当前节点列表（共 ${cnt} 个）：${C_RESET}"
  if (( cnt == 0 )); then
    printf '  （暂无节点，请先添加至少 1 个节点）\n'
    return 0
  fi
  printf '  %-5s %-10s %-8s %-14s %-16s %-26s %s\n' 'ID' '协议' '传输' '安全层' '特性' 'SNI/Host' '端口/路径'
  local id proto tr sec feat sni port pub_port path port_disp extra
  while IFS=$'\x1f' read -r id proto tr sec feat sni port pub_port path; do
    [[ -n $id ]] || continue
    if [[ $proto == hysteria2 ]]; then
      extra="UDP:${HY2_PORT}"
    elif (( pub_port > 0 )); then
      if [[ -n $path ]]; then
        extra="独立TCP:${pub_port} (${path})"
      else
        extra="独立TCP:${pub_port}"
      fi
    else
      if [[ -n $port && $port != 0 ]]; then port_disp="$port"; else port_disp="auto"; fi
      if [[ -n $path ]]; then
        extra=":${port_disp} (${path})"
      else
        extra=":${port_disp}"
      fi
    fi
    printf '  %-5s %-10s %-8s %-14s %-16s %-26s %s\n' \
      "$id" "$proto" "$tr" "$sec" "$feat" "${sni:-$DOMAIN}" "$extra"
  done < <(jq -r '.nodes[] | select(.enabled != false) | [(.id // ""), (.proto // ""), (.transport // ""), (.security // ""), (.feature // "none"), (.sni // ""), ((.port // 0)|tostring), ((.public_port // 0)|tostring), (.path // "")] | join("\u001f")' "$NODES_FILE" 2>/dev/null || true)
}

# 架构冲突时的独立端口适配交互流（组合本身可行，仅不能复用单 443）
_prompt_standalone_adaptation() { # _prompt_standalone_adaptation <输出端口变量名> <proto> <transport> <security> <feature>
  local __out=$1 proto=$2 transport=$3 security=$4 feature=$5
  printf '\n%s\n' "${C_WARN}[架构适配提示]${C_RESET} 组合（${proto} + ${transport} + ${security} + ${feature}）协议本身受 Xray 支持，仅与当前「单 443 复用架构」不兼容："
  printf '  · 冲突原因：%s\n' "$COMBO_ADAPT_REASON"
  printf '  · 适配方案：为其分配独立公网 TCP 端口（随机端口池：2053 / 2083 / 2087 / 2096，均兼容 Cloudflare HTTPS 端口），\n'
  printf '             由 Xray 直接监听并复用本机 ECC 证书，不经过 443 分流，仍自动生成全端分享链接/二维码/Clash/sing-box 与 E2E 自检。\n'
  printf '  · 提醒    ：独立端口会额外开放一个公网 TCP 端口，请在云商防火墙/安全组同步放行。\n'
  if ! ask_yn "  是否强制添加为独立公网端口节点？[y/N] " n; then
    log "已取消添加该节点"
    return 1
  fi
  local auto_port chosen=''
  auto_port="$(allocate_standalone_port)"
  while :; do
    prompt_input chosen "  请输入独立公网 TCP 端口（推荐 2053/2083/2087/2096）[回车 = ${auto_port}]："
    chosen="${chosen:-$auto_port}"
    if validate_standalone_port "$chosen"; then
      printf -v "$__out" '%s' "$chosen"
      return 0
    fi
  done
}

# ---- 交互式自由搭配单节点添加流（协议 → 传输 → 安全 → 特性 → 自动校验） ----
prompt_custom_combo_node() {
  printf '\n%s\n' "${C_BOLD}-- 自由搭配新建节点 --${C_RESET}"

  # 1. 协议
  printf '%s\n' "  [1/4] 选择协议： 1) vless（推荐）  2) vmess  3) trojan  4) hysteria2 (UDP QUIC)"
  local p_pick='' proto=''
  prompt_input p_pick "  请选择协议 [回车 = 1]："
  case "${p_pick:-1}" in
    1 | vless) proto=vless ;;
    2 | vmess) proto=vmess ;;
    3 | trojan) proto=trojan ;;
    4 | hysteria2 | hy2) proto=hysteria2 ;;
    *) warn "无效选项 “$p_pick”"; return 1 ;;
  esac

  local transport='' security='' feature='' sni=''
  if [[ $proto == hysteria2 ]]; then
    transport=quic
    security=tls
    feature=none
    sni="$DOMAIN"
    log "Hysteria2 已自动匹配：quic (UDP ${HY2_PORT}) + tls"
  else
    # 2. 传输方式
    printf '%s\n' "  [2/4] 选择传输方式： 1) tcp (raw)  2) xhttp  3) ws (WebSocket)  4) grpc"
    local t_pick=''
    prompt_input t_pick "  请选择传输方式 [回车 = 1]："
    case "${t_pick:-1}" in
      1 | tcp | raw) transport=tcp ;;
      2 | xhttp) transport=xhttp ;;
      3 | ws) transport=ws ;;
      4 | grpc) transport=grpc ;;
      *) warn "无效选项 “$t_pick”"; return 1 ;;
    esac

    # 3. 安全性
    printf '%s\n' "  [3/4] 选择安全性： 1) reality-self（自偷主域名）  2) reality-steal（偷外部大站）  3) tls（标准 TLS，支持过 CDN）"
    local s_pick=''
    prompt_input s_pick "  请选择安全性 [回车 = 1]："
    case "${s_pick:-1}" in
      1 | reality-self | self) security=reality-self; sni="$DOMAIN" ;;
      2 | reality-steal | steal) security=reality-steal ;;
      3 | tls) security=tls; if [[ $transport == tcp ]]; then sni="$DOMAIN"; else sni="${CDN_DOMAIN:-$DOMAIN}"; fi ;;
      *) warn "无效选项 “$s_pick”"; return 1 ;;
    esac

    # 4. 特性
    printf '%s\n' "  [4/4] 选择特性（后量子仅建议纯 Xray/v2rayN/v2rayNG，Shadowrocket/标准 Clash 暂不支持）："
    printf '%s\n' "        0) none（无，默认）"
    printf '%s\n' "        1) vision（XTLS-Vision 流控，仅 VLESS+TCP）"
    printf '%s\n' "        2) vision+vlessenc（Vision + ML-KEM-768 后量子协议加密）"
    printf '%s\n' "        3) vision+mldsa65（Vision + REALITY ML-DSA-65 后量子签名，需目标证书链 >=3500B）"
    printf '%s\n' "        4) vlessenc（纯 ML-KEM-768 后量子，可用于 VLESS+XHTTP/WS/gRPC）"
    printf '%s\n' "        5) mldsa65（纯 ML-DSA-65 后量子签名，可用于 VLESS+XHTTP/gRPC+REALITY）"
    local f_pick=''
    prompt_input f_pick "  请选择特性 [回车 = 0]："
    case "${f_pick:-0}" in
      0 | none) feature=none ;;
      1 | vision) feature=vision ;;
      2 | vision+vlessenc) feature=vision+vlessenc ;;
      3 | vision+mldsa65) feature=vision+mldsa65 ;;
      4 | vlessenc) feature=vlessenc ;;
      5 | mldsa65) feature=mldsa65 ;;
      *) warn "无效选项 “$f_pick”"; return 1 ;;
    esac
  fi

  # 先做基础组合兼容性校验（0=单443适配，1=本质不支持拒绝，2=可走独立公网端口适配流）
  local v_rc=0 pub_port=0
  validate_node_combo "$proto" "$transport" "$security" "$feature" "$sni" || v_rc=$?
  if (( v_rc == 1 )); then
    return 1
  elif (( v_rc == 2 )); then
    _prompt_standalone_adaptation pub_port "$proto" "$transport" "$security" "$feature" || return 1
  fi

  # 若是 reality-steal，现在选择外部大站 SNI（支持 auto 在线调用 SNI-TLS-test 或手填）
  if [[ $security == reality-steal ]]; then
    local pick_sni=''
    printf '%s\n' "  请输入要偷取的外部大站域名（输入 auto 将在线调用 SNI-TLS-test 自动优选最快大站）："
    prompt_input pick_sni "  外部大站 SNI [回车 = auto]："
    pick_sni="${pick_sni:-auto}"
    if [[ ${pick_sni,,} == auto ]]; then
      if declare -F run_sni_tls_test >/dev/null 2>&1 && run_sni_tls_test -n 10 && [[ -n ${LAST_SNI_RECOMMENDED:-} ]]; then
        sni="${LAST_SNI_RECOMMENDED,,}"
        log "已自动优选外部大站：$sni"
      else
        warn "自动优选未获取到结果，请手工输入目标域名。"
        prompt_input sni "  请输入外部大站域名（如 www.nvidia.com）："
        sni="${sni,,}"
      fi
    else
      sni="${pick_sni,,}"
    fi
    check_domain "$sni" || return 1
    local v_rc2=0
    validate_node_combo "$proto" "$transport" "$security" "$feature" "$sni" || v_rc2=$?
    if (( v_rc2 == 1 )); then
      return 1
    elif (( v_rc2 == 2 )) && (( pub_port == 0 )); then
      _prompt_standalone_adaptation pub_port "$proto" "$transport" "$security" "$feature" || return 1
    fi
  fi

  local new_id
  new_id="$(append_node_record "$proto" "$transport" "$security" "$feature" "$sni" "$pub_port" "" "" "" "" "$pub_port")"
  if (( pub_port > 0 )); then
    ok "已以独立端口模式添加节点：[$new_id] ${proto} + ${transport} + ${security} + ${feature}（公网 TCP:${pub_port}，SNI: ${sni:-$DOMAIN}）"
  else
    ok "已添加到待部署节点列表：[$new_id] ${proto} + ${transport} + ${security} + ${feature}（SNI: ${sni:-$DOMAIN}）"
  fi
  return 0
}

# 快捷模板添加单节点
prompt_quick_template_node() {
  printf '\n%s\n' "${C_BOLD}-- 从快捷模板添加节点 --${C_RESET}"
  printf '%s\n' "  1) 自偷主力       : VLESS + TCP(Vision) + REALITY-self"
  printf '%s\n' "  2) 外部大站       : VLESS + TCP(Vision) + REALITY-steal（可自动优选）"
  printf '%s\n' "  3) 晚高峰提速     : Hysteria2 (UDP ${HY2_PORT} QUIC + TLS)"
  printf '%s\n' "  4) Xray新传输/CDN : VLESS + XHTTP + TLS"
  printf '%s\n' "  5) 经典CDN备选    : VLESS + WS + TLS"
  printf '%s\n' "  6) 经典VMess/CDN  : VMess + WS + TLS"
  printf '%s\n' "  7) Trojan/CDN     : Trojan + WS + TLS"
  printf '%s\n' "  8) Trojan gRPC    : Trojan + gRPC + TLS"
  printf '%s\n' "  9) 后量子极客     : VLESS + XHTTP + TLS + ML-KEM-768 (vlessenc)"

  local t='' sni='' new_id=''
  prompt_input t "  请选择快捷模板 [1-9，回车返回]："
  [[ -n $t ]] || return 0
  case $t in
    1) local rc1=0 pp1=0
       validate_node_combo vless tcp reality-self vision "$DOMAIN" || rc1=$?
       if (( rc1 == 1 )); then return 1; fi
       if (( rc1 == 2 )); then _prompt_standalone_adaptation pp1 vless tcp reality-self vision || return 1; fi
       new_id="$(append_node_record vless tcp reality-self vision "$DOMAIN" "$pp1" "" "" "" "" "$pp1")" ;;
    2) local pick_sni='' rc2=0 pp2=0
       prompt_input pick_sni "  请输入外部大站域名（回车 = auto 在线优选）："
       pick_sni="${pick_sni:-auto}"
       if [[ ${pick_sni,,} == auto ]]; then
         if declare -F run_sni_tls_test >/dev/null 2>&1 && run_sni_tls_test -n 10 && [[ -n ${LAST_SNI_RECOMMENDED:-} ]]; then
           sni="${LAST_SNI_RECOMMENDED,,}"
           log "已自动优选外部大站：$sni"
         else
           warn "自动优选未获取到结果，请手工输入目标域名。"
           prompt_input sni "  请输入外部大站域名（如 www.nvidia.com）："
           sni="${sni,,}"
         fi
       else
         sni="${pick_sni,,}"
       fi
       check_domain "$sni" || return 1
       validate_node_combo vless tcp reality-steal vision "$sni" || rc2=$?
       if (( rc2 == 1 )); then return 1; fi
       if (( rc2 == 2 )); then _prompt_standalone_adaptation pp2 vless tcp reality-steal vision || return 1; fi
       new_id="$(append_node_record vless tcp reality-steal vision "$sni" "$pp2" "" "" "" "" "$pp2")" ;;
    3) validate_node_combo hysteria2 quic tls none "$DOMAIN" || return 1
       new_id="$(append_node_record hysteria2 quic tls none "$DOMAIN" "$HY2_PORT")" ;;
    4) validate_node_combo vless xhttp tls none || return 1
       new_id="$(append_node_record vless xhttp tls none "${CDN_DOMAIN:-$DOMAIN}")" ;;
    5) validate_node_combo vless ws tls none || return 1
       new_id="$(append_node_record vless ws tls none "${CDN_DOMAIN:-$DOMAIN}")" ;;
    6) validate_node_combo vmess ws tls none || return 1
       new_id="$(append_node_record vmess ws tls none "${CDN_DOMAIN:-$DOMAIN}")" ;;
    7) validate_node_combo trojan ws tls none || return 1
       new_id="$(append_node_record trojan ws tls none "${CDN_DOMAIN:-$DOMAIN}")" ;;
    8) validate_node_combo trojan grpc tls none || return 1
       new_id="$(append_node_record trojan grpc tls none "${CDN_DOMAIN:-$DOMAIN}")" ;;
    9) validate_node_combo vless xhttp tls vlessenc || return 1
       new_id="$(append_node_record vless xhttp tls vlessenc "${CDN_DOMAIN:-$DOMAIN}")" ;;
    *) warn "无效模板编号：$t"; return 1 ;;
  esac
  ok "已从模板添加节点 [$new_id]"
}

# 多交互流添加式循环主界面（先从空列表或现有列表开始，支持反复添加快捷模板 / 自由搭配 / 删除）
run_interactive_node_builder() {
  ensure_nodes_file
  # 若列表为空，默认预填一条自偷主力作为起点（用户也可删掉重搭）
  if (( $(nodes_count) == 0 )); then
    append_node_record vless tcp reality-self vision "$DOMAIN" "$XRAY_SELF_PORT" >/dev/null
  fi

  while :; do
    print_nodes_table
    printf '\n%s\n' "请选择操作："
    printf '%s\n' "  1) 从快捷模板添加一个节点"
    printf '%s\n' "  2) 自由搭配新建节点（协议 → 传输方式 → 安全性 → 特性，自动校验兼容性）"
    printf '%s\n' "  3) 删除某个已添加的节点"
    printf '%s\n' "  4) 清空节点列表重新搭配"
    printf '%s\n' "  0) 确认以上节点清单，继续下一步（回车 = 0）"

    local op='' del_id=''
    prompt_input op "请输入操作编号 [回车 = 0]："
    op="${op:-0}"
    case $op in
      1) prompt_quick_template_node || true ;;
      2) prompt_custom_combo_node || true ;;
      3)
        prompt_input del_id "请输入要删除的节点 ID（推荐，如 n1）或外部大站 SNI："
        if [[ -n $del_id ]]; then
          local mcnt
          mcnt="$(node_match_count "$del_id")"
          if (( mcnt == 0 )); then
            warn "未找到匹配 “$del_id” 的节点，请对照上方列表中的 ID 输入。"
          elif (( mcnt > 1 )) && [[ ${del_id,,} != n[0-9]* ]]; then
            warn "“$del_id” 同时匹配了 ${mcnt} 个节点，为防误删请改用精确节点 ID（如 n1 / n2）。"
          else
            remove_node_by_id "$del_id"
            ok "已移除节点 $del_id"
          fi
        fi
        ;;
      4)
        clear_all_nodes
        ok "已清空节点列表"
        ;;
      0)
        if (( $(nodes_count) == 0 )); then
          warn "节点列表为空，请至少添加 1 个节点再继续。"
          continue
        fi
        break
        ;;
      *)
        warn "无效操作：$op"
        ;;
    esac
  done
  sync_flags_from_nodes
}

# 应用 3 套快捷预设直接写入 nodes.json
apply_preset_nodes() { # apply_preset_nodes <1|2|3>
  local preset=$1
  clear_all_nodes
  case $preset in
    1)
      append_node_record vless tcp reality-self vision "$DOMAIN" "$XRAY_SELF_PORT" >/dev/null
      append_node_record hysteria2 quic tls none "$DOMAIN" "$HY2_PORT" >/dev/null
      ;;
    2)
      append_node_record vless tcp reality-self vision "$DOMAIN" "$XRAY_SELF_PORT" >/dev/null
      append_node_record hysteria2 quic tls none "$DOMAIN" "$HY2_PORT" >/dev/null
      append_node_record vless xhttp tls none "${CDN_DOMAIN:-$DOMAIN}" >/dev/null
      ;;
    3)
      append_node_record vless tcp reality-self vision "$DOMAIN" "$XRAY_SELF_PORT" >/dev/null
      ;;
  esac
  sync_flags_from_nodes
}
