#!/usr/bin/env bash
# lib/nginx.sh -- Nginx HTTP(80)、HTTPS(8443 proxy_protocol + 多协议反代 + 伪装站 + 静态订阅)、
# 内部 HTTP(8080 供 Hysteria2 伪装) 与 stream SNI 分流(443) 统一管理。
# 依赖：config.sh, lib/common.sh, lib/state.sh, lib/site.sh

nginx_has_stream_support() {
  local v
  v="$(nginx -V 2>&1 || true)"
  grep -q -- '--with-stream_ssl_preread_module' <<<"$v" || return 1
  if grep -q -- '--with-stream=dynamic' <<<"$v"; then
    ls /etc/nginx/modules-enabled/*stream*.conf >/dev/null 2>&1 || return 1
  fi
  return 0
}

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

ensure_nginx_stream_include() {
  nginx_has_stream_support || die "当前 nginx 未启用 stream / ssl_preread 模块（请确认已安装 libnginx-mod-stream）"
  install -d -m 755 "$NGINX_STREAM_AVAIL_DIR" "$NGINX_STREAM_ENABLED_DIR"

  if grep -Fq "$NGINX_STREAM_BEGIN" "$NGINX_MAIN_CONF" 2>/dev/null; then
    return 0
  fi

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

remove_nginx_stream_config() {
  rm -f "$NGINX_STREAM_ENABLED_DIR/$(basename "$NGINX_STREAM_CONF")" "$NGINX_STREAM_CONF"
  rm -f "/etc/nginx/sites-enabled/$(basename "$NGINX_INTERNAL_HTTP_CONF")" "$NGINX_INTERNAL_HTTP_CONF"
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

# 生成 80 端口虚拟主机（裸 IP/未知 Host 444；主域名 + 可选 CDN 子域名分别做 ACME 验证与固定跳转）
render_nginx_http_conf() { # render_nginx_http_conf <输出文件>
  local dest=$1
  local has_v6=0
  [[ -f /proc/net/if_inet6 ]] && has_v6=1

  {
    cat <<'EOF'
# Managed by self_reality_xray_deploy -- HTTP (port 80).
# 裸 IP 或未知 Host 一律静默断开（return 444），彻底消除开放重定向。

server {
EOF
    (( has_v6 )) && printf '    listen [::]:80 default_server;\n'
    cat <<'EOF'
    listen 80 default_server;
    server_name _;
    server_tokens off;
    return 444;
}
EOF
    local dom
    while IFS= read -r dom; do
      [[ -n $dom ]] || continue
      cat <<EOF

server {
EOF
      (( has_v6 )) && printf '    listen [::]:80;\n'
      cat <<EOF
    listen 80;
    server_name ${dom};
    server_tokens off;

    location ^~ /.well-known/acme-challenge/ {
        root ${WEBROOT};
        default_type text/plain;
        try_files \$uri =404;
    }

    location / {
        return 301 https://${dom}${HTTPS_PORT_SUFFIX}\$request_uri;
    }
}
EOF
    done < <(list_local_cert_domains)
  } >"$dest"
}

configure_nginx_http() {
  rm -f "$NGINX_DEFAULT_SITE"
  render_nginx_http_conf "$WORK_DIR/nginx-http.conf"
  if enable_vhost "$WORK_DIR/nginx-http.conf" "$NGINX_HTTP_CONF"; then
    reload_nginx
    ok "已启用 nginx HTTP 虚拟主机（80 端口：未知 Host 444 + ACME 验证 + 固定跳转 HTTPS）"
  else
    ok "nginx HTTP 虚拟主机无变化"
  fi
  systemctl is-active --quiet nginx || { systemctl restart nginx; ok "已重启 nginx"; }
}

# 生成伪装站核心 location 块（同时供 8443 HTTPS 与 8080 内部 HTTP 复用）
_emit_camouflage_locations() {
  if [[ $SITE_MODE == proxy ]]; then
    local up_origin up_host
    up_origin="$(url_extract_origin "$SITE_PROXY_URL")"
    up_host="$(url_extract_host "$SITE_PROXY_URL")"
    cat <<EOF
    # 反代真实站点伪装（剥离上游 HTTP/1.1 Upgrade/Alt-Svc 防止 HTTP/2 协议报错，500/502/503/504 自动降级到本地页）
    location / {
        proxy_pass ${up_origin};
        proxy_http_version 1.1;
        proxy_ssl_server_name on;
        proxy_set_header Host ${up_host};
        proxy_set_header Connection "";
        proxy_set_header Accept-Encoding "";
        proxy_set_header X-Forwarded-Proto https;
        proxy_hide_header Upgrade;
        proxy_hide_header Alt-Svc;
        proxy_hide_header Strict-Transport-Security;
        proxy_hide_header Content-Security-Policy;
        proxy_hide_header X-Frame-Options;
        proxy_redirect https://${up_host}/ https://\$host/;
        proxy_redirect http://${up_host}/ https://\$host/;
        proxy_cookie_domain ${up_host} \$host;
        proxy_connect_timeout 8s;
        proxy_read_timeout 20s;
        proxy_intercept_errors on;
        error_page 500 502 503 504 = @fallback;
    }

    location @fallback {
        root ${WEBROOT};
        try_files /index.html =404;
    }
EOF
  else
    cat <<EOF
    root ${WEBROOT};
    index index.html;

    location / {
        try_files \$uri \$uri/ =404;
    }

    location ~ /\.(?!well-known) {
        access_log off;
        log_not_found off;
        return 404;
    }

    location ~* \.(?:css|js|mjs|svg|png|jpe?g|webp|avif|gif|ico|webmanifest|woff2?|txt|xml)\$ {
        expires 7d;
        try_files \$uri =404;
    }

    error_page 404 /404.html;
EOF
  fi
}

nginx_http2_directives() {
  local version style
  version="$(nginx -v 2>&1 | sed -nE 's|^[^0-9]*([0-9]+)\.([0-9]+)\.([0-9]+).*|\1 \2 \3|p')"
  read -r NGINX_MAJOR NGINX_MINOR NGINX_PATCH <<<"${version:-0 0 0}"
  if (( NGINX_MAJOR > 1 || (NGINX_MAJOR == 1 && (NGINX_MINOR > 25 || (NGINX_MINOR == 25 && NGINX_PATCH >= 1))) )); then
    LISTEN_DEFAULT_LINE="    listen ${NGINX_LISTEN}:${NGINX_PORT} ssl proxy_protocol default_server;"
    LISTEN_LINE="    listen ${NGINX_LISTEN}:${NGINX_PORT} ssl proxy_protocol;"
    LISTEN_NOPP_LINE="    listen ${NGINX_LISTEN}:${NGINX_NOPP_PORT} ssl;"
    HTTP2_LINE='    http2 on;'
    style='独立的 http2 指令 + proxy_protocol'
  else
    LISTEN_DEFAULT_LINE="    listen ${NGINX_LISTEN}:${NGINX_PORT} ssl http2 proxy_protocol default_server;"
    LISTEN_LINE="    listen ${NGINX_LISTEN}:${NGINX_PORT} ssl http2 proxy_protocol;"
    LISTEN_NOPP_LINE="    listen ${NGINX_LISTEN}:${NGINX_NOPP_PORT} ssl http2;"
    HTTP2_LINE='    # HTTP/2 在上面的 listen 行启用（nginx 低于 1.25.1）'
    style='listen 行上的 http2 + proxy_protocol（nginx 低于 1.25.1）'
  fi
  log "nginx ${version// /.}：TLS 伪装站使用$style"
}

# 生成 8443 HTTPS 虚拟主机（含未知 SNI 拒握手、伪装站、XHTTP/WS/Trojan 反代与可选静态订阅）
render_nginx_ssl_conf() { # render_nginx_ssl_conf <输出文件>
  local dest=$1
  local server_names="$DOMAIN"
  [[ -n $CDN_DOMAIN ]] && server_names="$DOMAIN $CDN_DOMAIN"

  local realip_line='    # http_realip_module 不可用'
  if command -v nginx >/dev/null 2>&1 && nginx -V 2>&1 | grep -q -- '--with-http_realip_module'; then
    realip_line='    set_real_ip_from 127.0.0.1; set_real_ip_from ::1; real_ip_header proxy_protocol;'
  fi

  {
    cat <<EOF
# Managed by self_reality_xray_deploy -- HTTPS 伪装与多协议反代（仅监听本机回环）。
server {
${LISTEN_DEFAULT_LINE}
    server_name _;
    ssl_reject_handshake on;
}

server {
${LISTEN_LINE}
${HTTP2_LINE}
    server_name ${server_names};
${realip_line}
    server_tokens off;

    ssl_certificate     ${CERT_FULLCHAIN};
    ssl_certificate_key ${CERT_PRIVKEY};
    ssl_protocols TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:REALITY_SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;

    gzip on;
    gzip_vary on;
    gzip_min_length 1024;
    gzip_types text/plain text/css text/javascript application/javascript application/json application/xml image/svg+xml;

EOF
    # 按 nodes.json 动态生成全部标准 TLS 传输的隐藏反代路径（XHTTP / WebSocket / gRPC）
    if [[ -s ${NODES_FILE:-} ]] && command -v jq >/dev/null 2>&1; then
      local nid nproto ntr nport npath
      while IFS=$'\x1f' read -r nid nproto ntr nport npath; do
        [[ -n $nid && -n $nport && -n $npath ]] || continue
        case $ntr in
          xhttp)
            cat <<EOF
    # [${nid}] ${nproto^^} + XHTTP + TLS（关闭缓冲，兼容直连与 Cloudflare CDN）
    location ^~ ${npath} {
        client_max_body_size 0;
        client_body_buffer_size 512k;
        proxy_http_version 1.1;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_set_header Connection "";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_pass http://127.0.0.1:${nport};
    }

EOF
            ;;
          ws)
            cat <<EOF
    # [${nid}] ${nproto^^} + WebSocket + TLS（非 Upgrade 探测直接返回 404）
    location = ${npath} {
        if (\$http_upgrade != "websocket") { return 404; }
        proxy_http_version 1.1;
        proxy_redirect off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_pass http://127.0.0.1:${nport};
    }

EOF
            ;;
          grpc)
            local grpc_loc="/${npath#/}"
            cat <<EOF
    # [${nid}] ${nproto^^} + gRPC + TLS（非 gRPC 探测直接返回 404）
    location ^~ ${grpc_loc} {
        if (\$content_type !~ "application/grpc") { return 404; }
        client_max_body_size 0;
        grpc_read_timeout 3600s;
        grpc_send_timeout 3600s;
        grpc_set_header Host \$host;
        grpc_set_header X-Real-IP \$remote_addr;
        grpc_pass grpc://127.0.0.1:${nport};
    }

EOF
            ;;
        esac
      done < <(jq -r '.nodes[] | select(.enabled != false and ((.engine // (if .proto == "hysteria2" then "hy2" elif (.proto == "anytls" or .proto == "tuic" or .proto == "shadowtls") then "sing-box" else "xray" end)) == "xray") and .security == "tls" and (.public_port // 0) == 0) | [(.id // ""), (.proto // ""), (.transport // ""), ((.port // 0)|tostring), (.path // "")] | join("\u001f")' "$NODES_FILE" 2>/dev/null || true)
    fi

    if [[ ${ENABLE_SUB:-0} == 1 && -n ${SUB_TOKEN:-} ]]; then
      cat <<EOF
    # 高熵随机路径静态聚合订阅（无动态后端攻击面）
    location ^~ /${SUB_TOKEN}/ {
        alias ${SUB_WEB_DIR}/;
        autoindex off;
        default_type text/plain;
        charset utf-8;
        add_header Cache-Control "no-store";
    }

EOF
    fi

    _emit_camouflage_locations
    printf '}\n'

    # 若启用了 sing-box 自偷 REALITY，额外在 127.0.0.1:8444 暴露无 proxy_protocol 的伪装回落端点
    if declare -F nodes_has_singbox_reality_self >/dev/null 2>&1 && nodes_has_singbox_reality_self; then
      cat <<EOF

# sing-box 自偷 REALITY 专属无 proxy_protocol 伪装回落端点（仅监听本机回环）
server {
${LISTEN_NOPP_LINE}
${HTTP2_LINE}
    server_name ${server_names};
    server_tokens off;

    ssl_certificate     ${CERT_FULLCHAIN};
    ssl_certificate_key ${CERT_PRIVKEY};
    ssl_protocols TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:REALITY_SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

EOF
      _emit_camouflage_locations
      printf '}\n'
    fi
  } >"$dest"
}

stage_nginx_ssl_conf() {
  [[ -s $CERT_FULLCHAIN ]] || die "未找到证书文件 $CERT_FULLCHAIN"
  nginx_http2_directives
  render_nginx_ssl_conf "$WORK_DIR/nginx-ssl.conf"
  enable_vhost "$WORK_DIR/nginx-ssl.conf" "$NGINX_SSL_CONF"
}

# 生成 127.0.0.1:8080 内部纯 HTTP 伪装站（供 Hysteria2 伪装反代及独立端口 TCP+TLS 节点 fallbacks 共用）
stage_nginx_internal_http_conf() {
  local enabled="/etc/nginx/sites-enabled/$(basename "$NGINX_INTERNAL_HTTP_CONF")"
  local want_internal=0
  if declare -F nodes_has_hy2 >/dev/null 2>&1 && [[ -s ${NODES_FILE:-} ]]; then
    if nodes_has_hy2 || { declare -F nodes_has_standalone_tls_fallback >/dev/null 2>&1 && nodes_has_standalone_tls_fallback; }; then
      want_internal=1
    fi
  elif [[ ${ENABLE_HY2:-0} == 1 ]]; then
    want_internal=1
  fi
  if (( ! want_internal )); then
    if [[ -e $NGINX_INTERNAL_HTTP_CONF || -L $enabled ]]; then
      rm -f "$enabled" "$NGINX_INTERNAL_HTTP_CONF"
      return 0
    fi
    return 1
  fi

  local tmp="$WORK_DIR/srd-internal-http.conf"
  {
    cat <<EOF
# Managed by self_reality_xray_deploy -- 仅监听本机回环 127.0.0.1:${NGINX_INTERNAL_HTTP_PORT}，供 Hysteria2 伪装反代及独立端口 TCP+TLS fallbacks 共用。
server {
    listen 127.0.0.1:${NGINX_INTERNAL_HTTP_PORT};
    server_name _;
    server_tokens off;

EOF
    _emit_camouflage_locations
    printf '}\n'
  } >"$tmp"
  enable_vhost "$tmp" "$NGINX_INTERNAL_HTTP_CONF"
}

# 生成 Nginx stream SNI 分流配置（单 TCP 443 同时承接 Xray REALITY 与 sing-box 协议，通过内部 10499 PP 剥离桥零损兼容）
render_nginx_stream_conf() { # render_nginx_stream_conf <输出文件>
  local dest=$1
  local nginx_target domain_mapped=0 cdn_mapped=0 has_sb_bridge=0
  local -a sb_map_lines=()
  case $NGINX_LISTEN in
    0.0.0.0) nginx_target="127.0.0.1:$NGINX_PORT" ;;
    ::) nginx_target="[::1]:$NGINX_PORT" ;;
    *:*) nginx_target="[$NGINX_LISTEN]:$NGINX_PORT" ;;
    *) nginx_target="$NGINX_LISTEN:$NGINX_PORT" ;;
  esac

  {
    cat <<EOF
# Managed by self_reality_xray_deploy -- TCP ${XRAY_PORT} Nginx stream SNI 分流层（多引擎：Xray + sing-box）。
# 不解密 TLS：读取明文 ClientHello SNI；Xray 与 8443 保留 PROXY protocol v1；
# sing-box 共用 443 节点经本机 127.0.0.1:${NGINX_SB_BRIDGE_PORT} 自动剥离 PP 头后纯 TCP 转发。
# 裸 IP 或未知 SNI 转发至 ${nginx_target} 触发 ssl_reject_handshake on（绝不吐证书）。

stream {
    map \$ssl_preread_server_name \$srd_backend {
EOF
    if [[ -s ${NODES_FILE:-} ]] && command -v jq >/dev/null 2>&1; then
      local eng sni port
      # 1. Xray 单 443 REALITY 节点直连回环（保留 proxy_protocol）
      while IFS=$'\x1f' read -r sni port; do
        [[ -n $sni && -n $port && $port != 0 ]] || continue
        printf '        %s  127.0.0.1:%s;\n' "$sni" "$port"
        [[ ${sni,,} == "$DOMAIN" ]] && domain_mapped=1
        [[ -n ${CDN_DOMAIN:-} && ${sni,,} == "$CDN_DOMAIN" ]] && cdn_mapped=1
      done < <(jq -r '.nodes[] | select(.enabled != false and ((.engine // (if .proto == "hysteria2" then "hy2" elif (.proto == "anytls" or .proto == "tuic" or .proto == "shadowtls") then "sing-box" else "xray" end)) == "xray") and (.public_port // 0) == 0 and (.security == "reality-self" or .security == "reality-steal")) | [(.sni // ""), ((.port // 0)|tostring)] | join("\u001f")' "$NODES_FILE" 2>/dev/null || true)

      # 2. sing-box 单 443 TCP 节点（AnyTLS / ShadowTLS v3 / sing-box REALITY）经 10499 PP 剥离桥路由
      while IFS=$'\x1f' read -r sni port; do
        [[ -n $sni && -n $port && $port != 0 ]] || continue
        printf '        %s  127.0.0.1:%s;\n' "$sni" "$NGINX_SB_BRIDGE_PORT"
        sb_map_lines+=("        ${sni}  127.0.0.1:${port};")
        has_sb_bridge=1
        [[ ${sni,,} == "$DOMAIN" ]] && domain_mapped=1
        [[ -n ${CDN_DOMAIN:-} && ${sni,,} == "$CDN_DOMAIN" ]] && cdn_mapped=1
      done < <(jq -r '.nodes[] | select(.enabled != false and ((.engine // (if .proto == "hysteria2" then "hy2" elif (.proto == "anytls" or .proto == "tuic" or .proto == "shadowtls") then "sing-box" else "xray" end)) == "sing-box") and .proto != "tuic" and (.public_port // 0) == 0) | [(.sni // ""), ((.port // 0)|tostring)] | join("\u001f")' "$NODES_FILE" 2>/dev/null || true)
    fi
    if (( ! domain_mapped )); then
      printf '        %s  %s;\n' "$DOMAIN" "$nginx_target"
    fi
    if [[ -n ${CDN_DOMAIN:-} ]] && (( ! cdn_mapped )); then
      printf '        %s  %s;\n' "$CDN_DOMAIN" "$nginx_target"
    fi
    cat <<EOF
        default  ${nginx_target};
    }
EOF
    if (( has_sb_bridge )); then
      printf '\n    map $ssl_preread_server_name $srd_sb_backend {\n'
      local sline
      for sline in "${sb_map_lines[@]}"; do
        printf '%s\n' "$sline"
      done
      printf '        default  127.0.0.1:1;\n    }\n'
    fi
    cat <<EOF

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
EOF
    if (( has_sb_bridge )); then
      cat <<EOF

    # sing-box 内部 PROXY protocol 剥离桥：接收 443 转发的 PP v1 头并自动剥离，以纯净原始 TCP 投递给 sing-box
    server {
        listen 127.0.0.1:${NGINX_SB_BRIDGE_PORT} proxy_protocol;
        ssl_preread on;
        proxy_socket_keepalive on;
        proxy_pass \$srd_sb_backend;
        proxy_connect_timeout 5s;
        proxy_timeout 10m;
    }
EOF
    fi
    printf '}\n'
  } >"$dest"
}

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
