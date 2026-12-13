#!/usr/bin/env bash
# config.sh -- self_reality_xray_deploy 共享配置（供 deploy.sh / verify.sh / uninstall.sh / srd.sh 使用）。
#
# 配置优先级（高 → 低）：
#   1. 环境变量（如 DOMAIN=example.com bash deploy.sh --yes）或交互式向导输入
#   2. 已保存的配置（$STATE_DIR/settings.env，兼容旧版 /root/reality-deploy/settings.env）
#   3. 内置默认值（不含任何写死的个人域名或密钥）

readonly PROJECT_NAME="self_reality_xray_deploy"
readonly BUNDLE_NAME="self_reality_xray_deploy.run"
readonly CLI_NAME="srd"
readonly CLI_BIN="/usr/local/bin/srd"
readonly CLI_ALIAS_BIN="/usr/local/bin/rd"

readonly VPS_OPTIMIZE_URL="https://raw.githubusercontent.com/jamesszg/vps_optimize/main/vps_optimize.sh"
readonly SNI_TLS_TEST_URL="https://raw.githubusercontent.com/jamesszg/SNI-TLS-test_forked/main/sni_tls_test.sh"

# 所有可持久化的配置项（按交互询问顺序排列）
readonly SETTINGS=(
  DOMAIN XRAY_PORT NGINX_PORT XRAY_SELF_PORT
  XRAY_LISTEN NGINX_LISTEN ACME_CA XRAY_FINGERPRINT XRAY_VERSION CERT_RENEW_WINDOW_DAYS XRAY_USER
  MAX_TIME_DIFF BLOCK_BITTORRENT OUTBOUND_DOMAIN_STRATEGY
  WEBROOT CERT_DIR ACME_HOME XRAY_BIN XRAY_CONF_DIR XRAY_ASSET_DIR CRED_FILE LOG_DIR
)

# 持久化状态目录与旧版兼容路径
readonly STATE_DIR="${STATE_DIR:-/etc/self_reality_xray_deploy}"
readonly LEGACY_INSTALL_DIR="/root/reality-deploy"
readonly SETTINGS_FILE="${SETTINGS_FILE:-$STATE_DIR/settings.env}"
readonly USERS_FILE="${USERS_FILE:-$STATE_DIR/users.json}"
readonly REALITIES_FILE="${REALITIES_FILE:-$STATE_DIR/realities.json}"
readonly EXPORT_DIR="${EXPORT_DIR:-$STATE_DIR/clients}"
readonly BACKUP_DIR="${BACKUP_DIR:-/var/backups/self_reality_xray_deploy}"

# 本部署管理的系统固定路径
readonly NGINX_MAIN_CONF=/etc/nginx/nginx.conf
readonly NGINX_HTTP_CONF=/etc/nginx/sites-available/reality-http.conf
readonly NGINX_SSL_CONF=/etc/nginx/sites-available/reality-ssl.conf
readonly NGINX_DEFAULT_SITE=/etc/nginx/sites-enabled/default
readonly NGINX_STREAM_AVAIL_DIR=/etc/nginx/stream-available
readonly NGINX_STREAM_ENABLED_DIR=/etc/nginx/stream-enabled
readonly NGINX_STREAM_CONF=/etc/nginx/stream-available/srd-stream.conf
readonly NGINX_STREAM_BEGIN="# BEGIN self_reality_xray_deploy managed stream"
readonly NGINX_STREAM_END="# END self_reality_xray_deploy managed stream"
readonly XRAY_UNIT=/etc/systemd/system/xray.service
readonly JOURNALD_CONF=/etc/systemd/journald.conf.d/99-self-reality-xray-deploy.conf
readonly CERT_RELOAD_CMD="systemctl reload nginx"

# 外部大站 REALITY 回环端口起始值（10443 留给主自偷 REALITY，10444+ 留给外部大站 REALITY）
readonly XRAY_STEAL_PORT_START=10444

# 两级依赖：Stage 0 入口引导包 vs 功能组件包
readonly BOOTSTRAP_PACKAGES=(curl ca-certificates openssl jq unzip iproute2 tar gzip procps)
readonly FEATURE_PACKAGES=(nginx libnginx-mod-stream cron qrencode)

# 从配置源安全读取单个键值（不执行 shell，杜绝 source 注入）
_read_setting_from_file() { # _read_setting_from_file <文件> <键名>
  local file=$1 key=$2
  [[ -r $file ]] || return 1
  awk -v k="$key" '
    /^[[:space:]]*(#|$)/ { next }
    {
      pos = index($0, "=")
      if (pos > 1 && substr($0, 1, pos - 1) == k) {
        val = substr($0, pos + 1)
        gsub(/\r$/, "", val)
        print val
        exit
      }
    }
  ' "$file"
}

# 按三层优先级加载设置并计算派生路径（交互结束后会再次调用）
load_settings() {
  local name value src_file=''
  if [[ -r $SETTINGS_FILE ]]; then
    src_file=$SETTINGS_FILE
  elif [[ -n ${HERE:-} && -r $HERE/settings.env ]]; then
    src_file="$HERE/settings.env"
  elif [[ -r $LEGACY_INSTALL_DIR/settings.env ]]; then
    src_file="$LEGACY_INSTALL_DIR/settings.env"
  fi

  for name in "${SETTINGS[@]}"; do
    if [[ -z ${!name+x} && -n $src_file ]]; then
      value="$(_read_setting_from_file "$src_file" "$name" || true)"
      if [[ -n $value ]]; then
        printf -v "$name" '%s' "$value"
      fi
    fi
  done

  # 核心监听参数（公网 XRAY_PORT 由 Nginx stream 接管；XRAY_SELF_PORT 和 NGINX_PORT 仅监听本机回环）
  DOMAIN="${DOMAIN:-}"
  XRAY_LISTEN="${XRAY_LISTEN:-0.0.0.0}"
  XRAY_PORT="${XRAY_PORT:-443}"
  NGINX_LISTEN="${NGINX_LISTEN:-127.0.0.1}"
  NGINX_PORT="${NGINX_PORT:-8443}"
  XRAY_SELF_PORT="${XRAY_SELF_PORT:-10443}"

  # 路径设置
  WEBROOT="${WEBROOT:-/var/www/html}"
  CERT_DIR="${CERT_DIR:-/etc/nginx/ssl}"
  ACME_HOME="${ACME_HOME:-/root/.acme.sh}"
  XRAY_BIN="${XRAY_BIN:-/usr/local/bin/xray}"
  XRAY_CONF_DIR="${XRAY_CONF_DIR:-/usr/local/etc/xray}"
  XRAY_ASSET_DIR="${XRAY_ASSET_DIR:-/usr/local/share/xray}"
  XRAY_USER="${XRAY_USER:-xray}"
  CRED_FILE="${CRED_FILE:-$XRAY_CONF_DIR/reality.env}"
  LOG_DIR="${LOG_DIR:-/var/log/self_reality_xray_deploy}"

  # 安全、协议与行为设置
  XRAY_VERSION="${XRAY_VERSION:-}"
  XRAY_FINGERPRINT="${XRAY_FINGERPRINT:-chrome}"
  CERT_RENEW_WINDOW_DAYS="${CERT_RENEW_WINDOW_DAYS:-20}"
  CERT_KEYLENGTH="${CERT_KEYLENGTH:-ec-384}"
  ACME_CA="${ACME_CA:-letsencrypt}"
  MAX_TIME_DIFF="${MAX_TIME_DIFF:-60000}"
  BLOCK_BITTORRENT="${BLOCK_BITTORRENT:-0}"
  OUTBOUND_DOMAIN_STRATEGY="${OUTBOUND_DOMAIN_STRATEGY:-auto}"

  # 流程触发控制（主要供自动化 --yes 模式覆盖：ask / 0 / 1 / network）
  RUN_VPS_OPTIMIZE="${RUN_VPS_OPTIMIZE:-ask}"
  RUN_SNI_TEST="${RUN_SNI_TEST:-ask}"

  # 派生变量
  DOMAIN="${DOMAIN,,}"
  CERT_DIR_DOMAIN="$CERT_DIR/$DOMAIN"
  CERT_FULLCHAIN="$CERT_DIR_DOMAIN/fullchain.pem"
  CERT_PRIVKEY="$CERT_DIR_DOMAIN/privkey.pem"
  SITE_MARKER="$WEBROOT/.reality-deploy-site"

  if [[ $XRAY_PORT == 443 ]]; then
    HTTPS_PORT_SUFFIX=''
  else
    HTTPS_PORT_SUFFIX=":$XRAY_PORT"
  fi
}

load_settings
