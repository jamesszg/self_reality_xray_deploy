#!/usr/bin/env bash
# uninstall.sh -- 安全卸载 self_reality_xray_deploy 在本机创建的全部内容（Xray / Hysteria2 / Nginx stream / 订阅 / CLI）。
set -Eeuo pipefail

readonly HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config.sh
source "$HERE/config.sh"
# shellcheck source=lib/common.sh
source "$HERE/lib/common.sh"
# shellcheck source=lib/state.sh
source "$HERE/lib/state.sh"
# shellcheck source=lib/settings.sh
source "$HERE/lib/settings.sh"
# shellcheck source=lib/site.sh
source "$HERE/lib/site.sh"
# shellcheck source=lib/nginx.sh
source "$HERE/lib/nginx.sh"

parse_global_flags "$@"
PURGE=0
a=''
for a in "${GLOBAL_ARGS[@]+"${GLOBAL_ARGS[@]}"}"; do
  case $a in
    --purge) PURGE=1 ;;
    '') ;;
    *) die "未知参数：$a（uninstall.sh 只接受 --purge / --yes / --ask）" ;;
  esac
done

main() {
  need_root

  if (( INTERACTIVE )); then
    printf '%s\n' "即将卸载以下内容（删除前会先备份到 $BACKUP_DIR/）："
    printf '%s\n' "  · Xray / Hysteria2 / sing-box：服务、二进制、专用用户、配置目录"
    printf '%s\n' "  · nginx 配置：HTTP/HTTPS/内部8080 与 stream SNI 分流"
    printf '%s\n' "  · 全局运维命令：$CLI_BIN / $CLI_ALIAS_BIN、证书重载钩子、静态订阅与 journald 限额"
    [[ -n $DOMAIN ]] && printf '%s\n' "  · 证书文件：$CERT_DIR_DOMAIN"
    if (( PURGE )); then
      printf '%s\n' "  · （--purge）伪装站：$WEBROOT、acme.sh 证书与定时任务、状态目录 $STATE_DIR、日志 $LOG_DIR"
    fi
    if ! ask_yn "确认卸载吗？[y/N] " n; then
      printf '%s\n' "已取消，未做任何修改。"
      return 0
    fi
  elif (( ! ASSUME_YES )); then
    die "非交互模式运行卸载必须显式传入 --yes 参数确认，已中止以防误删。"
  fi

  local backup="$BACKUP_DIR/removed-$(date +%Y%m%d-%H%M%S)" path
  install -d -m 700 "$backup"
  for path in "$XRAY_CONF_DIR" "$XRAY_UNIT" "$HY2_CONF_DIR" "$HY2_UNIT" "$SINGBOX_CONF_DIR" "$SINGBOX_UNIT" "$NGINX_MAIN_CONF" "$NGINX_HTTP_CONF" "$NGINX_SSL_CONF" "$NGINX_INTERNAL_HTTP_CONF" "$NGINX_STREAM_CONF" "$STATE_DIR"; do
    if [[ -e $path ]]; then cp -a "$path" "$backup/"; fi
  done

  systemctl disable --now xray >/dev/null 2>&1 || true
  rm -f "$XRAY_UNIT"
  rm -rf "$XRAY_CONF_DIR" "$XRAY_ASSET_DIR"
  rm -f "$XRAY_BIN"
  if getent passwd "$XRAY_USER" >/dev/null; then userdel "$XRAY_USER" 2>/dev/null || true; fi

  systemctl disable --now hysteria-server >/dev/null 2>&1 || true
  rm -f "$HY2_UNIT" "$HY2_BIN"
  rm -rf "$HY2_CONF_DIR"
  if getent passwd "$HY2_USER" >/dev/null; then userdel "$HY2_USER" 2>/dev/null || true; fi

  systemctl disable --now sing-box >/dev/null 2>&1 || true
  rm -f "$SINGBOX_UNIT" "$SINGBOX_BIN"
  rm -rf "$SINGBOX_CONF_DIR"
  if getent passwd "$SINGBOX_USER" >/dev/null; then userdel "$SINGBOX_USER" 2>/dev/null || true; fi

  systemctl daemon-reload
  systemctl reset-failed xray hysteria-server sing-box >/dev/null 2>&1 || true
  ok "已卸载 Xray / Hysteria2 / sing-box"

  rm -f "$CLI_BIN" "$CLI_ALIAS_BIN" "$JOURNALD_CONF" "$CERT_RELOAD_HOOK"
  rm -rf "$SUB_WEB_DIR"
  systemctl reload-or-restart systemd-journald >/dev/null 2>&1 || true
  ok "已移除全局 CLI、证书钩子、静态订阅与 journald 限额"

  remove_nginx_stream_config
  rm -f "/etc/nginx/sites-enabled/$(basename "$NGINX_HTTP_CONF")" "/etc/nginx/sites-enabled/$(basename "$NGINX_SSL_CONF")" \
    "$NGINX_HTTP_CONF" "$NGINX_SSL_CONF"
  if [[ -d /etc/nginx/sites-enabled ]] && [[ -z $(ls -A /etc/nginx/sites-enabled/) && -f /etc/nginx/sites-available/default ]]; then
    ln -sfn /etc/nginx/sites-available/default /etc/nginx/sites-enabled/default
  fi
  if command -v nginx >/dev/null 2>&1 && nginx -t -q 2>/dev/null; then
    if systemctl is-active --quiet nginx; then systemctl reload nginx; fi
    ok "已移除 nginx 虚拟主机与 stream 分流；nginx 已重载"
  else
    warn "nginx 未安装或配置无效；虚拟主机与 stream 文件已移除"
  fi

  if [[ -n $DOMAIN && -d $CERT_DIR_DOMAIN ]]; then
    rm -rf "$CERT_DIR_DOMAIN"
    ok "已删除证书文件（$CERT_DIR_DOMAIN）"
  fi

  if (( PURGE )); then
    if [[ -n $DOMAIN && -x $ACME_HOME/acme.sh ]]; then
      "$ACME_HOME/acme.sh" --home "$ACME_HOME" --remove -d "$DOMAIN" --ecc >/dev/null 2>&1 || true
      ok "已删除 acme.sh 中 $DOMAIN 的证书"
    fi
    if crontab -l 2>/dev/null | grep -qE 'acme\.sh.*--cron'; then
      crontab -l 2>/dev/null | grep -vE 'acme\.sh.*--cron' | crontab - || true
      ok "已移除 acme.sh 续期定时任务"
    fi
    if [[ -f $SITE_MARKER ]]; then
      find "$WEBROOT" -mindepth 1 -delete
      ok "已删除伪装站（$WEBROOT）"
    fi
    rm -rf "$STATE_DIR" "$LOG_DIR"
    ok "已清理状态目录（$STATE_DIR）与日志目录（$LOG_DIR）"
  fi

  printf '被删除文件的备份位置：%s\n' "$backup"
}

main
