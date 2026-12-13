#!/usr/bin/env bash
# lib/nginx.sh -- Nginx HTTP(80)、HTTPS 伪装站(8443 proxy_protocol) 与 stream SNI 分流(443) 管理。
# 依赖：config.sh, lib/common.sh, lib/state.sh

# 检查 Nginx 是否支持 stream 与 ssl_preread 模块
nginx_has_stream_support() {
  local v
  v="$(nginx -V 2>&1 || true)"
  grep -q -- '--with-stream_ssl_preread_module' <<<"$v" || return 1
  if grep -q -- '--with-stream=dynamic' <<<"$v"; then
    ls /etc/nginx/modules-enabled/*stream*.conf >/dev/null 2>&1 || return 1
  fi
  return 0
}

# 把虚拟主机写入 sites-available 并启用。返回 1（无变化）或 0（需要 reload）。
enable_vhost() { # enable_vhost <渲染后的文件> <sites-available 路径>
  local enabled="/etc/nginx/sites-enabled/$(basename "$2")"
  if same_content "$1" "$2" && [[ -L $enabled ]]; then return 1; fi
  install -d -m 755 /etc/nginx/sites-available /etc/nginx/sites-enabled
  install -m 644 -o root -g root "$1" "$2"
  ln -sfn "$2" "$enabled"
  return 0
}

reload_nginx() {
  nginx -t -q || { nginx -t >&2; die "nginx 配置测试未通过"; }
  systemctl enable nginx >/dev/null 2>&1
  if systemctl is-active --quiet nginx; then systemctl reload nginx; else systemctl restart nginx; fi
}

# 幂等向 /etc/nginx/nginx.conf 末尾注入 stream 配置加载块（改前备份）
ensure_nginx_stream_include() {
  nginx_has_stream_support || die "当前 nginx 未启用 stream / ssl_preread 模块（请确认已安装 libnginx-mod-stream）"
  install -d -m 755 "$NGINX_STREAM_AVAIL_DIR" "$NGINX_STREAM_ENABLED_DIR"

  if grep -Fq "$NGINX_STREAM_BEGIN" "$NGINX_MAIN_CONF" 2>/dev/null; then
    return 0
  fi

  # 检测是否存在其他未受管的顶级 stream { } 块（Nginx 不允许重复定义两个 stream 块）
  if awk '/^[[:space:]]*stream[[:space:]]*\{/ { found=1 } END { exit !found }' "$NGINX_MAIN_CONF" 2>/dev/null; then
    die "检测到 $NGINX_MAIN_CONF 中已存在自定义 stream { } 块，为避免冲突已中止。请手动合并后重试。"
  fi

  local tmp="${NGINX_MAIN_CONF}.tmp.$$"
  cp -a "$NGINX_MAIN_CONF" "$tmp"
  {
    printf '\n%s\n' "$NGINX_STREAM_BEGIN"
    printf 'include %s/*.conf;\n' "$NGINX_STREAM_ENABLED_DIR"
    printf '%s\n' "$NGINX_STREAM_END"
  } >>"$tmp"
  mv -f "$tmp" "$NGINX_MAIN_CONF"
  chmod 644 "$NGINX_MAIN_CONF"
  ok "已在 $NGINX_MAIN_CONF 中启用 stream 配置目录（$NGINX_STREAM_ENABLED_DIR）"
}

# 卸载时从 /etc/nginx/nginx.conf 清理本工程注入的 stream 加载块
remove_nginx_stream_config() {
  rm -f "$NGINX_STREAM_ENABLED_DIR/$(basename "$NGINX_STREAM_CONF")" "$NGINX_STREAM_CONF"
  if [[ -f $NGINX_MAIN_CONF ]] && grep -Fq "$NGINX_STREAM_BEGIN" "$NGINX_MAIN_CONF" 2>/dev/null; then
    local tmp="${NGINX_MAIN_CONF}.tmp.$$"
    awk -v b="$NGINX_STREAM_BEGIN" -v e="$NGINX_STREAM_END" '
      $0 == b { skip=1; next }
      $0 == e { skip=0; next }
      !skip { print }
    ' "$NGINX_MAIN_CONF" >"$tmp"
    mv -f "$tmp" "$NGINX_MAIN_CONF"
    chmod 644 "$NGINX_MAIN_CONF"
  fi
}

# 80 端口就绪：裸 IP / 未知 Host 直接 444，仅主域名响应 ACME 验证与固定跳转 HTTPS。
configure_nginx_http() {
  local ipv6_def='# （本内核未启用 IPv6）'
  local ipv6_dom='# （本内核未启用 IPv6）'
  if [[ -f /proc/net/if_inet6 ]]; then
    ipv6_def='    listen [::]:80 default_server;'
    ipv6_dom='    listen [::]:80;'
  fi
  rm -f "$NGINX_DEFAULT_SITE"
  render "$HERE/templates/nginx-http.conf" "$WORK_DIR/nginx-http.conf" \
    "IPV6_LISTEN_DEFAULT=$ipv6_def" "IPV6_LISTEN=$ipv6_dom" \
    "DOMAIN=$DOMAIN" "WEBROOT=$WEBROOT" "HTTPS_PORT_SUFFIX=$HTTPS_PORT_SUFFIX"
  if enable_vhost "$WORK_DIR/nginx-http.conf" "$NGINX_HTTP_CONF"; then
    reload_nginx
    ok "已启用 nginx HTTP 虚拟主机（80 端口：未知 Host 444 + ACME 验证 + 固定跳转 HTTPS）"
  else
    ok "nginx HTTP 虚拟主机无变化"
  fi
  systemctl is-active --quiet nginx || { systemctl restart nginx; ok "已重启 nginx"; }
}

# nginx >= 1.25.1 使用独立的 `http2 on;` 指令；更低版本在 listen 行启用 http2。
nginx_http2_directives() {
  local version style
  version="$(nginx -v 2>&1 | sed -nE 's|^[^0-9]*([0-9]+)\.([0-9]+)\.([0-9]+).*|\1 \2 \3|p')"
  read -r NGINX_MAJOR NGINX_MINOR NGINX_PATCH <<<"${version:-0 0 0}"
  if (( NGINX_MAJOR > 1 || (NGINX_MAJOR == 1 && (NGINX_MINOR > 25 || (NGINX_MINOR == 25 && NGINX_PATCH >= 1))) )); then
    LISTEN_DEFAULT_LINE='    listen __NGINX_LISTEN__:__NGINX_PORT__ ssl proxy_protocol default_server;'
    LISTEN_LINE='    listen __NGINX_LISTEN__:__NGINX_PORT__ ssl proxy_protocol;'
    HTTP2_LINE='    http2 on;'
    style='独立的 http2 指令 + proxy_protocol'
  else
    LISTEN_DEFAULT_LINE='    listen __NGINX_LISTEN__:__NGINX_PORT__ ssl http2 proxy_protocol default_server;'
    LISTEN_LINE='    listen __NGINX_LISTEN__:__NGINX_PORT__ ssl http2 proxy_protocol;'
    HTTP2_LINE='    # HTTP/2 在上面的 listen 行启用（nginx 低于 1.25.1）'
    style='listen 行上的 http2 + proxy_protocol（nginx 低于 1.25.1）'
  fi
  log "nginx ${version// /.}：TLS 伪装站使用$style"
}

# 生成并写入 8443 伪装站配置（返回 0 表示文件有变化，1 表示无变化；不主动 reload，由外层统一协调 443 切换）
stage_nginx_ssl_conf() {
  [[ -s $CERT_FULLCHAIN ]] || die "未找到证书文件 $CERT_FULLCHAIN"
  nginx_http2_directives

  local realip_line='    # http_realip_module 不可用，跳过真实 IP 还原'
  if nginx -V 2>&1 | grep -q -- '--with-http_realip_module'; then
    realip_line='    set_real_ip_from 127.0.0.1; set_real_ip_from ::1; real_ip_header proxy_protocol;'
  fi

  render "$HERE/templates/nginx-ssl.conf" "$WORK_DIR/nginx-ssl.conf" \
    "LISTEN_DEFAULT_LINE=$LISTEN_DEFAULT_LINE" "LISTEN_LINE=$LISTEN_LINE" "HTTP2_LINE=$HTTP2_LINE" \
    "REALIP_DIRECTIVES=$realip_line" \
    "NGINX_LISTEN=$NGINX_LISTEN" "NGINX_PORT=$NGINX_PORT" "DOMAIN=$DOMAIN" "WEBROOT=$WEBROOT" \
    "CERT_FULLCHAIN=$CERT_FULLCHAIN" "CERT_PRIVKEY=$CERT_PRIVKEY"

  enable_vhost "$WORK_DIR/nginx-ssl.conf" "$NGINX_SSL_CONF"
}

# 根据 $DOMAIN 和 $REALITIES_FILE 生成 Nginx stream SNI 分流配置（监听公网 TCP $XRAY_PORT）
render_nginx_stream_conf() { # render_nginx_stream_conf <输出文件>
  local dest=$1
  local nginx_target
  case $NGINX_LISTEN in
    0.0.0.0) nginx_target="127.0.0.1:$NGINX_PORT" ;;
    ::) nginx_target="[::1]:$NGINX_PORT" ;;
    *:*) nginx_target="[$NGINX_LISTEN]:$NGINX_PORT" ;;
    *) nginx_target="$NGINX_LISTEN:$NGINX_PORT" ;;
  esac

  {
    cat <<EOF
# Managed by self_reality_xray_deploy -- TCP ${XRAY_PORT} Nginx stream SNI 分流层。
# 不解密 TLS：仅通过 ssl_preread 读取 ClientHello 明文 SNI 并透传 PROXY protocol v1。
# 裸 IP 或未知 SNI 统一转发至 ${nginx_target} 触发 ssl_reject_handshake on（绝不吐证书）。

stream {
    map \$ssl_preread_server_name \$srd_backend {
        ${DOMAIN}  127.0.0.1:${XRAY_SELF_PORT};
EOF
    if [[ -s $REALITIES_FILE ]] && command -v jq >/dev/null 2>&1; then
      while IFS=$'\t' read -r sni port; do
        [[ -n $sni && -n $port ]] || continue
        printf '        %s  127.0.0.1:%s;\n' "$sni" "$port"
      done < <(jq -r '.nodes[] | select(.enabled != false) | [.sni, (.port | tostring)] | @tsv' "$REALITIES_FILE" 2>/dev/null || true)
    fi
    cat <<EOF
        default  ${nginx_target};
    }

    server {
EOF
    case $XRAY_LISTEN in
      0.0.0.0)
        printf '        listen 0.0.0.0:%s;\n' "$XRAY_PORT"
        if [[ -f /proc/net/if_inet6 ]]; then
          printf '        listen [::]:%s;\n' "$XRAY_PORT"
        fi
        ;;
      ::)
        printf '        listen 0.0.0.0:%s;\n' "$XRAY_PORT"
        printf '        listen [::]:%s;\n' "$XRAY_PORT"
        ;;
      *:*)
        printf '        listen [%s]:%s;\n' "$XRAY_LISTEN" "$XRAY_PORT"
        ;;
      *)
        printf '        listen %s:%s;\n' "$XRAY_LISTEN" "$XRAY_PORT"
        ;;
    esac
    cat <<'EOF'
        ssl_preread on;
        proxy_protocol on;
        proxy_socket_keepalive on;
        proxy_pass $srd_backend;
        proxy_connect_timeout 5s;
        proxy_timeout 10m;
    }
}
EOF
  } >"$dest"
}

# 将 stream 配置写入 stream-available 并启用软链。返回 0（有变化）或 1（无变化）。
stage_nginx_stream_conf() {
  ensure_nginx_stream_include
  local tmp="$WORK_DIR/srd-stream.conf"
  render_nginx_stream_conf "$tmp"
  local enabled="$NGINX_STREAM_ENABLED_DIR/$(basename "$NGINX_STREAM_CONF")"
  if same_content "$tmp" "$NGINX_STREAM_CONF" && [[ -L $enabled ]]; then
    return 1
  fi
  install -m 644 -o root -g root "$tmp" "$NGINX_STREAM_CONF"
  ln -sfn "$NGINX_STREAM_CONF" "$enabled"
  return 0
}
