#!/usr/bin/env bash
# lib/state.sh -- 状态管理（users.json / realities.json / pq-keys.json）、旧版平滑迁移、快照与失败自动回滚。
# 依赖：config.sh, lib/common.sh

LAST_SNAPSHOT_DIR=''

ensure_state_dirs() {
  local d
  for d in "$STATE_DIR" "$EXPORT_DIR"; do
    [[ -d $d ]] || install -d -m 700 "$d"
  done
}

# 生成高熵随机 URL 安全字符串（用于路径、密码、订阅 Token）
gen_random_token() { # gen_random_token [字节数，默认 16 → 32 位十六进制]
  openssl rand -hex "${1:-16}"
}

# 确保已启用协议对应的隐藏路径与订阅 Token 已生成并持久化
ensure_protocol_tokens() {
  local changed=0
  if [[ $ENABLE_XHTTP == 1 && -z $XHTTP_PATH ]]; then
    XHTTP_PATH="/xh-$(gen_random_token 8)"
    changed=1
  fi
  if [[ $WS_MODE != none && -z $WS_PATH ]]; then
    WS_PATH="/ws-$(gen_random_token 8)"
    changed=1
  fi
  if [[ $ENABLE_TROJAN == 1 && -z $TROJAN_PATH ]]; then
    TROJAN_PATH="/tj-$(gen_random_token 8)"
    changed=1
  fi
  if [[ $ENABLE_SUB == 1 && -z $SUB_TOKEN ]]; then
    SUB_TOKEN="$(gen_random_token 16)"
    changed=1
  fi
  if (( changed )) && declare -F save_settings >/dev/null 2>&1; then
    save_settings
  fi
}

# 旧版 /root/reality-deploy 配置自动迁移
migrate_legacy_state() {
  ensure_state_dirs
  if [[ ! -s $SETTINGS_FILE ]]; then
    local legacy=''
    if [[ -r $LEGACY_INSTALL_DIR/settings.env ]]; then
      legacy="$LEGACY_INSTALL_DIR/settings.env"
    elif [[ -n ${HERE:-} && -r $HERE/settings.env && $HERE/settings.env != "$SETTINGS_FILE" ]]; then
      legacy="$HERE/settings.env"
    fi
    if [[ -n $legacy ]]; then
      install -m 600 "$legacy" "$SETTINGS_FILE"
      log "已自动从旧版迁移配置：$legacy → $SETTINGS_FILE"
      load_settings
    fi
  fi
}

# ---- 多用户状态管理（$USERS_FILE） -----------------------------------------
# 同步主凭据到 users.json，同时为每个缺少 password 的用户补全高熵密码（供 Hysteria2 / Trojan 共用）
sync_users_state() {
  ensure_state_dirs
  [[ -n ${UUID:-} && -n ${SHORT_ID:-} ]] || return 0
  command -v jq >/dev/null 2>&1 || return 0

  local default_pass
  default_pass="$(gen_random_token 12)"
  local tmp="$USERS_FILE.tmp.$$"
  if [[ -s $USERS_FILE ]] && jq -e '.users | type == "array"' "$USERS_FILE" >/dev/null 2>&1; then
    jq --arg uuid "$UUID" --arg sid "$SHORT_ID" --arg pass "$default_pass" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
      .version = 3 |
      if (.users | map(select(.name == "default")) | length) > 0 then
        .users |= map(
          if .name == "default" then
            .uuid = $uuid | .short_id = $sid | .password = (if (.password // "") != "" then .password else $pass end)
          else
            .password = (if (.password // "") != "" then .password else $pass end)
          end
        )
      else
        .users = [{"name": "default", "uuid": $uuid, "short_id": $sid, "password": $pass, "created_at": $now}] + .users
      end
    ' "$USERS_FILE" >"$tmp"
  else
    jq -n --arg uuid "$UUID" --arg sid "$SHORT_ID" --arg pass "$default_pass" --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{
      version: 3,
      created_at: $created,
      users: [
        { name: "default", uuid: $uuid, short_id: $sid, password: $pass, created_at: $created }
      ]
    }' >"$tmp"
  fi
  chmod 600 "$tmp"
  mv -f "$tmp" "$USERS_FILE"
}

users_count() {
  [[ -s $USERS_FILE ]] || { echo 0; return 0; }
  jq -r '.users | length' "$USERS_FILE" 2>/dev/null || echo 0
}

user_exists() { # user_exists <用户名>
  local name=$1
  [[ -s $USERS_FILE ]] || return 1
  jq -e --arg n "$name" '.users[] | select(.name == $n)' "$USERS_FILE" >/dev/null 2>&1
}

# 读取指定用户的凭据（TAB 分隔：name\tuuid\tshort_id\tpassword）
get_user_record() { # get_user_record <用户名>
  local name="${1:-default}"
  if [[ -s $USERS_FILE ]] && command -v jq >/dev/null 2>&1; then
    jq -r --arg n "$name" '.users[] | select(.name == $n) | [.name, .uuid, .short_id, (.password // "")] | @tsv' "$USERS_FILE" 2>/dev/null | head -n 1
  elif [[ $name == default ]]; then
    printf 'default\t%s\t%s\t\n' "${UUID:-}" "${SHORT_ID:-}"
  fi
}

add_user_record() { # add_user_record <用户名> <uuid> <short_id> <password>
  local name=$1 u=$2 sid=$3 pass=$4
  ensure_state_dirs
  local tmp="$USERS_FILE.tmp.$$"
  jq --arg n "$name" --arg u "$u" --arg s "$sid" --arg p "$pass" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    .users += [{ name: $n, uuid: $u, short_id: $s, password: $p, created_at: $now }]
  ' "$USERS_FILE" >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$USERS_FILE"
}

remove_user_record() { # remove_user_record <用户名>
  local name=$1
  local tmp="$USERS_FILE.tmp.$$"
  jq --arg n "$name" '.users |= map(select(.name != $n))' "$USERS_FILE" >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$USERS_FILE"
}

# ---- 外部优选大站 REALITY 状态管理（$REALITIES_FILE） -----------------------
ensure_realities_file() {
  ensure_state_dirs
  if [[ ! -s $REALITIES_FILE ]]; then
    local tmp="$REALITIES_FILE.tmp.$$"
    printf '{\n  "version": 2,\n  "nodes": []\n}\n' >"$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$REALITIES_FILE"
  fi
}

realities_enabled_count() {
  [[ -s $REALITIES_FILE ]] || { echo 0; return 0; }
  jq -r '[.nodes[] | select(.enabled != false)] | length' "$REALITIES_FILE" 2>/dev/null || echo 0
}

reality_sni_exists() { # reality_sni_exists <sni>
  local sni="${1,,}"
  [[ -s $REALITIES_FILE ]] || return 1
  jq -e --arg sni "$sni" '.nodes[] | select((.sni | ascii_downcase) == $sni)' "$REALITIES_FILE" >/dev/null 2>&1
}

# 分配尚未占用的回环端口（跳过所有固定保留端口）
allocate_steal_reality_port() {
  ensure_realities_file
  local p=$XRAY_STEAL_PORT_START used
  used="$(jq -r '.nodes[].port // empty' "$REALITIES_FILE" 2>/dev/null || true)"
  while :; do
    if (( p != XRAY_PORT && p != NGINX_PORT && p != XRAY_SELF_PORT && p != 80 \
        && p != XRAY_XHTTP_PORT && p != XRAY_WS_PORT && p != XRAY_TROJAN_PORT && p != NGINX_INTERNAL_HTTP_PORT )) \
      && ! grep -qx "$p" <<<"$used" \
      && [[ -z $(ss -Hltn "sport = :$p" 2>/dev/null || true) ]]; then
      printf '%s\n' "$p"
      return 0
    fi
    p=$((p + 1))
    (( p < 65000 )) || die "无法分配空闲的回环 REALITY 端口"
  done
}

sni_to_slug() {
  printf '%s' "${1,,}" | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//'
}

add_reality_node_record() { # add_reality_node_record <sni> <port> <priv> <pub> <sid>
  local sni="${1,,}" port=$2 priv=$3 pub=$4 sid=$5
  local tag="reality-steal-$(sni_to_slug "$sni")"
  local target="${sni}:443"
  ensure_realities_file
  local tmp="$REALITIES_FILE.tmp.$$"
  jq --arg tag "$tag" --arg sni "$sni" --arg target "$target" --argjson port "$port" \
     --arg priv "$priv" --arg pub "$pub" --arg sid "$sid" \
     --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    .nodes += [{
      tag: $tag,
      sni: $sni,
      target: $target,
      port: $port,
      private_key: $priv,
      public_key: $pub,
      short_id: $sid,
      enabled: true,
      created_at: $created
    }]
  ' "$REALITIES_FILE" >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$REALITIES_FILE"
}

remove_reality_node_record() { # remove_reality_node_record <sni>
  local sni="${1,,}"
  ensure_realities_file
  local tmp="$REALITIES_FILE.tmp.$$"
  jq --arg sni "$sni" '.nodes |= map(select((.sni | ascii_downcase) != $sni))' "$REALITIES_FILE" >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$REALITIES_FILE"
}

list_steal_reality_ports() {
  [[ -s $REALITIES_FILE ]] || return 0
  jq -r '.nodes[] | select(.enabled != false) | .port' "$REALITIES_FILE" 2>/dev/null || true
}

# ---- 后量子密钥状态（$PQ_KEYS_FILE） ----------------------------------------
pq_key_field() { # pq_key_field <jq_field>
  [[ -s $PQ_KEYS_FILE ]] || return 0
  jq -r --arg f "$1" '.[$f] // empty' "$PQ_KEYS_FILE" 2>/dev/null || true
}

# ---- 配置快照与失败自动回滚 -------------------------------------------------
snapshot_before_change() { # snapshot_before_change [label]
  local label=${1:-deploy}
  local snap="$BACKUP_DIR/snapshot-${label}-$(date +%Y%m%d-%H%M%S)"
  LAST_SNAPSHOT_DIR=''

  local copied=0 p rel
  for p in \
    "$XRAY_CONF_DIR/config.json" \
    "$CRED_FILE" \
    "$XRAY_UNIT" \
    "$NGINX_MAIN_CONF" \
    "$NGINX_HTTP_CONF" \
    "$NGINX_SSL_CONF" \
    "$NGINX_INTERNAL_HTTP_CONF" \
    "$NGINX_STREAM_CONF" \
    "$HY2_CONF" \
    "$HY2_UNIT" \
    "$SINGBOX_CONF" \
    "$SINGBOX_UNIT" \
    "$SETTINGS_FILE" \
    "$USERS_FILE" \
    "$NODES_FILE" \
    "$REALITIES_FILE" \
    "$PQ_KEYS_FILE"; do
    if [[ -e $p ]]; then
      if (( ! copied )); then
        install -d -m 700 "$snap"
        copied=1
      fi
      rel="${p#/}"
      install -d -m 700 "$snap/fs/$(dirname "$rel")"
      cp -a "$p" "$snap/fs/$rel"
    fi
  done

  if (( copied )); then
    if [[ -L "$NGINX_STREAM_ENABLED_DIR/$(basename "$NGINX_STREAM_CONF")" ]]; then
      echo 1 >"$snap/had_stream_link"
    else
      echo 0 >"$snap/had_stream_link"
    fi
    LAST_SNAPSHOT_DIR="$snap"
    log "变更前已备份当前配置快照 → $snap"
    # 自动轮转历史快照，仅保留最近 20 份，避免长期运维堆积
    ls -1dt "$BACKUP_DIR"/snapshot-* 2>/dev/null | tail -n +21 | xargs -r rm -rf || true
  fi
}

rollback_from_snapshot() { # rollback_from_snapshot <snap_dir>
  local snap="${1:-$LAST_SNAPSHOT_DIR}"
  if [[ -z $snap || ! -d $snap/fs ]]; then
    warn "未找到可回滚的快照目录，请手动检查配置。"
    return 1
  fi
  warn "正在从快照自动回滚配置：$snap"
  local p rel
  for p in \
    "$XRAY_CONF_DIR/config.json" \
    "$NGINX_MAIN_CONF" \
    "$NGINX_HTTP_CONF" \
    "$NGINX_SSL_CONF" \
    "$NGINX_INTERNAL_HTTP_CONF" \
    "$NGINX_STREAM_CONF" \
    "$HY2_CONF" \
    "$SINGBOX_CONF" \
    "$SETTINGS_FILE" \
    "$USERS_FILE" \
    "$NODES_FILE" \
    "$REALITIES_FILE" \
    "$PQ_KEYS_FILE"; do
    rel="${p#/}"
    if [[ -e "$snap/fs/$rel" ]]; then
      install -d -m 755 "$(dirname "$p")"
      cp -a "$snap/fs/$rel" "$p"
    fi
  done

  if [[ $(cat "$snap/had_stream_link" 2>/dev/null || echo 0) == 1 ]]; then
    ln -sfn "$NGINX_STREAM_CONF" "$NGINX_STREAM_ENABLED_DIR/$(basename "$NGINX_STREAM_CONF")"
  else
    rm -f "$NGINX_STREAM_ENABLED_DIR/$(basename "$NGINX_STREAM_CONF")" "$NGINX_STREAM_CONF"
  fi

  if command -v nginx >/dev/null 2>&1 && nginx -t -q 2>/dev/null; then
    systemctl reload-or-restart nginx >/dev/null 2>&1 || true
  fi
  if [[ -f $XRAY_CONF_DIR/config.json ]]; then
    systemctl restart xray >/dev/null 2>&1 || true
  fi
  if [[ -f $HY2_CONF ]] && systemctl list-unit-files hysteria-server.service >/dev/null 2>&1; then
    systemctl restart hysteria-server >/dev/null 2>&1 || true
  fi
  if [[ -f $SINGBOX_CONF ]] && systemctl list-unit-files sing-box.service >/dev/null 2>&1; then
    systemctl restart sing-box >/dev/null 2>&1 || true
  fi
  warn "自动回滚完成，已尽量恢复至变更前状态。"
}

resolve_outbound_domain_strategy() {
  case "${OUTBOUND_DOMAIN_STRATEGY:-auto}" in
    UseIPv4 | UseIPv6 | AsIs | ForceIP | ForceIPv4 | ForceIPv6)
      printf '%s\n' "$OUTBOUND_DOMAIN_STRATEGY"
      ;;
    *)
      if has_global_ipv6; then
        printf '%s\n' "AsIs"
      else
        printf '%s\n' "UseIPv4"
      fi
      ;;
  esac
}

# 列出单套自站多 SAN ECC 证书需要覆盖的全部域名（主域名始终首位，后接 CDN 子域名与 AnyTLS 等本地 TLS 子域名）
list_local_cert_domains() {
  local -a doms=()
  local d seen
  _add_cert_dom() {
    local x="${1,,}"
    [[ -n $x ]] || return 0
    for seen in "${doms[@]+"${doms[@]}"}"; do
      [[ $seen == "$x" ]] && return 0
    done
    doms+=("$x")
  }
  _add_cert_dom "${DOMAIN:-}"
  _add_cert_dom "${CDN_DOMAIN:-}"
  if [[ -s ${NODES_FILE:-} ]] && command -v jq >/dev/null 2>&1; then
    while IFS= read -r d; do
      _add_cert_dom "$d"
    done < <(jq -r '.nodes[] | select(.enabled != false and .security == "tls" and (.sni // "") != "") | .sni' "$NODES_FILE" 2>/dev/null || true)
  fi
  if ((${#doms[@]} > 0)); then
    printf '%s\n' "${doms[@]}"
  fi
}

# 同步本机 ufw 防火墙规则（deploy 与 srd 热增删节点共用，含独立 TCP/UDP 适配端口）
ensure_firewall() {
  local want_hy2=0 sp up
  local -a standalone_ports=() standalone_udp_ports=()
  if declare -F nodes_has_hy2 >/dev/null 2>&1 && nodes_has_hy2; then
    want_hy2=1
  elif [[ ${ENABLE_HY2:-0} == 1 ]]; then
    want_hy2=1
  fi
  if declare -F nodes_list_standalone_ports >/dev/null 2>&1; then
    mapfile -t standalone_ports < <(nodes_list_standalone_ports)
  fi
  if declare -F nodes_list_standalone_udp_ports >/dev/null 2>&1; then
    mapfile -t standalone_udp_ports < <(nodes_list_standalone_udp_ports)
  fi

  local tcp_desc="TCP 80/$XRAY_PORT"
  for sp in "${standalone_ports[@]+"${standalone_ports[@]}"}"; do
    [[ -n $sp ]] && tcp_desc+="/${sp}"
  done
  local udp_ports_str=""
  (( want_hy2 )) && udp_ports_str="$HY2_PORT"
  for up in "${standalone_udp_ports[@]+"${standalone_udp_ports[@]}"}"; do
    [[ -n $up ]] || continue
    if [[ -n $udp_ports_str ]]; then udp_ports_str+="/${up}"; else udp_ports_str="${up}"; fi
  done
  local udp_desc=""
  [[ -n $udp_ports_str ]] && udp_desc=" 与 UDP ${udp_ports_str}"

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
    ufw allow 80/tcp >/dev/null
    ufw allow "$XRAY_PORT/tcp" >/dev/null
    for sp in "${standalone_ports[@]+"${standalone_ports[@]}"}"; do
      [[ -n $sp ]] && ufw allow "${sp}/tcp" >/dev/null
    done
    if (( want_hy2 )); then
      ufw allow "$HY2_PORT/udp" >/dev/null
    fi
    for up in "${standalone_udp_ports[@]+"${standalone_udp_ports[@]}"}"; do
      [[ -n $up ]] && ufw allow "${up}/udp" >/dev/null
    done
    ok "ufw：已放行 ${tcp_desc}${udp_desc}"
  elif [[ -n "$(nft list ruleset 2>/dev/null || true)" || -n "$(iptables -S 2>/dev/null | grep -v '^-P' || true)" ]]; then
    warn "检测到 nftables/iptables 规则；请自行确保放行 ${tcp_desc}${udp_desc}。"
  else
    ok "本机未启用防火墙（若使用 GCP/AWS 等云商，请在云端安全组放行 ${tcp_desc}${udp_desc}）。"
  fi
}
