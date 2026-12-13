#!/usr/bin/env bash
# lib/state.sh -- 状态文件管理（users.json / realities.json）、旧版平滑迁移、配置快照与失败自动回滚。
# 依赖：config.sh, lib/common.sh

LAST_SNAPSHOT_DIR=''

ensure_state_dirs() {
  local d
  for d in "$STATE_DIR" "$EXPORT_DIR"; do
    [[ -d $d ]] || install -d -m 700 "$d"
  done
}

# 若首次从旧版 /root/reality-deploy 升级到 /root/self_reality_xray_deploy，
# 自动将旧 settings.env 迁移至 $STATE_DIR/settings.env，保证平滑升级不丢参数。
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

# 将当前主凭据同步写入结构化状态文件 $USERS_FILE
sync_users_state() {
  ensure_state_dirs
  [[ -n ${UUID:-} && -n ${SHORT_ID:-} ]] || return 0
  command -v jq >/dev/null 2>&1 || return 0

  local tmp="$USERS_FILE.tmp.$$"
  if [[ -s $USERS_FILE ]] && jq -e '.users | type == "array"' "$USERS_FILE" >/dev/null 2>&1; then
    jq --arg uuid "$UUID" --arg sid "$SHORT_ID" '
      if (.users | map(select(.name == "default")) | length) > 0 then
        .users |= map(if .name == "default" then .uuid = $uuid | .short_id = $sid else . end)
      else
        .users = [{"name": "default", "uuid": $uuid, "short_id": $sid}] + .users
      end
    ' "$USERS_FILE" >"$tmp"
  else
    jq -n --arg uuid "$UUID" --arg sid "$SHORT_ID" --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{
      version: 2,
      created_at: $created,
      users: [
        { name: "default", uuid: $uuid, short_id: $sid }
      ]
    }' >"$tmp"
  fi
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

# 已启用的外部 REALITY 节点数量
realities_enabled_count() {
  [[ -s $REALITIES_FILE ]] || { echo 0; return 0; }
  jq -r '[.nodes[] | select(.enabled != false)] | length' "$REALITIES_FILE" 2>/dev/null || echo 0
}

# 检查指定 SNI 是否已在 realities.json 中存在（返回 0 表示存在）
reality_sni_exists() { # reality_sni_exists <sni>
  local sni="${1,,}"
  [[ -s $REALITIES_FILE ]] || return 1
  jq -e --arg sni "$sni" '.nodes[] | select((.sni | ascii_downcase) == $sni)' "$REALITIES_FILE" >/dev/null 2>&1
}

# 分配一个尚未被占用的回环端口（>= XRAY_STEAL_PORT_START）
allocate_steal_reality_port() {
  ensure_realities_file
  local p=$XRAY_STEAL_PORT_START used
  used="$(jq -r '.nodes[].port // empty' "$REALITIES_FILE" 2>/dev/null || true)"
  while :; do
    if (( p != XRAY_PORT && p != NGINX_PORT && p != XRAY_SELF_PORT && p != 80 )) \
      && ! grep -qx "$p" <<<"$used" \
      && [[ -z $(ss -Hltn "sport = :$p" 2>/dev/null || true) ]]; then
      printf '%s\n' "$p"
      return 0
    fi
    p=$((p + 1))
    (( p < 65000 )) || die "无法分配空闲的回环 REALITY 端口"
  done
}

# 将域名转为安全标签片段（例如 www.nvidia.com → www-nvidia-com）
sni_to_slug() {
  printf '%s' "${1,,}" | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//'
}

# 向 realities.json 新增一条外部大站 REALITY 节点记录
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

# 从 realities.json 删除指定 SNI 的外部 REALITY 节点
remove_reality_node_record() { # remove_reality_node_record <sni>
  local sni="${1,,}"
  ensure_realities_file
  local tmp="$REALITIES_FILE.tmp.$$"
  jq --arg sni "$sni" '.nodes |= map(select((.sni | ascii_downcase) != $sni))' "$REALITIES_FILE" >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$REALITIES_FILE"
}

# 列出所有已启用外部 REALITY 节点端口（每行一个）
list_steal_reality_ports() {
  [[ -s $REALITIES_FILE ]] || return 0
  jq -r '.nodes[] | select(.enabled != false) | .port' "$REALITIES_FILE" 2>/dev/null || true
}

# ---- 配置快照与失败自动回滚 -------------------------------------------------
# 变更前对关键运行配置做完整快照，记录路径到 LAST_SNAPSHOT_DIR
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
    "$NGINX_STREAM_CONF" \
    "$SETTINGS_FILE" \
    "$USERS_FILE" \
    "$REALITIES_FILE"; do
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
    # 记录快照时刻 stream 软链是否存在，以便精确回滚
    if [[ -L "$NGINX_STREAM_ENABLED_DIR/$(basename "$NGINX_STREAM_CONF")" ]]; then
      echo 1 >"$snap/had_stream_link"
    else
      echo 0 >"$snap/had_stream_link"
    fi
    LAST_SNAPSHOT_DIR="$snap"
    log "变更前已备份当前配置快照 → $snap"
  fi
}

# 从指定快照恢复 Xray 与 Nginx 配置并重启服务（用于 443 切换或配置生效失败时的自动兜底）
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
    "$NGINX_STREAM_CONF" \
    "$REALITIES_FILE"; do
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

  # 先让 nginx 释放或恢复监听，再按快照恢复 xray
  if command -v nginx >/dev/null 2>&1 && nginx -t -q 2>/dev/null; then
    systemctl reload-or-restart nginx >/dev/null 2>&1 || true
  fi
  if [[ -f $XRAY_CONF_DIR/config.json ]]; then
    systemctl restart xray >/dev/null 2>&1 || true
  fi
  warn "自动回滚完成，已尽量恢复至变更前状态。"
}

# 解析出站域名策略：auto 时无公网 IPv6 自动选 UseIPv4，否则 AsIs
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
