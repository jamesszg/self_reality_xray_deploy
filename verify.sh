#!/usr/bin/env bash
# verify.sh -- 全链路健康检查、单 443 Nginx stream 与多 REALITY 验证、抗探测校验及客户端导出。
#   bash verify.sh             运行全部检查、导出客户端配置并打印链接与二维码
#   bash verify.sh --no-e2e    跳过端到端代理测试
#   bash verify.sh --no-qr     不打印终端二维码
set -Eeuo pipefail

readonly HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config.sh
source "$HERE/config.sh"
# shellcheck source=lib/common.sh
source "$HERE/lib/common.sh"
# shellcheck source=lib/state.sh
source "$HERE/lib/state.sh"
# shellcheck source=lib/export.sh
source "$HERE/lib/export.sh"

E2E=1
SHOW_QR=1
while (($#)); do
  case $1 in
    --no-e2e) E2E=0 ;;
    --no-qr) SHOW_QR=0 ;;
    --yes | -y | --ask) ;;
    *) die "未知参数：$1（verify.sh 接受 --no-e2e / --no-qr / --yes / --ask）" ;;
  esac
  shift
done

WORK_DIR="$(mktemp -d /tmp/self-reality-verify.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

FAILED=0
PUBLIC_IP="$(public_ipv4)"
NGINX_IP="${NGINX_LISTEN/0.0.0.0/127.0.0.1}"
CERT_FP=''

pass() { ok "$*"; }
fail() { FAILED=$((FAILED + 1)); printf '%s\n' "${C_ERR}[失败]${C_RESET} $*" >&2; }

load_credentials() {
  [[ -n $DOMAIN ]] || die "未配置 DOMAIN —— 请先运行 deploy.sh"
  parse_credentials_file "$CRED_FILE" 1 \
    || die "凭据文件 $CRED_FILE 不存在或包含非法内容 —— 请先运行 deploy.sh"
  [[ -n $UUID && -n $PRIVATE_KEY && -n $PUBLIC_KEY && -n $SHORT_ID ]] \
    || die "凭据文件 $CRED_FILE 字段不完整 —— 请先运行 deploy.sh"
}

free_port_from() {
  local p=$1
  while [[ -n $(ss -Hltn "sport = :$p") ]]; do p=$((p + 1)); done
  echo "$p"
}

tls_text() { { timeout 20 openssl s_client "$@" </dev/null 2>&1 || true; } | LC_ALL=C tr -cd '\11\12\15\40-\176'; }

tls_probe_sni() { # tls_probe_sni <地址> <SNI> <输出文件>
  tls_text -connect "$1:$XRAY_PORT" -servername "$2" -tls1_3 -alpn h2 >"$3"
}

served_fingerprint() { awk '/BEGIN CERTIFICATE/,/END CERTIFICATE/' "$1" | openssl x509 -noout -fingerprint -sha256 2>/dev/null || true; }

check_services() {
  section "服务状态"
  local unit
  for unit in nginx xray cron; do
    if systemctl is-active --quiet "$unit"; then pass "$unit：运行中"; else fail "$unit：未运行"; fi
    if systemctl is-enabled --quiet "$unit" 2>/dev/null; then pass "$unit：已设为开机自启"; else fail "$unit：未设为开机自启"; fi
  done
}

check_listeners() {
  section "监听端口（单 443 Nginx stream + 回环 Xray 多入站）"
  local tcp leaked p
  tcp="$(ss -Hltn | awk '{print $4}')"

  if [[ $XRAY_LISTEN == 0.0.0.0 || $XRAY_LISTEN == :: ]]; then
    if grep -qxE "(\*|0\.0\.0\.0|\[::\]):$XRAY_PORT" <<<"$tcp"; then
      pass "Nginx stream 在所有网卡的 TCP $XRAY_PORT 上接受连接"
    else
      fail "公网 TCP $XRAY_PORT 上没有监听"
    fi
  elif grep -qx -- "$XRAY_LISTEN:$XRAY_PORT" <<<"$tcp"; then
    pass "正在监听 $XRAY_LISTEN:$XRAY_PORT"
  else
    fail "$XRAY_LISTEN:$XRAY_PORT 上没有监听"
  fi

  if [[ $(listener_procs "$XRAY_PORT") == nginx ]]; then
    pass "公网 TCP $XRAY_PORT 由 nginx (stream SNI 分流) 提供"
  else
    fail "公网 TCP $XRAY_PORT 不是由 nginx 提供（实际：$(listener_procs "$XRAY_PORT" | tr '\n' ' ')）"
  fi

  local want
  for want in "0.0.0.0:80" "$NGINX_LISTEN:$NGINX_PORT" "127.0.0.1:$XRAY_SELF_PORT"; do
    if grep -qx -- "$want" <<<"$tcp"; then pass "正在监听 $want"; else fail "$want 上没有监听"; fi
  done

  leaked="$(grep -E ":$NGINX_PORT\$" <<<"$tcp" | grep -vx -- "$NGINX_LISTEN:$NGINX_PORT" || true)"
  if [[ -n $leaked ]]; then fail "伪装站端口 $NGINX_PORT 泄露到非回环地址：$leaked"; else pass "伪装站端口 $NGINX_PORT 仅绑定在 $NGINX_LISTEN"; fi

  leaked="$(grep -E ":$XRAY_SELF_PORT\$" <<<"$tcp" | grep -vx -- "127.0.0.1:$XRAY_SELF_PORT" || true)"
  if [[ -n $leaked ]]; then fail "自偷回环端口 $XRAY_SELF_PORT 泄露到非回环地址：$leaked"; else pass "自偷回环端口 $XRAY_SELF_PORT 仅绑定在 127.0.0.1"; fi

  if [[ $(listener_procs "$NGINX_PORT") == nginx ]]; then pass "TCP $NGINX_PORT 由 nginx 提供"; else fail "TCP $NGINX_PORT 不是由 nginx 提供"; fi
  if [[ $(listener_procs "$XRAY_SELF_PORT") == xray ]]; then pass "回环 TCP $XRAY_SELF_PORT 由 xray 提供"; else fail "回环 TCP $XRAY_SELF_PORT 不是由 xray 提供"; fi

  for p in $(list_steal_reality_ports); do
    if grep -qx -- "127.0.0.1:$p" <<<"$tcp" && [[ $(listener_procs "$p") == xray ]]; then
      pass "外部大站 REALITY 回环 127.0.0.1:$p 由 xray 提供"
    else
      fail "外部大站 REALITY 回环 127.0.0.1:$p 未由 xray 正常监听"
    fi
  done
}

check_site() {
  section "伪装站全链路检查（stream:$XRAY_PORT → Xray:$XRAY_SELF_PORT → Nginx:$NGINX_PORT）"
  local out code ver

  # 1) 通过公网入口 443 真实链路访问伪装站（完整穿过 stream + Xray REALITY 回落 + PROXY protocol + Nginx）
  if out="$(curl -sS --max-time 15 --resolve "$DOMAIN:$XRAY_PORT:127.0.0.1" -o "$WORK_DIR/index.html" \
    -w '%{http_code} %{http_version}' "https://$DOMAIN:$XRAY_PORT/" 2>"$WORK_DIR/curl.err")"; then
    code="${out%% *}" ver="${out#* }"
    pass "经 TCP $XRAY_PORT 全链路访问 https://$DOMAIN/ → HTTP $code，HTTP/$ver（证书受信任）"
  else
    code='' ver=''
    fail "经 TCP $XRAY_PORT 访问伪装站失败：$(tr '\n' ' ' <"$WORK_DIR/curl.err")"
  fi
  [[ $code == 200 ]] || fail "期望 HTTP 200，实际是 “${code:-无}”"
  if [[ $ver == 2 ]]; then pass "已协商 HTTP/2"; else fail "未协商 HTTP/2（实际 “${ver:-无}”）"; fi
  if [[ ! -s $WORK_DIR/index.html ]]; then
    fail "页面内容为空"
  elif grep -qi 'Welcome to nginx!' "$WORK_DIR/index.html"; then
    fail "正在提供 nginx 默认欢迎页"
  else
    pass "伪装站页面内容正常（非 nginx 默认欢迎页）"
  fi

  # 2) 使用 --haproxy-protocol 直连验证回环 8443 PROXY protocol 正常
  if curl --help all 2>/dev/null | grep -q -- '--haproxy-protocol'; then
    if out="$(curl -sS --max-time 10 --haproxy-protocol --resolve "$DOMAIN:$NGINX_PORT:$NGINX_IP" -o /dev/null \
      -w '%{http_code} %{http_version}' "https://$DOMAIN:$NGINX_PORT/" 2>"$WORK_DIR/curl-pp.err")"; then
      pass "直连回环 Nginx ($NGINX_IP:$NGINX_PORT, PROXY protocol) → HTTP ${out%% *}，HTTP/${out#* }"
    else
      fail "直连回环 Nginx PROXY protocol 验证失败：$(tr '\n' ' ' <"$WORK_DIR/curl-pp.err")"
    fi
  fi
}

check_certificate() {
  section "本地 TLS 证书校验（$CERT_FULLCHAIN）"
  if cert_files_valid; then
    pass "磁盘证书与私钥匹配，SAN 覆盖 $DOMAIN，剩余有效期 $(cert_days_left) 天"
  else
    fail "证书文件校验未通过（$CERT_FULLCHAIN / $CERT_PRIVKEY）"
  fi
  openssl x509 -in "$CERT_FULLCHAIN" -noout -subject -issuer -enddate 2>/dev/null | sed 's/^/       /'
  CERT_FP="$(openssl x509 -in "$CERT_FULLCHAIN" -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//')"
}

check_http() {
  section "80 端口（证书验证 + 固定跳转 + 防开放重定向）"
  local reply body challenge expected_redir
  expected_redir="301 https://${DOMAIN}${HTTPS_PORT_SUFFIX}/"
  reply="$(curl -s -o /dev/null --max-time 10 -H "Host: $DOMAIN" -w '%{http_code} %{redirect_url}' http://127.0.0.1/ 2>/dev/null || true)"
  if [[ $reply == "$expected_redir" ]]; then
    pass "http://$DOMAIN/ 正确跳转到 https://${DOMAIN}${HTTPS_PORT_SUFFIX}/"
  else
    fail "期望 “$expected_redir”，实际 “$reply”"
  fi

  local evil_code
  evil_code="$(curl -s -o /dev/null --max-time 5 -H 'Host: evil.example.com' -w '%{http_code}' http://127.0.0.1/test 2>/dev/null || true)"
  if [[ $evil_code == 000 ]]; then
    pass "抗探测：未知 Host 访问 80 端口已直接断开（444，无开放重定向）"
  else
    fail "80 端口未拒绝未知 Host（返回 HTTP $evil_code，存在开放重定向风险）"
  fi

  install -d -m 755 "$WEBROOT/.well-known" "$WEBROOT/.well-known/acme-challenge"
  challenge="$WEBROOT/.well-known/acme-challenge/srd-verify.$$"
  echo "reality-verify-ok" >"$challenge"
  body="$(curl -s --max-time 10 -H "Host: $DOMAIN" "http://127.0.0.1/.well-known/acme-challenge/$(basename "$challenge")" 2>/dev/null || true)"
  rm -f "$challenge"
  if [[ $body == reality-verify-ok ]]; then pass "ACME 证书验证文件可正常提供"; else fail "证书验证文件未被提供（实际 “${body:-无}”）"; fi
}

check_public_tls() {
  section "公网 TCP $XRAY_PORT SNI 分流、多 REALITY 回落与抗探测校验"
  local out="$WORK_DIR/reality-tls.txt" fp
  tls_probe_sni 127.0.0.1 "$DOMAIN" "$out"
  if grep -q 'Protocol *: *TLSv1.3' "$out"; then pass "主自偷 SNI ($DOMAIN) TLS 1.3 握手成功"; else fail "主自偷 SNI 没有 TLS 1.3 握手"; fi
  if grep -q 'ALPN protocol: h2' "$out"; then pass "主自偷 ALPN 协商为 h2"; else fail "主自偷 ALPN 未协商 h2"; fi
  if grep -q 'Verify return code: 0 (ok)' "$out"; then pass "主自偷证书链校验通过"; else fail "主自偷证书链校验未通过：$(grep -m1 'Verify return code' "$out" || echo '握手失败')"; fi
  fp="$(served_fingerprint "$out" | sed 's/.*=//')"
  if [[ -n $fp && $fp == "$CERT_FP" ]]; then
    pass "自偷 REALITY 回落证书与磁盘证书完全一致（SHA-256 ${fp:0:23}...）"
  else
    fail "端口 $XRAY_PORT 返回的自偷证书与磁盘证书不一致"
  fi

  # 抗探测 1：错误 SNI 绝不吐证书
  local wrong_out="$WORK_DIR/wrong-sni.txt" wrong_fp
  tls_text -connect "127.0.0.1:$XRAY_PORT" -servername "invalid-probe.example.invalid" -tls1_3 >"$wrong_out"
  wrong_fp="$(served_fingerprint "$wrong_out")"
  if [[ -z $wrong_fp ]]; then
    pass "抗探测：未知 SNI 已被拒绝握手，未泄露任何证书"
  else
    fail "未知 SNI 仍返回了证书（$wrong_fp），存在 IP↔域名关联暴露风险"
  fi

  # 抗探测 2：裸连 IP（无 SNI）绝不吐证书
  local nosni_out="$WORK_DIR/no-sni.txt" nosni_fp
  tls_text -connect "127.0.0.1:$XRAY_PORT" -noservername -tls1_3 >"$nosni_out"
  nosni_fp="$(served_fingerprint "$nosni_out")"
  if [[ -z $nosni_fp ]]; then
    pass "抗探测：裸连 IP（无 SNI）已被拒绝握手，未泄露任何证书"
  else
    fail "裸连 IP 仍返回了证书（$nosni_fp），存在扫描器关联暴露风险"
  fi

  # 外部大站 REALITY 回落证书实测
  if [[ -s $REALITIES_FILE ]]; then
    local sni s_out s_fp
    while IFS= read -r sni; do
      [[ -n $sni ]] || continue
      s_out="$WORK_DIR/steal-$(sni_to_slug "$sni").txt"
      tls_probe_sni 127.0.0.1 "$sni" "$s_out"
      s_fp="$(served_fingerprint "$s_out" | sed 's/.*=//')"
      if grep -q 'Protocol *: *TLSv1.3' "$s_out" && grep -q 'Verify return code: 0 (ok)' "$s_out" && [[ -n $s_fp && $s_fp != "$CERT_FP" ]]; then
        pass "外部大站 REALITY ($sni) 回落正常：TLS 1.3 + 目标真证书（SHA-256 ${s_fp:0:23}...）"
      else
        fail "外部大站 REALITY ($sni) 回落异常（未收到有效 TLS 1.3 目标证书）"
      fi
    done < <(jq -r '.nodes[] | select(.enabled != false) | .sni' "$REALITIES_FILE" 2>/dev/null || true)
  fi

  if [[ -n $PUBLIC_IP && $PUBLIC_IP != 127.0.0.1 ]]; then
    tls_probe_sni "$PUBLIC_IP" "$DOMAIN" "$WORK_DIR/public-tls.txt"
    if grep -q 'Verify return code: 0 (ok)' "$WORK_DIR/public-tls.txt"; then
      pass "经由公网地址 $PUBLIC_IP:$XRAY_PORT 的同一握手也成功"
    else
      warn "从服务器连自身公网地址 $PUBLIC_IP:$XRAY_PORT 未能完成 TLS 握手（NAT 环回限制时属正常，请从外部测试）"
    fi
  fi
}

check_renewal() {
  section "证书续期（acme.sh）"
  local acme="$ACME_HOME/acme.sh" reload
  if crontab -l 2>/dev/null | grep -qE 'acme\.sh.*--cron'; then
    pass "定时任务已存在：$(crontab -l 2>/dev/null | grep -E 'acme\.sh.*--cron' | head -n 1)"
  else
    fail "缺少 acme.sh 的定时任务"
  fi
  reload="$(acme_reload_cmd)"
  if [[ $reload == "$CERT_RELOAD_CMD" ]]; then
    pass "已登记续期钩子：每次续期后执行「$CERT_RELOAD_CMD」"
  else
    fail "续期钩子未登记到 acme.sh（实际 “${reload:-无}”）"
  fi
  if [[ $(acme_domain_conf Le_RealKeyPath) == "$CERT_PRIVKEY" && $(acme_domain_conf Le_RealFullChainPath) == "$CERT_FULLCHAIN" ]]; then
    pass "续期后的文件会写入 $CERT_DIR_DOMAIN"
  else
    fail "acme.sh 未配置为把续期文件写入 $CERT_DIR_DOMAIN"
  fi
  printf '       密钥类型：%s\n' "$(acme_domain_conf Le_Keylength)"
  printf '       下次续期：%s\n' "$(acme_domain_conf Le_NextRenewTimeStr)"
  if "$acme" --home "$ACME_HOME" --cron >"$WORK_DIR/acme-cron.log" 2>&1; then
    pass "acme.sh --cron 正常退出"
  else
    fail "acme.sh --cron 执行失败；最后几行："
    tail -n 5 "$WORK_DIR/acme-cron.log" >&2 || true
  fi
}

_run_single_e2e() { # _run_single_e2e <标签> <sni> <pbk> <sid>
  local label=$1 sni=$2 pbk=$3 sid=$4
  local address="${PUBLIC_IP:-127.0.0.1}" pid='' code='' socks http cfg="$WORK_DIR/e2e-$(sni_to_slug "$sni").json"
  if ! timeout 5 bash -c "exec 3<>/dev/tcp/$address/$XRAY_PORT" 2>/dev/null; then address=127.0.0.1; fi
  socks="$(free_port_from 18080)"
  http="$(free_port_from $((socks + 1)))"
  render_xray_client_json "$cfg" "$address" "$sni" "$CLIENT_AUTH_FIELD" "$pbk" "$sid" "$socks" "$http"

  "$XRAY_BIN" run -c "$cfg" >"$WORK_DIR/client.log" 2>&1 &
  pid=$!
  if wait_for_listener "$socks" 75; then
    code="$(curl -s --max-time 25 -x "socks5h://127.0.0.1:$socks" -o "$WORK_DIR/trace.txt" -w '%{http_code}' \
      https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
  fi
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true

  local exit_ip
  exit_ip="$(awk -F= '/^ip=/ { print $2; exit }' "$WORK_DIR/trace.txt" 2>/dev/null || true)"
  if [[ $code == 200 && -n $exit_ip ]]; then
    pass "[$label] SNI=$sni 端到端代理成功（出口 IP $exit_ip，字段 “$CLIENT_AUTH_FIELD”）"
  else
    fail "[$label] SNI=$sni 经代理请求失败（HTTP “${code:-无}”，出口 IP “${exit_ip:-无}”）"
    sed -n '1,15p' "$WORK_DIR/client.log" >&2 || true
  fi
}

check_e2e() {
  section "端到端代理测试（覆盖自偷 + 全部外部大站 REALITY）"
  _run_single_e2e "自偷主力" "$DOMAIN" "$PUBLIC_KEY" "$SHORT_ID"

  if [[ -s $REALITIES_FILE ]]; then
    local sni pbk sid
    while IFS=$'\t' read -r sni pbk sid; do
      [[ -n $sni && -n $pbk && -n $sid ]] || continue
      _run_single_e2e "外部大站" "$sni" "$pbk" "$sid"
    done < <(jq -r '.nodes[] | select(.enabled != false) | [.sni, .public_key, .short_id] | @tsv' "$REALITIES_FILE" 2>/dev/null || true)
  fi
}

main() {
  load_credentials
  check_services
  check_listeners
  check_site
  check_certificate
  check_http
  check_public_tls
  check_renewal
  detect_client_auth_field
  if (( E2E )); then check_e2e; fi

  generate_all_client_exports
  print_client_summary
  if (( SHOW_QR )) && [[ -t 1 ]]; then
    printf '\n'
    print_qr_codes ip
  fi

  printf '\n'
  if (( FAILED )); then
    printf '%s\n' "${C_ERR}${FAILED} 项检查未通过 —— 见上方的 [失败] 行${C_RESET}"
    exit 1
  fi
  ok "全部检查通过。"
}

main
