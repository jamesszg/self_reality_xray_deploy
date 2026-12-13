#!/usr/bin/env bash
# lib/site.sh -- 4 种伪装站模式部署：
#   proxy   : 反向代理精选真实站点（自带上游连通性检查 + 本地工具站作为 502/503/504 降级兜底）
#   tool    : 纯静态离线开发者实用工具站（零外部依赖，按域名动态命名）
#   custom  : 从用户本地静态目录或 Git 仓库同步
#   minimal : 动态化极简静态博客（按当前域名替换站名，消除多机撞脸）
# 依赖：config.sh, lib/common.sh

# 从 URL 提取主机名（不含协议与路径）
url_extract_host() {
  printf '%s' "$1" | sed -E 's|^https?://||; s|/.*$||; s|:.*$||'
}

# 从 URL 提取标准上游基址（例如 https://wangdoc.com）
url_extract_origin() {
  printf '%s' "$1" | sed -E 's|^(https?://[^/]+).*$|\1|'
}

# 实时检测反代目标站是否可达且无明显 Cloudflare JS 拦截
probe_proxy_upstream() { # probe_proxy_upstream <url>
  local url=$1 res code body_head probe_file="${WORK_DIR:-/tmp}/upstream-probe.$$.html"
  log "正在从本机实测反代上游连通性：$url"
  res="$(curl -sSL --connect-timeout 6 --max-time 12 -A 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36' \
    -o "$probe_file" -w '%{http_code}' "$url" 2>/dev/null || echo 000)"
  code="$res"
  body_head="$(head -c 2048 "$probe_file" 2>/dev/null || true)"
  rm -f "$probe_file"

  if [[ $code == 200 || $code == 301 || $code == 302 ]]; then
    if grep -qiE 'Just a moment\.\.\.|cf-browser-verification|challenges\.cloudflare\.com' <<<"$body_head"; then
      warn "上游 $url 返回了 Cloudflare JS 人机验证页，反代体验可能受影响（建议换一个直连静态站）。"
      return 1
    fi
    ok "上游站点 $url 可达（HTTP $code），适合作为反代伪装目标"
    return 0
  else
    warn "上游站点 $url 探测返回 HTTP $code（可能超时或被拦截）；Nginx 已配置 502/503/504 自动降级到本地静态页兜底。"
    return 1
  fi
}

# 安装伪装站内容至 $WEBROOT（在 proxy 模式下也会把工具站放入 $WEBROOT 作为 502 降级兜底页）
install_site() {
  install -d -m 755 -o root -g root "$WEBROOT"

  # 首次覆盖非本工程内容前备份
  if [[ -e $WEBROOT/index.html && ! -e $SITE_MARKER ]]; then
    local backup="$BACKUP_DIR/www-$(date +%Y%m%d-%H%M%S)"
    install -d -m 700 "$backup"
    cp -a "$WEBROOT/." "$backup/"
    warn "网站根目录已有本脚本之外的内容；原内容已备份到 $backup"
  fi
  rm -f "$WEBROOT/index.nginx-debian.html"

  local mode_sig="${SITE_MODE}:${DOMAIN}:${SITE_PROXY_URL}:${SITE_CUSTOM_SRC}"
  local want have
  have="$(cat "$SITE_MARKER" 2>/dev/null || true)"

  case $SITE_MODE in
    tool | proxy)
      want="$(printf '%s\n%s\n' "$mode_sig" "$(sha256sum "$HERE/site/tool/index.html" | awk '{print $1}')" | sha256sum | awk '{print $1}')"
      if [[ $have == "$want" ]]; then
        ok "伪装站本地文件已是最新（模式：$SITE_MODE）"
        return 0
      fi
      # 清理旧博客残余（保留 .well-known 供 ACME 使用）
      find "$WEBROOT" -mindepth 1 -maxdepth 1 ! -name '.well-known' -exec rm -rf {} +
      install -m 644 -o root -g root "$HERE/site/tool/index.html" "$WEBROOT/index.html"
      [[ -f $HERE/site/robots.txt ]] && install -m 644 -o root -g root "$HERE/site/robots.txt" "$WEBROOT/robots.txt"
      printf '%s\n' "$want" >"$SITE_MARKER"
      if [[ $SITE_MODE == proxy ]]; then
        ok "已部署反代模式本地降级兜底页到 $WEBROOT（上游：$SITE_PROXY_URL）"
      else
        ok "已部署纯静态开发者工具站到 $WEBROOT"
      fi
      ;;

    custom)
      [[ -n $SITE_CUSTOM_SRC ]] || die "SITE_MODE=custom 需要指定 SITE_CUSTOM_SRC"
      if [[ -d $SITE_CUSTOM_SRC ]]; then
        want="$(printf '%s\n%s\n' "$mode_sig" "$(dir_fingerprint "$SITE_CUSTOM_SRC")" | sha256sum | awk '{print $1}')"
        if [[ $have == "$want" ]]; then
          ok "自定义伪装站已是最新（$SITE_CUSTOM_SRC）"
          return 0
        fi
        find "$WEBROOT" -mindepth 1 -maxdepth 1 ! -name '.well-known' -exec rm -rf {} +
        cp -a "$SITE_CUSTOM_SRC/." "$WEBROOT/"
        chown -R root:root "$WEBROOT"
        find "$WEBROOT" -type d -exec chmod 755 {} +
        find "$WEBROOT" -type f -exec chmod 644 {} +
        printf '%s\n' "$want" >"$SITE_MARKER"
        ok "已从本地目录同步自定义伪装站：$SITE_CUSTOM_SRC → $WEBROOT"
      elif [[ $SITE_CUSTOM_SRC =~ ^(https?://|git@) ]]; then
        command -v git >/dev/null 2>&1 || {
          export DEBIAN_FRONTEND=noninteractive
          apt-get update -qq >/dev/null 2>&1 || true
          apt-get install -y -qq --no-install-recommends git >/dev/null 2>&1 || die "安装 git 失败，无法拉取自定义站点仓库"
        }
        local clone_dir="$WORK_DIR/custom-site"
        git clone --depth 1 "$SITE_CUSTOM_SRC" "$clone_dir" >/dev/null 2>&1 || die "无法克隆自定义站点仓库：$SITE_CUSTOM_SRC"
        rm -rf "$clone_dir/.git"
        find "$WEBROOT" -mindepth 1 -maxdepth 1 ! -name '.well-known' -exec rm -rf {} +
        cp -a "$clone_dir/." "$WEBROOT/"
        chown -R root:root "$WEBROOT"
        find "$WEBROOT" -type d -exec chmod 755 {} +
        find "$WEBROOT" -type f -exec chmod 644 {} +
        printf '%s\n' "$(dir_fingerprint "$WEBROOT")" >"$SITE_MARKER"
        ok "已从 Git 仓库同步自定义伪装站：$SITE_CUSTOM_SRC → $WEBROOT"
      else
        die "SITE_CUSTOM_SRC 既不是有效本地目录也不是 Git URL：$SITE_CUSTOM_SRC"
      fi
      ;;

    minimal | *)
      want="$(printf '%s\n%s\n' "$mode_sig" "$(dir_fingerprint "$HERE/site")" | sha256sum | awk '{print $1}')"
      if [[ $have == "$want" ]]; then
        ok "极简伪装站已是最新（$WEBROOT）"
        return 0
      fi
      find "$WEBROOT" -mindepth 1 -maxdepth 1 ! -name '.well-known' -exec rm -rf {} +
      cp -a "$HERE/site/." "$WEBROOT/"
      rm -rf "$WEBROOT/tool"
      # 按当前主域名前缀动态替换品牌名，避免多台 VPS 站点雷同
      local label="${DOMAIN%%.*}"
      label="${label^}"
      [[ -n $label ]] || label="DevNote"
      find "$WEBROOT" -type f \( -name '*.html' -o -name '*.js' -o -name '*.css' \) -exec sed -i "s|LinNote|${label}|g" {} +
      chown -R root:root "$WEBROOT"
      find "$WEBROOT" -type d -exec chmod 755 {} +
      find "$WEBROOT" -type f -exec chmod 644 {} +
      printf '%s\n' "$want" >"$SITE_MARKER"
      ok "已部署动态化极简博客到 $WEBROOT（站名：${label} 小站）"
      ;;
  esac
}
