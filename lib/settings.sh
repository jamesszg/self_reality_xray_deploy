#!/usr/bin/env bash
# lib/settings.sh -- 交互式配置向导（全中文提示）与参数严格校验，供 deploy.sh / uninstall.sh 使用。
# 依赖：config.sh, lib/common.sh。

INTERACTIVE=0
ASSUME_YES=0
FORCE_ASK=0
GLOBAL_ARGS=()

_has_tty() { [[ -t 1 ]] && sh -c ': </dev/tty' 2>/dev/null; }

parse_global_flags() {
  local a args=()
  for a in "$@"; do
    case $a in
      --yes | -y) ASSUME_YES=1 ;;
      --ask) FORCE_ASK=1 ;;
      *) args+=("$a") ;;
    esac
  done
  GLOBAL_ARGS=("${args[@]+"${args[@]}"}")
  if (( FORCE_ASK )) || { (( ! ASSUME_YES )) && { [[ -t 0 && -t 1 ]] || _has_tty; }; }; then INTERACTIVE=1; fi
}

[[ -n ${HERE:-} ]] || die "settings.sh 必须在设置 HERE 之后被 source"

# ---- 单项校验 ---------------------------------------------------------------
check_domain() {
  local d="${1,,}"
  [[ $d =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]] ||
    { printf '  ✗ “%s”不是有效的域名（例如 node1.example.com，只能含字母、数字、连字符和点）\n' "$1" >&2; return 1; }
}

check_port() {
  if [[ ! $1 =~ ^[1-9][0-9]{0,4}$ ]] || (( 10#$1 > 65535 )); then
    printf '  ✗ “%s”不是有效端口（1–65535 的数字）\n' "$1" >&2
    return 1
  fi
}

check_fingerprint() {
  [[ $1 =~ ^[a-z0-9]+$ ]] ||
    { printf '  ✗ “%s”不是有效的 uTLS 指纹（小写字母/数字，例如 chrome、firefox、safari、ios）\n' "$1" >&2; return 1; }
}

check_days() {
  [[ $1 =~ ^[0-9]+$ ]] ||
    { printf '  ✗ “%s”不是有效的天数（非负整数）\n' "$1" >&2; return 1; }
}

check_nonneg_int() {
  [[ $1 =~ ^[0-9]+$ ]] ||
    { printf '  ✗ “%s”不是有效的非负整数\n' "$1" >&2; return 1; }
}

check_bool01() {
  [[ $1 == 0 || $1 == 1 ]] ||
    { printf '  ✗ “%s”必须为 0 或 1\n' "$1" >&2; return 1; }
}

check_outbound_strategy() {
  case $1 in
    auto | UseIPv4 | UseIPv6 | AsIs | ForceIP | ForceIPv4 | ForceIPv6) return 0 ;;
    *)
      printf '  ✗ “%s”不是有效的出站域名策略（可选：auto / UseIPv4 / UseIPv6 / AsIs）\n' "$1" >&2
      return 1
      ;;
  esac
}

check_version() {
  [[ -z $1 || $1 =~ ^v?[0-9]+(\.[0-9]+){1,3}$ ]] ||
    { printf '  ✗ “%s”不是有效的版本号（例如 26.11.9；留空表示最新版）\n' "$1" >&2; return 1; }
}

check_name() {
  [[ $1 =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] ||
    { printf '  ✗ “%s”不是有效的系统用户名（小写字母开头，含字母/数字/下划线/连字符）\n' "$1" >&2; return 1; }
}

check_path() {
  if [[ $1 != /* ]]; then
    printf '  ✗ “%s”不是绝对路径（必须以 / 开头）\n' "$1" >&2
    return 1
  fi
  if [[ $1 =~ [[:space:]] ]]; then
    printf '  ✗ 路径“%s”包含空格，不支持\n' "$1" >&2
    return 1
  fi
}

check_ca() {
  [[ $1 =~ ^[a-z0-9]+$ ]] ||
    { printf '  ✗ “%s”不是有效的 CA 名称（小写字母/数字，例如 letsencrypt、zerossl、buypass）\n' "$1" >&2; return 1; }
}

# 严格校验 IPv4（每段 0-255）或合法 IPv6（含 ::、::1）
check_listen() {
  local addr=$1
  if [[ $addr =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    local IFS=. octets o
    read -ra octets <<<"$addr"
    for o in "${octets[@]}"; do
      if (( 10#$o > 255 )); then
        printf '  ✗ “%s”不是有效的 IPv4 地址（每段须在 0–255 之间）\n' "$addr" >&2
        return 1
      fi
    done
    return 0
  fi
  if [[ $addr == *:* && $addr =~ ^[0-9a-fA-F:]+$ && $addr != *:::* ]]; then
    return 0
  fi
  printf '  ✗ “%s”不是有效的监听地址（例如 0.0.0.0、127.0.0.1、::、::1）\n' "$addr" >&2
  return 1
}

# ---- 询问辅助（兼容 `curl ... | bash` 从 /dev/tty 读取交互输入） -------------
prompt_input() { # prompt_input <变量名> <提示语>
  local __out=$1 __msg=$2 __val=''
  if (( ! FORCE_ASK )) && [[ ! -t 0 ]] && _has_tty; then
    printf '%s' "$__msg" >/dev/tty
    IFS= read -r __val </dev/tty || die "未读到输入，已取消"
  else
    IFS= read -r -p "$__msg" __val || die "未读到输入，已取消"
  fi
  printf -v "$__out" '%s' "$__val"
}

ask_value() { # ask_value <变量名> <中文标签> <校验函数>
  local __var=$1 __label=$2 __check=$3 __default=${!1} input
  while :; do
    if [[ -n $__default ]]; then
      prompt_input input "请输入${__label} [回车 = ${__default}]："
    else
      prompt_input input "请输入${__label}："
    fi
    if [[ -z $input && -n $__default ]]; then input=$__default; fi
    if "$__check" "$input"; then
      printf -v "$__var" '%s' "$input"
      return 0
    fi
    [[ -z $input ]] && printf '  ✗ 不能为空，请重新输入。\n' >&2
  done
}

ask_yn() { # ask_yn <提示（含 [y/N]）> <默认 y|n>；选是返回 0
  local reply=''
  prompt_input reply "$1"
  reply="${reply:-$2}"
  [[ $reply == [Yy] || $reply == [Yy][Ee][Ss] ]]
}

# ---- 保存 / 校验 ------------------------------------------------------------
save_settings() {
  local dir
  dir="$(dirname "$SETTINGS_FILE")"
  [[ -d $dir ]] || install -d -m 700 "$dir"
  local name tmp="$SETTINGS_FILE.tmp.$$"
  {
    printf '# 由 self_reality_xray_deploy 交互式向导保存的配置；删除本文件可恢复默认值并重新询问。\n'
    for name in "${SETTINGS[@]}"; do printf '%s=%s\n' "$name" "${!name}"; done
  } >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$SETTINGS_FILE"
}

# 全部设置的整体校验（交互回答后、以及非交互运行时都会执行）
validate_settings() {
  DOMAIN="${DOMAIN,,}"
  ACME_CA="${ACME_CA,,}"
  XRAY_FINGERPRINT="${XRAY_FINGERPRINT,,}"
  local ok=1
  if [[ -z $DOMAIN ]]; then
    printf '  ✗ 未指定域名 DOMAIN（请使用交互模式输入，或在命令行设置 DOMAIN=your.domain.com）\n' >&2
    ok=0
  else
    check_domain "$DOMAIN" || ok=0
  fi
  check_port "$XRAY_PORT" || ok=0
  check_port "$NGINX_PORT" || ok=0
  check_port "$XRAY_SELF_PORT" || ok=0
  check_listen "$XRAY_LISTEN" || ok=0
  check_listen "$NGINX_LISTEN" || ok=0
  check_ca "$ACME_CA" || ok=0
  check_fingerprint "$XRAY_FINGERPRINT" || ok=0
  check_version "$XRAY_VERSION" || ok=0
  check_days "$CERT_RENEW_WINDOW_DAYS" || ok=0
  check_name "$XRAY_USER" || ok=0
  check_nonneg_int "$MAX_TIME_DIFF" || ok=0
  check_bool01 "$BLOCK_BITTORRENT" || ok=0
  check_outbound_strategy "$OUTBOUND_DOMAIN_STRATEGY" || ok=0
  local path
  for path in "$WEBROOT" "$CERT_DIR" "$ACME_HOME" "$XRAY_BIN" "$XRAY_CONF_DIR" "$XRAY_ASSET_DIR" "$CRED_FILE" "$LOG_DIR"; do
    check_path "$path" || ok=0
  done
  if (( ok )) && (( XRAY_PORT == NGINX_PORT || XRAY_PORT == XRAY_SELF_PORT || NGINX_PORT == XRAY_SELF_PORT )); then
    printf '  ✗ 公网入口端口（%s）、伪装站端口（%s）与自偷回环端口（%s）三者不能相同\n' "$XRAY_PORT" "$NGINX_PORT" "$XRAY_SELF_PORT" >&2
    ok=0
  fi
  if (( ok )) && (( XRAY_PORT == 80 || NGINX_PORT == 80 || XRAY_SELF_PORT == 80 )); then
    printf '  ✗ 80 端口保留给证书验证，入口、伪装站和内部回环都不能使用它\n' >&2
    ok=0
  fi
  (( ok )) || die "配置无效，请修正上面标 ✗ 的项后重试"
}

# ---- 交互主流程（仅 INTERACTIVE=1 时由 deploy.sh 调用） ---------------------
prompt_settings() {
  section "步骤 2：部署配置"
  printf '%s\n' "直接回车使用方括号里的默认值；输入有误会要求重输；按 Ctrl+C 可退出。"

  if (( ! FORCE_ASK )) && [[ -s $SETTINGS_FILE && -n $DOMAIN ]]; then
    printf '%s\n' "检测到已保存配置：域名 ${DOMAIN}，代理端口 ${XRAY_PORT}，伪装站端口 ${NGINX_PORT}，拦截 BT：$( (( BLOCK_BITTORRENT )) && echo 是 || echo 否 )。"
    if ask_yn "直接沿用上次配置？[Y/n] " y; then
      validate_settings
      load_settings
      return 0
    fi
  fi

  printf '\n%s\n' "-- 基础设置（4 项） --"
  ask_value DOMAIN "主域名（须已解析到本机，例如 node1.example.com）" check_domain
  ask_value XRAY_PORT "代理对外监听的 TCP 端口" check_port
  ask_value NGINX_PORT "伪装站回环监听端口（仅本机可访问）" check_port
  if [[ ${BLOCK_BITTORRENT:-0} == 1 ]]; then
    if ask_yn "是否禁用/拦截 BitTorrent (P2P) 流量（防欧美机房 DMCA 投诉）？[Y/n] " y; then
      BLOCK_BITTORRENT=1
    else
      BLOCK_BITTORRENT=0
    fi
  else
    if ask_yn "是否禁用/拦截 BitTorrent (P2P) 流量（防欧美机房 DMCA 投诉）？[y/N] " n; then
      BLOCK_BITTORRENT=1
    else
      BLOCK_BITTORRENT=0
    fi
  fi

  if ask_yn "是否修改高级设置（监听地址、证书 CA、防重放窗口、路径等）？[y/N] " n; then
    printf '\n%s\n' "-- 高级设置 --"
    ask_value XRAY_LISTEN "公网入口监听地址（0.0.0.0 = 所有网卡）" check_listen
    ask_value NGINX_LISTEN "Nginx 伪装站回环监听地址" check_listen
    ask_value XRAY_SELF_PORT "Xray 自偷 REALITY 内部回环端口（默认 10443）" check_port
    ask_value ACME_CA "证书签发机构（letsencrypt / zerossl / buypass）" check_ca
    ask_value XRAY_FINGERPRINT "客户端 uTLS 指纹（chrome / firefox / safari / ios 等）" check_fingerprint
    ask_value XRAY_VERSION "Xray 版本（回车 = 总是使用最新版）" check_version
    ask_value CERT_RENEW_WINDOW_DAYS "证书剩余多少天内重新部署时补签（天）" check_days
    ask_value MAX_TIME_DIFF "REALITY 防重放最大时间差（毫秒，推荐 60000）" check_nonneg_int
    ask_value OUTBOUND_DOMAIN_STRATEGY "出站域名策略（auto=无IPv6自动UseIPv4 / UseIPv4 / AsIs）" check_outbound_strategy
    ask_value XRAY_USER "运行 Xray 的系统用户" check_name
    ask_value WEBROOT "伪装站网站根目录" check_path
    ask_value CERT_DIR "证书存放目录" check_path
    ask_value ACME_HOME "acme.sh 安装目录" check_path
    ask_value XRAY_BIN "xray 可执行文件路径" check_path
    ask_value XRAY_CONF_DIR "Xray 配置目录" check_path
    ask_value XRAY_ASSET_DIR "Xray 资源目录（geo 数据文件）" check_path
    ask_value CRED_FILE "凭据文件路径（UUID / 密钥）" check_path
    ask_value LOG_DIR "部署日志目录" check_path
  fi

  validate_settings
  load_settings
  save_settings
  ok "配置已保存到 ${SETTINGS_FILE}（之后运行会自动沿用；删除该文件可重新询问）"
}
