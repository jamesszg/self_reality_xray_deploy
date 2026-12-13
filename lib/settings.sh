#!/usr/bin/env bash
# lib/settings.sh -- 交互式多协议方案向导、精选反代伪装站菜单与严格校验。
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

check_optional_domain() {
  [[ -z $1 ]] && return 0
  check_domain "$1"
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

check_ws_mode() {
  case ${1,,} in
    none | vless | vmess) return 0 ;;
    *) printf '  ✗ “%s”无效（可选：none / vless / vmess）\n' "$1" >&2; return 1 ;;
  esac
}

check_pq_mode() {
  case ${1,,} in
    none | mldsa65 | vlessenc) return 0 ;;
    *) printf '  ✗ “%s”无效（可选：none / mldsa65 / vlessenc）\n' "$1" >&2; return 1 ;;
  esac
}

check_site_mode() {
  case ${1,,} in
    proxy | tool | custom | minimal) return 0 ;;
    *) printf '  ✗ “%s”无效（可选：proxy / tool / custom / minimal）\n' "$1" >&2; return 1 ;;
  esac
}

check_https_url() {
  [[ $1 =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?(/.*)?$ ]] ||
    { printf '  ✗ “%s”不是有效的 HTTP(S) URL（例如 https://wangdoc.com）\n' "$1" >&2; return 1; }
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
    { printf '  ✗ “%s”不是有效的用户名（小写字母开头，含字母/数字/下划线/连字符，最多 32 位）\n' "$1" >&2; return 1; }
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

check_keylength() {
  case $1 in
    ec-256 | ec-384 | 2048 | 3072 | 4096) return 0 ;;
    *) printf '  ✗ “%s”不是有效的密钥长度（推荐 ec-384）\n' "$1" >&2; return 1 ;;
  esac
}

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

validate_settings() {
  DOMAIN="${DOMAIN,,}"
  CDN_DOMAIN="${CDN_DOMAIN,,}"
  ACME_CA="${ACME_CA,,}"
  XRAY_FINGERPRINT="${XRAY_FINGERPRINT,,}"
  WS_MODE="${WS_MODE,,}"
  PQ_MODE="${PQ_MODE,,}"
  SITE_MODE="${SITE_MODE,,}"
  [[ -n $CDN_DOMAIN && $CDN_DOMAIN == "$DOMAIN" ]] && CDN_DOMAIN=''

  local ok=1
  if [[ -z $DOMAIN ]]; then
    printf '  ✗ 未指定域名 DOMAIN（请使用交互模式输入，或在命令行设置 DOMAIN=your.domain.com）\n' >&2
    ok=0
  else
    check_domain "$DOMAIN" || ok=0
  fi
  check_optional_domain "$CDN_DOMAIN" || ok=0
  check_port "$XRAY_PORT" || ok=0
  check_port "$NGINX_PORT" || ok=0
  check_port "$XRAY_SELF_PORT" || ok=0
  check_port "$HY2_PORT" || ok=0
  check_listen "$XRAY_LISTEN" || ok=0
  check_listen "$NGINX_LISTEN" || ok=0
  check_bool01 "$ENABLE_REALITY_SELF" || ok=0
  check_bool01 "$ENABLE_HY2" || ok=0
  check_bool01 "$ENABLE_XHTTP" || ok=0
  check_ws_mode "$WS_MODE" || ok=0
  check_bool01 "$ENABLE_TROJAN" || ok=0
  check_pq_mode "$PQ_MODE" || ok=0
  check_site_mode "$SITE_MODE" || ok=0
  check_bool01 "$ENABLE_SUB" || ok=0
  check_ca "$ACME_CA" || ok=0
  check_keylength "$CERT_KEYLENGTH" || ok=0
  check_fingerprint "$XRAY_FINGERPRINT" || ok=0
  check_version "$XRAY_VERSION" || ok=0
  check_version "$HY2_VERSION" || ok=0
  check_days "$CERT_RENEW_WINDOW_DAYS" || ok=0
  check_name "$XRAY_USER" || ok=0
  check_nonneg_int "$MAX_TIME_DIFF" || ok=0
  check_bool01 "$BLOCK_BITTORRENT" || ok=0
  check_outbound_strategy "$OUTBOUND_DOMAIN_STRATEGY" || ok=0
  if [[ $SITE_MODE == proxy ]]; then
    check_https_url "$SITE_PROXY_URL" || ok=0
  fi
  if [[ $SITE_MODE == custom && -z $SITE_CUSTOM_SRC ]]; then
    printf '  ✗ SITE_MODE=custom 时必须提供 SITE_CUSTOM_SRC（本地目录或 Git 仓库地址）\n' >&2
    ok=0
  fi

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
  if (( ok )) && (( ENABLE_REALITY_SELF == 0 && ENABLE_HY2 == 0 && ENABLE_XHTTP == 0 && ENABLE_TROJAN == 0 )) && [[ $WS_MODE == none ]]; then
    printf '  ✗ 至少需要启用一种代理协议\n' >&2
    ok=0
  fi
  (( ok )) || die "配置无效，请修正上面标 ✗ 的项后重试"
}

# 生成当前已选协议摘要（用于回显）
format_protocol_summary() {
  local -a parts=()
  (( ENABLE_REALITY_SELF )) && parts+=("VLESS+Vision+REALITY")
  (( ENABLE_HY2 )) && parts+=("Hysteria2(UDP:${HY2_PORT})")
  (( ENABLE_XHTTP )) && parts+=("VLESS+XHTTP+TLS")
  [[ $WS_MODE != none ]] && parts+=("${WS_MODE^^}+WS+TLS")
  (( ENABLE_TROJAN )) && parts+=("Trojan+WS+TLS")
  [[ $PQ_MODE != none ]] && parts+=("后量子:${PQ_MODE}")
  local IFS=' + '
  printf '%s' "${parts[*]:-无}"
}

# 交互选择伪装站模式（含精选反代菜单 + 上游实测）
prompt_site_settings() {
  printf '\n%s\n' "-- 伪装站模式 --"
  printf '%s\n' "  1) 反向代理真实站点（默认推荐：内置文档/博客/公版名著站 + 502 自动降级到本地页）"
  printf '%s\n' "  2) 纯静态开发者实用工具站（零外部依赖，JSON/Base64/时间戳/UUID，按域名动态命名）"
  printf '%s\n' "  3) 自定义本地目录或 Git 静态仓库"
  printf '%s\n' "  4) 动态化极简博客（按主域名自动生成站名，杜绝多机撞脸）"

  local def_idx=1
  case $SITE_MODE in
    proxy) def_idx=1 ;;
    tool) def_idx=2 ;;
    custom) def_idx=3 ;;
    minimal) def_idx=4 ;;
  esac

  local choice=''
  prompt_input choice "请选择伪装站模式 [回车 = ${def_idx}]："
  choice="${choice:-$def_idx}"

  case $choice in
    2)
      SITE_MODE=tool
      ;;
    3)
      SITE_MODE=custom
      prompt_input SITE_CUSTOM_SRC "请输入本地静态目录绝对路径或 Git 仓库 URL [回车 = ${SITE_CUSTOM_SRC:-无}]："
      ;;
    4)
      SITE_MODE=minimal
      ;;
    *)
      SITE_MODE=proxy
      printf '\n%s\n' "  推荐反代目标（低敏感、加载快、无 Cloudflare JS 拦截）："
      printf '%s\n' "    1) https://wangdoc.com         —— 网道开源编程文档（中文）"
      printf '%s\n' "    2) https://hello-algo.com      —— Hello 算法在线开源书（中文）"
      printf '%s\n' "    3) https://jvns.ca             —— Julia Evans 极简技术博客（英文）"
      printf '%s\n' "    4) https://standardebooks.org  —— Standard Ebooks 公版经典名著阅读站（英文）"
      printf '%s\n' "    5) https://www.gutenberg.org   —— 古登堡计划公版书库（英文）"
      printf '%s\n' "    6) 手动输入任意 HTTPS 站点 URL"
      local pchoice='' custom_url=''
      prompt_input pchoice "请选择反代站点 [回车 = 1]："
      pchoice="${pchoice:-1}"
      case $pchoice in
        1) SITE_PROXY_URL="https://wangdoc.com" ;;
        2) SITE_PROXY_URL="https://hello-algo.com" ;;
        3) SITE_PROXY_URL="https://jvns.ca" ;;
        4) SITE_PROXY_URL="https://standardebooks.org" ;;
        5) SITE_PROXY_URL="https://www.gutenberg.org" ;;
        *)
          ask_value SITE_PROXY_URL "目标反代站 URL（如 https://example.org）" check_https_url
          ;;
      esac
      # 若已有 curl，就地做一次快速可达性提示（不强制阻断）
      if command -v curl >/dev/null 2>&1 && declare -F probe_proxy_upstream >/dev/null 2>&1; then
        probe_proxy_upstream "$SITE_PROXY_URL" || true
      fi
      ;;
  esac
}

# 交互选择协议方案矩阵（预设 + 自定义 + 可选后量子 + 可选 CDN 子域名）
prompt_protocol_matrix() {
  printf '\n%s\n' "-- 协议与安全方案选择（单 443 端口复用）--"
  printf '%s\n' "  1) 推荐双栈（默认）：自偷 VLESS+Vision+REALITY (TCP) + Hysteria2 (UDP 443 晚高峰提速)"
  printf '%s\n' "  2) 全能立体抗封：自偷 REALITY + Hysteria2 + VLESS+XHTTP+TLS（支持 CDN 复活）+ 可选外部大站"
  printf '%s\n' "  3) 极简纯净：仅自偷 VLESS+Vision+REALITY (TCP)"
  printf '%s\n' "  4) 自定义逐项挑选（VLESS / VMess / Trojan / Hysteria2 / TCP / WS / XHTTP / REALITY / TLS / 后量子）"

  local preset=''
  prompt_input preset "请选择部署方案 [回车 = 1]："
  preset="${preset:-1}"

  case $preset in
    1)
      ENABLE_REALITY_SELF=1
      ENABLE_HY2=1
      ENABLE_XHTTP=0
      WS_MODE=none
      ENABLE_TROJAN=0
      PQ_MODE=none
      ;;
    2)
      ENABLE_REALITY_SELF=1
      ENABLE_HY2=1
      ENABLE_XHTTP=1
      WS_MODE=none
      ENABLE_TROJAN=0
      PQ_MODE=none
      ;;
    3)
      ENABLE_REALITY_SELF=1
      ENABLE_HY2=0
      ENABLE_XHTTP=0
      WS_MODE=none
      ENABLE_TROJAN=0
      PQ_MODE=none
      ;;
    4)
      printf '\n%s\n' "  [自定义协议矩阵]（直接回车采用方括号默认值）："
      if ask_yn "  · 启用自偷 VLESS + TCP(Vision) + REALITY（主力直连）？[Y/n] " y; then ENABLE_REALITY_SELF=1; else ENABLE_REALITY_SELF=0; fi
      if ask_yn "  · 启用 Hysteria2（UDP 443 QUIC，晚高峰高丢包提速）？[Y/n] " y; then ENABLE_HY2=1; else ENABLE_HY2=0; fi
      if ask_yn "  · 启用 VLESS + XHTTP + TLS（Xray 新一代传输，支持过 Cloudflare CDN）？[y/N] " n; then ENABLE_XHTTP=1; else ENABLE_XHTTP=0; fi

      printf '%s\n' "  · WebSocket + TLS 传输（经典 CDN 兜底，广泛兼容老客户端）："
      printf '%s\n' "      0) 不启用（默认）  1) VLESS + WS + TLS  2) VMess + WS + TLS"
      local ws_pick=''
      prompt_input ws_pick "    请选择 WS 协议 [回车 = 0]："
      case "${ws_pick:-0}" in
        1) WS_MODE=vless ;;
        2) WS_MODE=vmess ;;
        *) WS_MODE=none ;;
      esac

      if ask_yn "  · 启用 Trojan + WS + TLS（支持过 CDN，四端广泛兼容）？[y/N] " n; then ENABLE_TROJAN=1; else ENABLE_TROJAN=0; fi

      if (( ENABLE_REALITY_SELF )); then
        printf '%s\n' "  · 后量子加密实验项（⚠️ 开启后 Shadowrocket / 标准 Mihomo / 部分 sing-box 暂不兼容，仅推荐纯 Xray/v2rayN/v2rayNG）："
        printf '%s\n' "      0) 关闭（默认，四端 100% 兼容）"
        printf '%s\n' "      1) VLESS Encryption (ML-KEM-768) 协议层后量子加密（推荐后量子尝鲜，兼容自偷 ECC 证书）"
        printf '%s\n' "      2) ML-DSA-65 后量子签名（要求伪装证书链 >= 3500B；Let's Encrypt ECC 证书过短时会自动回退到 ML-KEM-768）"
        local pq_pick=''
        prompt_input pq_pick "    请选择后量子模式 [回车 = 0]："
        case "${pq_pick:-0}" in
          1) PQ_MODE=vlessenc ;;
          2) PQ_MODE=mldsa65 ;;
          *) PQ_MODE=none ;;
        esac
      else
        PQ_MODE=none
      fi
      ;;
    *)
      ENABLE_REALITY_SELF=1
      ENABLE_HY2=1
      ENABLE_XHTTP=0
      WS_MODE=none
      ENABLE_TROJAN=0
      PQ_MODE=none
      ;;
  esac

  # 若启用了任何普通 TLS 传输（XHTTP / WS / Trojan），询问是否配独立 CDN 子域名
  if (( ENABLE_XHTTP || ENABLE_TROJAN )) || [[ $WS_MODE != none ]]; then
    printf '\n%s\n' "  提示：若打算把 XHTTP/WS/Trojan 套上 Cloudflare CDN（小黄云）做 IP 被墙兜底，建议配一个独立子域名（如 cdn.${DOMAIN#*.}），"
    printf '%s\n' "       避免和主域名直连 REALITY 冲突（签完证书后再去 Cloudflare 点亮小黄云）；直接回车则复用主域名直连。"
    local cdn_in=''
    prompt_input cdn_in "  请输入可选 CDN 子域名 [回车 = ${CDN_DOMAIN:-复用主域名}]："
    if [[ -n $cdn_in ]]; then
      while ! check_domain "$cdn_in"; do
        prompt_input cdn_in "  请重新输入有效的 CDN 子域名（直接回车复用主域名）："
        [[ -z $cdn_in ]] && break
      done
      CDN_DOMAIN="${cdn_in,,}"
    fi
  fi
}

# ---- 交互主流程（仅 INTERACTIVE=1 时由 deploy.sh 调用） ---------------------
prompt_settings() {
  section "步骤 2：交互式部署配置"
  printf '%s\n' "直接回车使用方括号里的默认值；输入有误会要求重输；按 Ctrl+C 可退出。"

  if (( ! FORCE_ASK )) && [[ -s $SETTINGS_FILE && -n $DOMAIN ]]; then
    printf '%s\n' "检测到已保存配置："
    printf '  · 主域名：%s%s | 入口端口：%s | 伪装站：%s\n' \
      "$DOMAIN" "${CDN_DOMAIN:+ (CDN: $CDN_DOMAIN)}" "$XRAY_PORT" "$SITE_MODE"
    printf '  · 协议栈：%s | 拦截 BT：%s | 静态订阅：%s\n' \
      "$(format_protocol_summary)" "$( (( BLOCK_BITTORRENT )) && echo 是 || echo 否 )" "$( (( ENABLE_SUB )) && echo 开 || echo 关 )"
    if ask_yn "直接沿用上次配置？[Y/n] " y; then
      validate_settings
      load_settings
      return 0
    fi
  fi

  printf '\n%s\n' "-- 基础设置 --"
  ask_value DOMAIN "主域名（须已解析到本机，例如 node1.example.com）" check_domain
  ask_value XRAY_PORT "公网入口 TCP 端口（推荐 443）" check_port
  if [[ ${BLOCK_BITTORRENT:-0} == 1 ]]; then
    if ask_yn "是否禁用/拦截 BitTorrent (P2P) 流量（防欧美机房 DMCA 投诉）？[Y/n] " y; then BLOCK_BITTORRENT=1; else BLOCK_BITTORRENT=0; fi
  else
    if ask_yn "是否禁用/拦截 BitTorrent (P2P) 流量（防欧美机房 DMCA 投诉）？[y/N] " n; then BLOCK_BITTORRENT=1; else BLOCK_BITTORRENT=0; fi
  fi

  prompt_protocol_matrix
  prompt_site_settings

  printf '\n%s\n' "-- 订阅与高级选项 --"
  if [[ ${ENABLE_SUB:-0} == 1 ]]; then
    if ask_yn "是否开启高熵随机路径静态聚合订阅（Clash/Base64/sing-box 一键拉取）？[Y/n] " y; then ENABLE_SUB=1; else ENABLE_SUB=0; fi
  else
    if ask_yn "是否开启高熵随机路径静态聚合订阅（Clash/Base64/sing-box 一键拉取）？[y/N] " n; then ENABLE_SUB=1; else ENABLE_SUB=0; fi
  fi

  if ask_yn "是否修改高级设置（内部回环端口、uTLS 指纹、证书 CA、路径等）？[y/N] " n; then
    printf '\n%s\n' "-- 高级设置 --"
    ask_value NGINX_PORT "Nginx 伪装站回环端口（默认 8443）" check_port
    ask_value XRAY_SELF_PORT "Xray 自偷 REALITY 回环端口（默认 10443）" check_port
    if (( ENABLE_HY2 )); then
      ask_value HY2_PORT "Hysteria2 对外 UDP 端口（默认 443）" check_port
    fi
    ask_value XRAY_LISTEN "公网入口监听地址（0.0.0.0 = 所有网卡）" check_listen
    ask_value NGINX_LISTEN "Nginx 伪装站回环监听地址" check_listen
    ask_value ACME_CA "证书签发机构（letsencrypt / zerossl / buypass）" check_ca
    ask_value CERT_KEYLENGTH "ECC 证书密钥长度（推荐 ec-384）" check_keylength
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
  ok "配置已保存到 ${SETTINGS_FILE}（协议：$(format_protocol_summary) | 伪装站：${SITE_MODE}）"
}
