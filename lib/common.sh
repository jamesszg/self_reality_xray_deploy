#!/usr/bin/env bash
# lib/common.sh -- 各脚本共用的基础辅助函数（被 source，不直接执行）。

if [[ -t 1 ]]; then
  C_OK=$'\033[32m' C_WARN=$'\033[33m' C_ERR=$'\033[31m' C_DIM=$'\033[2m' C_BOLD=$'\033[1m' C_CYAN=$'\033[36m' C_RESET=$'\033[0m'
else
  C_OK='' C_WARN='' C_ERR='' C_DIM='' C_BOLD='' C_CYAN='' C_RESET=''
fi

log()  { printf '%s\n' "${C_DIM}[信息]${C_RESET} $*"; }
ok()   { printf '%s\n' "${C_OK}[完成]${C_RESET} $*"; }
warn() { printf '%s\n' "${C_WARN}[警告]${C_RESET} $*" >&2; }
die()  { printf '%s\n' "${C_ERR}[失败]${C_RESET} $*" >&2; exit 1; }
section() { printf '\n%s\n' "${C_BOLD}${C_CYAN}== $* ==${C_RESET}"; }

# `set -e` 中止脚本前，报告具体出错位置。
trap 'printf "%s\n" "${C_ERR}[失败]${C_RESET} 出错于 ${FUNCNAME[0]:-main}(): ${BASH_SOURCE[0]:-stdin}:${BASH_LINENO[0]:-0}：命令 “${BASH_COMMAND}” 以退出码 $? 结束" >&2' ERR

need_root() { [[ ${EUID} -eq 0 ]] || die "此脚本必须以 root 身份运行"; }

# 执行命令并把输出记入日志文件；失败时展示末尾若干行。
run_logged() { # run_logged <日志文件> <命令...>
  local logfile=$1 rc=''
  shift
  mkdir -p "$(dirname "$logfile")"
  "$@" >"$logfile" 2>&1 || rc=$?
  if [[ -n $rc ]]; then
    printf '%s\n' "${C_ERR}[失败]${C_RESET} 命令 “$*” 以退出码 $rc 结束" >&2
    tail -n 30 "$logfile" >&2
    printf '%s\n' "${C_DIM}        完整输出已保存到 $logfile${C_RESET}" >&2
    return "$rc"
  fi
}

# 与 install(1) 语义相同，但目标文件以“临时文件 + 原子改名”的方式替换。
atomic_install() { # atomic_install <权限> <属主>:<属组> <源文件> <目标路径>
  local tmp="$4.tmp.$$"
  install -m "$1" -o "${2%%:*}" -g "${2##*:}" "$3" "$tmp" && mv -f "$tmp" "$4"
}

same_content() { [[ -f $2 ]] && cmp -s "$1" "$2"; }

sed_escape() { printf '%s' "$1" | sed -e 's/[&|\\]/\\&/g'; }

# 按 __NAME__ 占位符渲染模板：render <模板> <输出文件> [名称=值 ...]
render() {
  local tmpl=$1 dest=$2 pair
  shift 2
  local -a exprs=()
  for pair in "$@"; do
    [[ $pair == *=* ]] || die "render：期望 名称=值 形式的参数，收到 “$pair”"
    exprs+=(-e "s|__${pair%%=*}__|$(sed_escape "${pair#*=}")|g")
  done
  sed "${exprs[@]}" "$tmpl" >"$dest"
}

# 安全解析凭据文件（白名单逐行解析，绝不使用 source 执行文件，防止命令注入）。
# 调用后填充全局变量：UUID、PRIVATE_KEY、PUBLIC_KEY、SHORT_ID。
# 若文件包含任意非法/可疑非注释行，返回 1。
parse_credentials_file() { # parse_credentials_file <文件路径> [strict=0|1]
  local file=$1 strict=${2:-0} line key val
  UUID='' PRIVATE_KEY='' PUBLIC_KEY='' SHORT_ID=''
  [[ -r $file ]] || return 1

  while IFS= read -r line || [[ -n $line ]]; do
    line="${line%$'\r'}"
    [[ -z $line || $line =~ ^[[:space:]]*# ]] && continue
    if [[ $line != *=* ]]; then
      (( strict )) && return 1
      continue
    fi
    key="${line%%=*}"
    val="${line#*=}"
    case $key in
      UUID | PRIVATE_KEY | PUBLIC_KEY | SHORT_ID)
        if [[ ! $val =~ ^[A-Za-z0-9_-]+$ ]]; then
          (( strict )) && return 1
          continue
        fi
        printf -v "$key" '%s' "$val"
        ;;
      *)
        (( strict )) && return 1
        ;;
    esac
  done <"$file"
  return 0
}

# 当前监听 TCP 端口 $1 的进程名（每行一个；端口空闲时输出为空）。
listener_procs() {
  { ss -Hltnp "sport = :$1" 2>/dev/null || true; } |
    grep -oE 'users:\(\("[^"]+"' | cut -d'"' -f2 | sort -u || true
}

# 等待 TCP 端口 $1 出现监听（约 10 秒内轮询）。
wait_for_listener() { # wait_for_listener <端口> [轮询次数]
  local i
  for ((i = 0; i < ${2:-50}; i++)); do
    [[ -n $(ss -Hltn "sport = :$1") ]] && return 0
    sleep 0.2
  done
  return 1
}

# 目录树的内容哈希，与修改时间和权限无关。
dir_fingerprint() {
  (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum) | sha256sum | awk '{print $1}'
}

# 本机公网 IPv4 地址；无法确定时输出为空。
public_ipv4() {
  local url ip
  for url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
    ip="$(curl -4 -fsS --connect-timeout 5 --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && { printf '%s\n' "$ip"; return 0; }
  done
  return 0
}

# 本机公网 IPv6 地址（排除链路本地 fe80::）；无公网 IPv6 时输出为空。
public_ipv6() {
  local url ip
  if ! ip -6 addr show scope global 2>/dev/null | grep -q 'inet6 '; then
    return 0
  fi
  for url in https://api6.ipify.org https://ipv6.icanhazip.com; do
    ip="$(curl -6 -fsS --connect-timeout 4 --max-time 8 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    [[ $ip == *:* && $ip != fe80:* ]] && { printf '%s\n' "$ip"; return 0; }
  done
  return 0
}

# 是否具备全局可路由 IPv6 地址
has_global_ipv6() {
  ip -6 addr show scope global 2>/dev/null | grep -q 'inet6 '
}

# 查询域名的公网 DNS A / AAAA 记录（优先走 DoH 绕过云机 /etc/hosts 内网映射，失败回退 getent 并过滤 ::ffff:）
public_dns_records() { # public_dns_records <域名> <A|AAAA>
  local domain=$1 rtype=$2 type_num json out=''
  if [[ $rtype == AAAA ]]; then type_num=28; else type_num=1; fi

  if command -v jq >/dev/null 2>&1; then
    json="$(curl -fsS --connect-timeout 4 --max-time 8 -H 'Accept: application/dns-json' \
      "https://cloudflare-dns.com/dns-query?name=${domain}&type=${rtype}" 2>/dev/null || true)"
    if [[ -z $json ]] || ! jq -e '.Status == 0' <<<"$json" >/dev/null 2>&1; then
      json="$(curl -fsS --connect-timeout 4 --max-time 8 \
        "https://dns.google/resolve?name=${domain}&type=${rtype}" 2>/dev/null || true)"
    fi
    if [[ -n $json ]] && jq -e '.Status == 0' <<<"$json" >/dev/null 2>&1; then
      jq -r --argjson t "$type_num" '.Answer[]? | select(.type == $t) | .data' <<<"$json" \
        | sort -u | tr '\n' ' '
      return 0
    fi
  fi

  # DoH 不可达时回退 getent，过滤 IPv4 映射的 ::ffff: 地址
  if [[ $rtype == AAAA ]]; then
    out="$(getent ahostsv6 "$domain" 2>/dev/null | awk '$1 !~ /^::ffff:/ && $1 !~ /^fe80:/ && $1 != "::1" {print $1}' | sort -u | tr '\n' ' ' || true)"
  else
    out="$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ' || true)"
  fi
  printf '%s' "$out"
}

# 计算 fullchain PEM 中所有证书的二进制 DER 总字节数（用于校验是否满足 Xray ML-DSA-65 的 >=3500B 要求）
cert_chain_der_bytes() { # cert_chain_der_bytes [cert_file]
  local file="${1:-$CERT_FULLCHAIN}"
  [[ -s $file ]] || { echo 0; return 0; }
  awk '/-----BEGIN CERTIFICATE-----/{in_c=1; next} /-----END CERTIFICATE-----/{in_c=0; next} in_c{gsub(/[ \t\r\n]/, ""); b64+=length($0)} END{printf "%d\n", int(b64 * 3 / 4)}' "$file"
}

# 实时探测远端 SNI 证书链的二进制 DER 总字节数（用于外部大站 ML-DSA-65 的 >=3500B 保护）
remote_cert_chain_der_bytes() { # remote_cert_chain_der_bytes <sni> [port=443]
  local host=$1 port="${2:-443}"
  { timeout 10 openssl s_client -showcerts -connect "${host}:${port}" -servername "$host" </dev/null 2>/dev/null || true; } \
    | awk '/-----BEGIN CERTIFICATE-----/{in_c=1; next} /-----END CERTIFICATE-----/{in_c=0; next} in_c{gsub(/[ \t\r\n]/, ""); b64+=length($0)} END{printf "%d\n", int(b64 * 3 / 4)}'
}

# 已安装证书的到期时间，例如 'Feb 23 17:45:54 2027 GMT'。
cert_expiry() { openssl x509 -noout -enddate -in "$CERT_FULLCHAIN" 2>/dev/null | cut -d= -f2; }

# 证书剩余有效天数（整数；无法读取时输出空）
cert_days_left() {
  [[ -s $CERT_FULLCHAIN ]] || return 0
  local end_str end_ts now_ts
  end_str="$(cert_expiry)"
  [[ -n $end_str ]] || return 0
  end_ts="$(date -d "$end_str" +%s 2>/dev/null || true)"
  now_ts="$(date +%s)"
  [[ -n $end_ts ]] && printf '%s\n' $(( (end_ts - now_ts) / 86400 ))
}

# 已安装的文件是否为 $DOMAIN 的有效证书且剩余有效期充足。
cert_files_valid() {
  local san
  [[ -n $DOMAIN && -s $CERT_FULLCHAIN && -s $CERT_PRIVKEY ]] || return 1
  openssl x509 -checkend "$((CERT_RENEW_WINDOW_DAYS * 86400))" -noout -in "$CERT_FULLCHAIN" >/dev/null 2>&1 || return 1
  san="$(openssl x509 -noout -ext subjectAltName -in "$CERT_FULLCHAIN" 2>/dev/null)" || return 1
  grep -qiE "(^|[ ,])DNS:${DOMAIN//./\\.}([,[:space:]]|\$)" <<<"$san" || return 1
  [[ $(openssl x509 -noout -pubkey -in "$CERT_FULLCHAIN") == "$(openssl pkey -pubout -in "$CERT_PRIVKEY" 2>/dev/null)" ]]
}

# acme.sh 中 $DOMAIN 配置里 <键> 的值（acme.sh 不认识该域名时输出为空）。
acme_domain_conf() { # acme_domain_conf <键名>
  local conf="$ACME_HOME/${DOMAIN}_ecc/${DOMAIN}.conf"
  [[ -r $conf ]] || return 0
  sed -n "s/^$1='\(.*\)'$/\1/p" "$conf" | head -n 1
}

# acme.sh 为 $DOMAIN 记录的续期后重载命令（已解码）。
acme_reload_cmd() {
  local value
  value="$(acme_domain_conf Le_ReloadCmd)"
  if [[ $value == __ACME_BASE64__START_*__ACME_BASE64__END_ ]]; then
    value="$(printf '%s' "${value#__ACME_BASE64__START_}" | sed 's/__ACME_BASE64__END_$//' | base64 -d 2>/dev/null || true)"
  fi
  printf '%s\n' "$value"
}

# 检查已安装的 Xray 版本
xray_installed_version() {
  [[ -x $XRAY_BIN ]] || return 0
  "$XRAY_BIN" version 2>/dev/null | awk 'NR == 1 { print $2 }'
}
