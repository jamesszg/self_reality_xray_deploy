#!/usr/bin/env bash
# verify.sh -- 基于 nodes.json 的全协议健康检查、单 443 Nginx stream 与多 REALITY/Hysteria2/XHTTP/WS/gRPC/Trojan 验证、抗探测校验与客户端导出。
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
# shellcheck source=lib/nodes.sh
source "$HERE/lib/nodes.sh"
# shellcheck source=lib/export.sh
source "$HERE/lib/export.sh"
# shellcheck source=lib/singbox.sh
source "$HERE/lib/singbox.sh"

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
  sync_users_state
  migrate_legacy_to_nodes
  sync_flags_from_nodes
}

free_port_from() {
  local p=$1
  while [[ -n $(ss -Hltn "sport = :$p") ]]; do p=$((p + 1)); done
  echo "$p"
}

tls_text() { { timeout 20 openssl s_client "$@" </dev/null 2>&1 || true; } | LC_ALL=C tr -cd '\11\12\15\40-\176'; }

tls_probe_sni() { tls_text -connect "$1:$XRAY_PORT" -servername "$2" -tls1_3 -alpn h2 >"$3"; }

tls_probe_port() { tls_text -connect "$1:$2" -servername "$3" -tls1_3 -alpn h2 >"$4"; }

served_fingerprint() { awk '/BEGIN CERTIFICATE/,/END CERTIFICATE/' "$1" | openssl x509 -noout -fingerprint -sha256 2>/dev/null || true; }

check_services() {
  section "服务状态"
  local -a units=(nginx cron)
  if nodes_has_xray; then
    units+=(xray)
  fi
  if nodes_has_hy2; then
    units+=(hysteria-server)
  fi
  if nodes_has_singbox; then
    units+=(sing-box)
  fi

  local unit
  for unit in "${units[@]}"; do
    if systemctl is-active --quiet "$unit"; then pass "$unit：运行中"; else fail "$unit：未运行"; fi
    if systemctl is-enabled --quiet "$unit" 2>/dev/null; then pass "$unit：已设为开机自启"; else fail "$unit：未设为开机自启"; fi
  done
}

check_listeners() {
  section "监听端口（单 443 Nginx stream + 回环多协议 + 可选独立端口 / UDP Hysteria2）"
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
  for want in "0.0.0.0:80" "$NGINX_LISTEN:$NGINX_PORT"; do
    if grep -qx -- "$want" <<<"$tcp"; then pass "正在监听 $want"; else fail "$want 上没有监听"; fi
  done

  leaked="$(grep -E ":$NGINX_PORT\$" <<<"$tcp" | grep -vx -- "$NGINX_LISTEN:$NGINX_PORT" || true)"
  if [[ -n $leaked ]]; then fail "伪装站端口 $NGINX_PORT 泄露到非回环地址：$leaked"; else pass "伪装站端口 $NGINX_PORT 仅绑定在 $NGINX_LISTEN"; fi

  if nodes_has_hy2 || nodes_has_standalone_tls_fallback; then
    if grep -qx -- "127.0.0.1:$NGINX_INTERNAL_HTTP_PORT" <<<"$tcp" && [[ $(listener_procs "$NGINX_INTERNAL_HTTP_PORT") == nginx ]]; then
      pass "内部回环伪装端口 127.0.0.1:$NGINX_INTERNAL_HTTP_PORT 由 nginx 提供（供 Hy2 / 独立端口回落共用）"
    else
      fail "内部回环伪装端口 127.0.0.1:$NGINX_INTERNAL_HTTP_PORT 未就绪"
    fi
  fi

  if nodes_has_hy2; then
    if ss -Hlun "sport = :$HY2_PORT" 2>/dev/null | grep -q .; then
      pass "Hysteria2 正在监听公网 UDP $HY2_PORT"
    else
      fail "UDP $HY2_PORT 上没有 Hysteria2 监听"
    fi
  fi

  for p in $(nodes_list_xray_ports); do
    [[ -n $p ]] || continue
    if grep -qx -- "127.0.0.1:$p" <<<"$tcp" && [[ $(listener_procs "$p") == xray ]]; then
      pass "Xray 内部回环 127.0.0.1:$p 正常监听（仅本机可达）"
    else
      fail "Xray 内部回环 127.0.0.1:$p 未由 xray 正常监听"
    fi
  done

  if nodes_has_singbox_shared_443; then
    if grep -qx -- "127.0.0.1:$NGINX_SB_BRIDGE_PORT" <<<"$tcp" && [[ $(listener_procs "$NGINX_SB_BRIDGE_PORT") == nginx ]]; then
      pass "Nginx sing-box PP 剥离桥 127.0.0.1:$NGINX_SB_BRIDGE_PORT 正常监听"
    else
      fail "Nginx sing-box PP 剥离桥 127.0.0.1:$NGINX_SB_BRIDGE_PORT 未就绪"
    fi
  fi
  if nodes_has_singbox_reality_self; then
    if grep -qx -- "$NGINX_LISTEN:$NGINX_NOPP_PORT" <<<"$tcp" && [[ $(listener_procs "$NGINX_NOPP_PORT") == nginx ]]; then
      pass "Nginx sing-box 无 PP 伪装回落端点 $NGINX_LISTEN:$NGINX_NOPP_PORT 正常监听"
    else
      fail "Nginx sing-box 无 PP 伪装回落端点 $NGINX_LISTEN:$NGINX_NOPP_PORT 未就绪"
    fi
  fi

  for p in $(nodes_list_singbox_loopback_ports); do
    [[ -n $p ]] || continue
    if grep -qx -- "127.0.0.1:$p" <<<"$tcp" && [[ $(listener_procs "$p") == sing-box ]]; then
      pass "sing-box 内部回环 127.0.0.1:$p 正常监听（经 443→10499 分流）"
    else
      fail "sing-box 内部回环 127.0.0.1:$p 未由 sing-box 正常监听"
    fi
  done

  for p in $(nodes_list_xray_standalone_ports); do
    [[ -n $p ]] || continue
    if [[ $(listener_procs "$p") == xray ]] \
      && { { [[ $XRAY_LISTEN == 0.0.0.0 || $XRAY_LISTEN == :: ]] && grep -qxE "(\*|0\.0\.0\.0|\[::\]):$p" <<<"$tcp"; } \
           || grep -qx -- "$XRAY_LISTEN:$p" <<<"$tcp"; }; then
      pass "Xray 独立公网端口 TCP $p 正常监听（$XRAY_LISTEN:$p）"
    else
      fail "Xray 独立公网端口 TCP $p 未由 xray 正常监听"
    fi
  done

  for p in $(nodes_list_singbox_standalone_tcp_ports); do
    [[ -n $p ]] || continue
    if [[ $(listener_procs "$p") == sing-box ]] \
      && { { [[ $XRAY_LISTEN == 0.0.0.0 || $XRAY_LISTEN == :: ]] && grep -qxE "(\*|0\.0\.0\.0|\[::\]):$p" <<<"$tcp"; } \
           || grep -qx -- "$XRAY_LISTEN:$p" <<<"$tcp"; }; then
      pass "sing-box 独立公网端口 TCP $p 正常监听（$XRAY_LISTEN:$p）"
    else
      fail "sing-box 独立公网端口 TCP $p 未由 sing-box 正常监听"
    fi
  done

  for p in $(nodes_list_standalone_udp_ports); do
    [[ -n $p ]] || continue
    if ss -Hlun "sport = :$p" 2>/dev/null | grep -q .; then
      pass "sing-box 独立公网端口 UDP $p 正常监听（TUIC v5）"
    else
      fail "sing-box 独立公网端口 UDP $p 上没有监听"
    fi
  done
}

check_site() {
  section "伪装站全链路检查（模式：$SITE_MODE）"
  local out code ver
  if out="$(curl -sS --max-time 20 --resolve "$DOMAIN:$XRAY_PORT:127.0.0.1" -o "$WORK_DIR/index.html" \
    -w '%{http_code} %{http_version}' "https://$DOMAIN:$XRAY_PORT/" 2>"$WORK_DIR/curl.err")"; then
    code="${out%% *}" ver="${out#* }"
    pass "经 TCP $XRAY_PORT 访问 https://$DOMAIN/ → HTTP $code，HTTP/$ver（证书受信任）"
  else
    code='' ver=''
    fail "经 TCP $XRAY_PORT 访问伪装站失败：$(tr '\n' ' ' <"$WORK_DIR/curl.err")"
  fi

  if [[ $SITE_MODE == proxy ]]; then
    if [[ $code == 200 || $code == 301 || $code == 302 ]]; then
      pass "反代伪装站响应正常（HTTP $code，上游：$SITE_PROXY_URL）"
    else
      fail "反代伪装站返回异常状态码：${code:-无}"
    fi
  else
    [[ $code == 200 ]] || fail "期望 HTTP 200，实际是 “${code:-无}”"
  fi
  if [[ $ver == 2 ]]; then pass "已协商 HTTP/2"; else fail "未协商 HTTP/2（实际 “${ver:-无}”）"; fi
  if grep -qi 'Welcome to nginx!' "$WORK_DIR/index.html" 2>/dev/null; then
    fail "正在提供 nginx 默认欢迎页"
  else
    pass "非 nginx 默认欢迎页"
  fi

  if nodes_has_hy2 || nodes_has_standalone_tls_fallback; then
    local hy_mcode
    hy_mcode="$(curl -s -o /dev/null --max-time 15 "http://127.0.0.1:${NGINX_INTERNAL_HTTP_PORT}/" -w '%{http_code}' 2>/dev/null || true)"
    if [[ $hy_mcode == 200 || $hy_mcode == 301 || $hy_mcode == 302 ]]; then
      pass "内部回环伪装端点 127.0.0.1:${NGINX_INTERNAL_HTTP_PORT} 响应正常（HTTP $hy_mcode）"
    else
      fail "内部回环伪装端点 127.0.0.1:${NGINX_INTERNAL_HTTP_PORT} 响应异常（HTTP ${hy_mcode:-无}）"
    fi
  fi

  # 独立公网端口 TCP+TLS 节点浏览器伪装回落校验
  if [[ -s $NODES_FILE ]] && command -v jq >/dev/null 2>&1; then
    local sp_id sp_sni sp_port sp_code
    while IFS=$'\x1f' read -r sp_id sp_sni sp_port; do
      [[ -n $sp_id && -n $sp_port ]] || continue
      [[ -n $sp_sni ]] || sp_sni="$DOMAIN"
      sp_code="$(curl -s -o /dev/null --max-time 15 --resolve "${sp_sni}:${sp_port}:127.0.0.1" \
        -w '%{http_code}' "https://${sp_sni}:${sp_port}/" 2>/dev/null || true)"
      if [[ $sp_code == 200 || $sp_code == 301 || $sp_code == 302 ]]; then
        pass "独立端口节点 [${sp_id}] https://${sp_sni}:${sp_port}/ 伪装回落正常（HTTP ${sp_code}，证书受信任）"
      else
        fail "独立端口节点 [${sp_id}] https://${sp_sni}:${sp_port}/ 伪装回落异常（HTTP ${sp_code:-无}）"
      fi
    done < <(jq -r '.nodes[] | select(.enabled != false and .security == "tls" and .transport == "tcp" and (.proto == "vless" or .proto == "trojan") and (.public_port // 0) > 0 and (((.feature // "none") | test("vlessenc")) | not)) | [.id, (.sni // ""), ((.public_port // 0)|tostring)] | join("\u001f")' "$NODES_FILE" 2>/dev/null || true)
  fi

  if (( ENABLE_SUB )) && [[ -n ${SUB_TOKEN:-} && -f $SUB_WEB_DIR/sub.txt ]]; then
    local sub_code
    sub_code="$(curl -s -o /dev/null --max-time 10 --resolve "$TLS_HOST:$XRAY_PORT:127.0.0.1" \
      -w '%{http_code}' "https://$TLS_HOST:$XRAY_PORT/$SUB_TOKEN/sub.txt" 2>/dev/null || true)"
    if [[ $sub_code == 200 ]]; then
      pass "静态聚合订阅端点可正常访问（HTTP 200）"
    else
      fail "静态订阅端点访问异常（HTTP ${sub_code:-无}）"
    fi
  fi
}

check_certificate() {
  section "本地 TLS 证书与共享权限校验（$CERT_FULLCHAIN）"
  if cert_files_valid; then
    pass "磁盘证书与私钥匹配，SAN 覆盖 $DOMAIN，剩余有效期 $(cert_days_left) 天"
  else
    fail "证书文件校验未通过（$CERT_FULLCHAIN / $CERT_PRIVKEY）"
  fi
  local extra_d san_txt
  san_txt="$(openssl x509 -noout -ext subjectAltName -in "$CERT_FULLCHAIN" 2>/dev/null || true)"
  while IFS= read -r extra_d; do
    [[ -n $extra_d && $extra_d != "$DOMAIN" ]] || continue
    if grep -qiE "(^|[ ,])DNS:${extra_d//./\\.}([,[:space:]]|\$)" <<<"$san_txt"; then
      pass "单套证书 SAN 已同时覆盖附加域名 $extra_d"
    else
      fail "单套证书 SAN 尚未覆盖附加域名 $extra_d"
    fi
  done < <(list_local_cert_domains)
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
    fail "80 端口未拒绝未知 Host（返回 HTTP $evil_code）"
  fi

  install -d -m 755 "$WEBROOT/.well-known" "$WEBROOT/.well-known/acme-challenge"
  challenge="$WEBROOT/.well-known/acme-challenge/srd-verify.$$"
  echo "reality-verify-ok" >"$challenge"
  body="$(curl -s --max-time 10 -H "Host: $DOMAIN" "http://127.0.0.1/.well-known/acme-challenge/$(basename "$challenge")" 2>/dev/null || true)"
  rm -f "$challenge"
  if [[ $body == reality-verify-ok ]]; then pass "ACME 证书验证文件可正常提供"; else fail "证书验证文件未被提供"; fi
}

check_public_tls() {
  section "公网 TCP $XRAY_PORT SNI 分流、多 REALITY 回落与抗探测校验"
  local out="$WORK_DIR/reality-tls.txt" fp
  tls_probe_sni 127.0.0.1 "$DOMAIN" "$out"
  if grep -q 'Protocol *: *TLSv1.3' "$out"; then pass "主域名 ($DOMAIN) TLS 1.3 握手成功"; else fail "主域名没有 TLS 1.3 握手"; fi
  if grep -q 'ALPN protocol: h2' "$out"; then pass "主域名 ALPN 协商为 h2"; else fail "主域名 ALPN 未协商 h2"; fi
  if grep -q 'Verify return code: 0 (ok)' "$out"; then pass "主域名证书链校验通过"; else fail "主域名证书链校验未通过"; fi
  fp="$(served_fingerprint "$out" | sed 's/.*=//')"
  if [[ -n $fp && $fp == "$CERT_FP" ]]; then
    pass "主域名返回证书与磁盘证书完全一致（SHA-256 ${fp:0:23}...）"
  else
    fail "主域名返回证书与磁盘证书不一致"
  fi

  # 抗探测：未知 SNI 与裸连 IP 绝不吐证书
  local wrong_out="$WORK_DIR/wrong-sni.txt" nosni_out="$WORK_DIR/no-sni.txt"
  tls_text -connect "127.0.0.1:$XRAY_PORT" -servername "invalid-probe.example.invalid" -tls1_3 >"$wrong_out"
  if [[ -z $(served_fingerprint "$wrong_out") ]]; then
    pass "抗探测：未知 SNI 已被拒绝握手，未泄露任何证书"
  else
    fail "未知 SNI 仍返回了证书"
  fi

  tls_text -connect "127.0.0.1:$XRAY_PORT" -noservername -tls1_3 >"$nosni_out"
  if [[ -z $(served_fingerprint "$nosni_out") ]]; then
    pass "抗探测：裸连 IP（无 SNI）已被拒绝握手，未泄露任何证书"
  else
    fail "裸连 IP 仍返回了证书"
  fi

  # 外部大站 REALITY / ShadowTLS 回落真证书校验（覆盖单 443 与独立公网端口）
  if [[ -s $NODES_FILE ]] && command -v jq >/dev/null 2>&1; then
    local sni pub_port probe_port s_out s_fp port_note
    while IFS=$'\x1f' read -r sni pub_port; do
      [[ -n $sni ]] || continue
      if (( ${pub_port:-0} > 0 )); then
        probe_port="$pub_port"
        port_note="独立TCP:${pub_port}"
      else
        probe_port="$XRAY_PORT"
        port_note="TCP:${XRAY_PORT}"
      fi
      s_out="$WORK_DIR/steal-$(sni_to_slug "$sni")-${probe_port}.txt"
      tls_probe_port 127.0.0.1 "$probe_port" "$sni" "$s_out"
      s_fp="$(served_fingerprint "$s_out" | sed 's/.*=//')"
      if grep -q 'Protocol *: *TLSv1.3' "$s_out" && grep -q 'Verify return code: 0 (ok)' "$s_out" && [[ -n $s_fp && $s_fp != "$CERT_FP" ]]; then
        pass "外部大站伪装 ($sni @ ${port_note}) 回落正常：TLS 1.3 + 目标真证书（SHA-256 ${s_fp:0:23}...）"
      else
        fail "外部大站伪装 ($sni @ ${port_note}) 回落异常"
      fi
    done < <(jq -r '.nodes[] | select(.enabled != false and (.security == "reality-steal" or .security == "steal")) | [(.sni // ""), ((.public_port // 0)|tostring)] | join("\u001f")' "$NODES_FILE" 2>/dev/null || true)

    # 独立端口 Xray TLS 抗探测校验（rejectUnknownSni 生效，未知 SNI 绝不吐证书）
    local sp_id sp_port sp_wrong
    while IFS=$'\x1f' read -r sp_id sp_port; do
      [[ -n $sp_id && ${sp_port:-0} -gt 0 ]] || continue
      sp_wrong="$WORK_DIR/standalone-wrong-${sp_port}.txt"
      tls_text -connect "127.0.0.1:${sp_port}" -servername "invalid-probe.example.invalid" -tls1_3 >"$sp_wrong"
      if [[ -z $(served_fingerprint "$sp_wrong") ]]; then
        pass "抗探测：独立端口 [${sp_id}] TCP ${sp_port} 未知 SNI 已拒绝握手，未泄露证书"
      else
        fail "独立端口 [${sp_id}] TCP ${sp_port} 对未知 SNI 仍返回了证书"
      fi
    done < <(jq -r '.nodes[] | select(.enabled != false and ((.engine // (if .proto == "hysteria2" then "hy2" elif (.proto == "anytls" or .proto == "tuic" or .proto == "shadowtls") then "sing-box" else "xray" end)) == "xray") and .security == "tls" and (.public_port // 0) > 0) | [.id, ((.public_port // 0)|tostring)] | join("\u001f")' "$NODES_FILE" 2>/dev/null || true)
  fi
}

check_renewal() {
  section "证书续期（acme.sh）"
  local acme="$ACME_HOME/acme.sh" reload
  if crontab -l 2>/dev/null | grep -qE 'acme\.sh.*--cron'; then
    pass "定时任务已存在"
  else
    fail "缺少 acme.sh 的定时任务"
  fi
  reload="$(acme_reload_cmd)"
  if [[ $reload == "$CERT_RELOAD_CMD" ]]; then
    pass "已登记统一续期钩子：$CERT_RELOAD_CMD"
  else
    fail "续期钩子未登记（期望 “$CERT_RELOAD_CMD”，实际 “${reload:-无}”）"
  fi
  if "$acme" --home "$ACME_HOME" --cron >"$WORK_DIR/acme-cron.log" 2>&1; then
    pass "acme.sh --cron 正常退出"
  else
    fail "acme.sh --cron 执行失败"
    tail -n 5 "$WORK_DIR/acme-cron.log" >&2 || true
  fi
}

_run_xray_e2e_cfg() { # _run_xray_e2e_cfg <标签> <配置文件> <socks端口>
  local label=$1 cfg=$2 socks=$3 pid='' code='' exit_ip=''
  rm -f "$WORK_DIR/trace.txt" "$WORK_DIR/client.log"
  "$XRAY_BIN" run -c "$cfg" >"$WORK_DIR/client.log" 2>&1 &
  pid=$!
  if wait_for_listener "$socks" 75; then
    code="$(curl -s --max-time 25 -x "socks5h://127.0.0.1:$socks" -o "$WORK_DIR/trace.txt" -w '%{http_code}' \
      https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
  fi
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  exit_ip="$(awk -F= '/^ip=/ { print $2; exit }' "$WORK_DIR/trace.txt" 2>/dev/null || true)"
  if [[ $code == 200 && -n $exit_ip ]]; then
    pass "[$label] 端到端代理实测成功（出口 IP $exit_ip）"
  else
    fail "[$label] 端到端代理失败（HTTP “${code:-无}”，出口 IP “${exit_ip:-无}”）"
    sed -n '1,12p' "$WORK_DIR/client.log" >&2 || true
  fi
}

_run_hy2_e2e() { # _run_hy2_e2e <u_name> <u_pass>
  local u_name=$1 u_pass=$2
  [[ -x $HY2_BIN ]] || { fail "[Hysteria2] 未找到 $HY2_BIN，无法执行端到端测试"; return 0; }
  [[ -n $u_pass ]] || { fail "[Hysteria2] 默认用户缺少密码，无法执行端到端测试"; return 0; }

  local hy2_srv='127.0.0.1'
  if [[ $XRAY_LISTEN != 0.0.0.0 && $XRAY_LISTEN != :: ]]; then
    hy2_srv="$XRAY_LISTEN"
  fi
  local hy2_host="$hy2_srv"
  [[ $hy2_host == *:* && $hy2_host != \[*\] ]] && hy2_host="[$hy2_host]"

  local socks cfg pid='' code='' exit_ip=''
  rm -f "$WORK_DIR/trace.txt" "$WORK_DIR/hy2-client.log"
  socks="$(free_port_from 18080)"
  cfg="$WORK_DIR/e2e-hy2.yaml"
  cat >"$cfg" <<EOF
server: ${hy2_host}:${HY2_PORT}
auth: "${u_name}:${u_pass}"
tls:
  sni: ${DOMAIN}
socks5:
  listen: 127.0.0.1:${socks}
EOF
  "$HY2_BIN" client -c "$cfg" >"$WORK_DIR/hy2-client.log" 2>&1 &
  pid=$!
  if wait_for_listener "$socks" 75; then
    code="$(curl -s --max-time 25 -x "socks5h://127.0.0.1:$socks" -o "$WORK_DIR/trace.txt" -w '%{http_code}' \
      https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
  fi
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  exit_ip="$(awk -F= '/^ip=/ { print $2; exit }' "$WORK_DIR/trace.txt" 2>/dev/null || true)"
  if [[ $code == 200 && -n $exit_ip ]]; then
    pass "[Hysteria2 UDP:${HY2_PORT}] 端到端代理实测成功（QUIC+TLS+鉴权均通过，出口 IP $exit_ip）"
  else
    fail "[Hysteria2 UDP:${HY2_PORT}] 端到端代理失败（HTTP “${code:-无}”，出口 IP “${exit_ip:-无}”）"
    sed -n '1,12p' "$WORK_DIR/hy2-client.log" >&2 || true
  fi
}

_run_singbox_e2e_cfg() { # _run_singbox_e2e_cfg <标签> <配置文件> <socks端口>
  local label=$1 cfg=$2 socks=$3 pid='' code='' exit_ip=''
  [[ -x $SINGBOX_BIN ]] || { fail "[$label] 未找到 $SINGBOX_BIN，无法执行端到端测试"; return 0; }
  rm -f "$WORK_DIR/trace.txt" "$WORK_DIR/sb-client.log"
  "$SINGBOX_BIN" run -c "$cfg" >"$WORK_DIR/sb-client.log" 2>&1 &
  pid=$!
  if wait_for_listener "$socks" 75; then
    code="$(curl -s --max-time 25 -x "socks5h://127.0.0.1:$socks" -o "$WORK_DIR/trace.txt" -w '%{http_code}' \
      https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
  fi
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  exit_ip="$(awk -F= '/^ip=/ { print $2; exit }' "$WORK_DIR/trace.txt" 2>/dev/null || true)"
  if [[ $code == 200 && -n $exit_ip ]]; then
    pass "[$label] 端到端代理实测成功（出口 IP $exit_ip）"
  else
    fail "[$label] 端到端代理失败（HTTP “${code:-无}”，出口 IP “${exit_ip:-无}”）"
    sed -n '1,12p' "$WORK_DIR/sb-client.log" >&2 || true
  fi
}

check_e2e() {
  section "端到端代理实测（覆盖 nodes.json 中全部已启用节点：Xray / Hysteria2 / sing-box）"
  local address="${PUBLIC_IP:-127.0.0.1}" socks http
  if ! timeout 5 bash -c "exec 3<>/dev/tcp/$address/$XRAY_PORT" 2>/dev/null; then address=127.0.0.1; fi

  local rec _uname u_uuid u_sid u_pass
  rec="$(get_user_record default)"
  IFS=$'\t' read -r _uname u_uuid u_sid u_pass <<<"$rec"
  local pq_enc pq_verify
  pq_enc="$(pq_key_field vless_encryption)"
  pq_verify="$(pq_key_field mldsa65_verify)"

  local id engine proto tr sec feat sni port pub_port eff_port path pbk sid ss_key srv eff_sid label cfg
  while IFS=$'\x1f' read -r id engine proto tr sec feat sni port pub_port path pbk sid ss_key; do
    [[ -n $id ]] || continue
    if [[ $proto == hysteria2 ]]; then
      _run_hy2_e2e "${_uname:-default}" "$u_pass"
      continue
    fi
    if [[ -z $sni ]]; then
      if [[ $tr == tcp || $proto == tuic || $proto == anytls ]]; then sni="$DOMAIN"; else sni="${CDN_DOMAIN:-$DOMAIN}"; fi
    fi
    if (( ${pub_port:-0} > 0 )); then eff_port="$pub_port"; else eff_port="$XRAY_PORT"; fi

    if [[ $engine == sing-box ]]; then
      if [[ $proto == tuic ]]; then
        srv='127.0.0.1'
        [[ $XRAY_LISTEN != 0.0.0.0 && $XRAY_LISTEN != :: ]] && srv="$XRAY_LISTEN"
      elif [[ $proto == anytls ]]; then
        srv='127.0.0.1'
      else
        srv="$address"
        if (( ${pub_port:-0} > 0 )) && ! timeout 3 bash -c "exec 3<>/dev/tcp/$srv/$eff_port" 2>/dev/null; then
          srv='127.0.0.1'
        fi
      fi
      if [[ $sec == reality-self ]]; then
        eff_sid="${u_sid:-$SHORT_ID}"
        [[ -n $pbk ]] || pbk="$PUBLIC_KEY"
      else
        eff_sid="$sid"
      fi
      socks="$(free_port_from 18080)"
      cfg="$WORK_DIR/e2e-sb-${id}.json"
      render_singbox_node_e2e_json "$cfg" "$srv" "$eff_port" "$proto" "$tr" "$sec" "$feat" "$sni" "$path" \
        "$pbk" "$eff_sid" "${u_uuid:-$UUID}" "$u_pass" "$ss_key" "$socks"
      label="${id} [sing-box] ${proto^^}"
      [[ $proto == shadowtls || $sec == reality-steal ]] && label+=":${sni}"
      if [[ $proto == tuic ]]; then
        label+=" [独立UDP:${eff_port}]"
      elif (( ${pub_port:-0} > 0 )); then
        label+=" [独立TCP:${eff_port}]"
      else
        label+=" [共用443→10499]"
      fi
      _run_singbox_e2e_cfg "$label" "$cfg" "$socks"
      continue
    fi

    if [[ $sec == reality-self ]]; then
      srv="$address"
      if (( ${pub_port:-0} > 0 )) && ! timeout 3 bash -c "exec 3<>/dev/tcp/$srv/$eff_port" 2>/dev/null; then
        srv='127.0.0.1'
      fi
      eff_sid="${u_sid:-$SHORT_ID}"
      [[ -n $pbk ]] || pbk="$PUBLIC_KEY"
    elif [[ $sec == reality-steal ]]; then
      srv="$address"
      if (( ${pub_port:-0} > 0 )) && ! timeout 3 bash -c "exec 3<>/dev/tcp/$srv/$eff_port" 2>/dev/null; then
        srv='127.0.0.1'
      fi
      eff_sid="$sid"
    else
      srv='127.0.0.1'
      eff_sid=''
    fi
    socks="$(free_port_from 18080)"
    http="$(free_port_from $((socks + 1)))"
    cfg="$WORK_DIR/e2e-${id}.json"
    render_xray_node_client_json "$cfg" "$srv" "$eff_port" "$proto" "$tr" "$sec" "$feat" "$sni" "$path" \
      "$CLIENT_AUTH_FIELD" "$pbk" "$eff_sid" "${u_uuid:-$UUID}" "$u_pass" "$pq_enc" "$pq_verify" "$socks" "$http"
    label="${id} ${proto^^}+${tr^^}+${sec}"
    [[ $feat != none ]] && label+="(${feat})"
    [[ $sec == reality-steal ]] && label+=":${sni}"
    (( ${pub_port:-0} > 0 )) && label+=" [独立TCP:${eff_port}]"
    _run_xray_e2e_cfg "$label" "$cfg" "$socks"
  done < <(_iter_enabled_nodes_tsv)
}

main() {
  load_credentials
  generate_all_client_exports
  check_services
  check_listeners
  check_site
  check_certificate
  check_http
  check_public_tls
  check_renewal
  detect_client_auth_field
  if (( E2E )); then check_e2e; fi

  print_client_summary default
  if (( SHOW_QR )) && [[ -t 1 ]]; then
    print_qr_codes ip default
  fi

  printf '\n'
  if (( FAILED )); then
    printf '%s\n' "${C_ERR}${FAILED} 项检查未通过 —— 见上方的 [失败] 行${C_RESET}"
    exit 1
  fi
  ok "全部检查通过。"
}

main
