#!/usr/bin/env bash
# Managed by self_reality_xray_deploy -- 统一证书续期后权限修复与多服务重载钩子。
# 由 acme.sh --reloadcmd 触发：确保 ssl-cert 组（含 hysteria 用户）可读私钥，并重载 nginx 与 hysteria-server。
set -eu

CERT_DIR="__CERT_DIR__"
CERT_DIR_DOMAIN="__CERT_DIR_DOMAIN__"
CERT_FULLCHAIN="__CERT_FULLCHAIN__"
CERT_PRIVKEY="__CERT_PRIVKEY__"
CERT_GROUP="__CERT_GROUP__"
XRAY_CONF_DIR="__XRAY_CONF_DIR__"
SINGBOX_CONF="__SINGBOX_CONF__"

if getent group "$CERT_GROUP" >/dev/null 2>&1; then
  [ -d "$CERT_DIR" ] && chown root:"$CERT_GROUP" "$CERT_DIR" && chmod 750 "$CERT_DIR"
  [ -d "$CERT_DIR_DOMAIN" ] && chown root:"$CERT_GROUP" "$CERT_DIR_DOMAIN" && chmod 750 "$CERT_DIR_DOMAIN"
  [ -f "$CERT_FULLCHAIN" ] && chown root:"$CERT_GROUP" "$CERT_FULLCHAIN" && chmod 644 "$CERT_FULLCHAIN"
  [ -f "$CERT_PRIVKEY" ] && chown root:"$CERT_GROUP" "$CERT_PRIVKEY" && chmod 640 "$CERT_PRIVKEY"
fi

if systemctl is-active --quiet nginx 2>/dev/null; then
  nginx -t -q && systemctl reload nginx
fi

if systemctl is-active --quiet hysteria-server 2>/dev/null; then
  systemctl restart hysteria-server
fi

if systemctl is-active --quiet xray 2>/dev/null && [ -f "$XRAY_CONF_DIR/config.json" ] && grep -Fq "$CERT_PRIVKEY" "$XRAY_CONF_DIR/config.json" 2>/dev/null; then
  systemctl restart xray
fi

if systemctl is-active --quiet sing-box 2>/dev/null && [ -f "$SINGBOX_CONF" ] && grep -Fq "$CERT_PRIVKEY" "$SINGBOX_CONF" 2>/dev/null; then
  systemctl restart sing-box
fi
