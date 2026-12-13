#!/usr/bin/env bash
# srd.sh -- self_reality_xray_deploy 统一日常运维 CLI（安装为 /usr/local/bin/srd 与 rd）。
set -Eeuo pipefail

SOURCE="${BASH_SOURCE[0]}"
while [[ -L $SOURCE ]]; do
  DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
  SOURCE="$(readlink "$SOURCE")"
  [[ $SOURCE != /* ]] && SOURCE="$DIR/$SOURCE"
done
readonly HERE="$(cd -P "$(dirname "$SOURCE")" && pwd)"

# shellcheck source=config.sh
source "$HERE/config.sh"
# shellcheck source=lib/common.sh
source "$HERE/lib/common.sh"
# shellcheck source=lib/state.sh
source "$HERE/lib/state.sh"
# shellcheck source=lib/site.sh
source "$HERE/lib/site.sh"
# shellcheck source=lib/settings.sh
source "$HERE/lib/settings.sh"
# shellcheck source=lib/bootstrap.sh
source "$HERE/lib/bootstrap.sh"
# shellcheck source=lib/sni.sh
source "$HERE/lib/sni.sh"
# shellcheck source=lib/nginx.sh
source "$HERE/lib/nginx.sh"
# shellcheck source=lib/xray.sh
source "$HERE/lib/xray.sh"
# shellcheck source=lib/hy2.sh
source "$HERE/lib/hy2.sh"
# shellcheck source=lib/export.sh
source "$HERE/lib/export.sh"

WORK_DIR="$(mktemp -d /tmp/srd-cli.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

usage() {
  cat <<EOF
${CLI_NAME}（${PROJECT_NAME} 日常运维命令行）

用法：
  ${CLI_NAME} status                              查看服务、端口、BBR、证书天数、协议栈与用户总览
  ${CLI_NAME} show [用户名]                       打印全部启用协议的分享链接与订阅地址（不含私钥）
  ${CLI_NAME} qr [ip|domain|all|<关键词>] [用户]  终端输出扫码二维码（默认主节点）
  ${CLI_NAME} export [all|uri|b64|xray|clash|singbox] [用户]
                                                  导出全协议客户端配置
  ${CLI_NAME} user <list|add|del> [用户名]        多用户管理（自动同步 Xray + Hysteria2 + 订阅）
  ${CLI_NAME} reality <list|add|del|test> [...]   管理外部大站 REALITY（同走 TCP ${XRAY_PORT}）
  ${CLI_NAME} proto <list|enable|disable|pq> ...  热开关协议模块（hy2/xhttp/ws-vless/ws-vmess/trojan/pq）
  ${CLI_NAME} site [status|set <模式> [目标]]     查看或热切换伪装站模式（proxy/tool/custom/minimal）
  ${CLI_NAME} sub <on|off|rotate|url> [用户]      开关或轮换高熵路径静态聚合订阅
  ${CLI_NAME} log [xray|nginx|hy2] [-f]           查看最近 3 天请求/运行日志（-f 实时跟踪）
  ${CLI_NAME} sni-test [参数...]                  在线运行 SNI-TLS-test_forked 优选 REALITY 域名
  ${CLI_NAME} optimize [参数...]                  在线运行 vps_optimize 初始化与 BBR 优化
  ${CLI_NAME} verify [--no-e2e]                   全链路健康、多协议与抗探测校验
  ${CLI_NAME} deploy [--yes|--ask]                重新运行交互式/幂等部署流程
  ${CLI_NAME} uninstall [--purge] [--yes]         卸载部署内容
  ${CLI_NAME} help                                显示本帮助
EOF
}

require_deployed_creds() {
  [[ -n $DOMAIN ]] || die "尚未配置域名，请先运行 “${CLI_NAME} deploy” 完成部署"
  parse_credentials_file "$CRED_FILE" 1 \
    || die "凭据文件 $CRED_FILE 不存在或格式异常，请先运行 “${CLI_NAME} deploy”"
  [[ -n $UUID && -n $PRIVATE_KEY && -n $PUBLIC_KEY && -n $SHORT_ID ]] || die "凭据字段不完整，请先运行 “${CLI_NAME} deploy”"
  sync_users_state
}

cmd_status() {
  section "${PROJECT_NAME} 运行状态总览"
  local ip4 ip6 cc qdisc xver hver days_left exp steal_cnt u_cnt
  ip4="$(public_ipv4 || true)"
  ip6="$(public_ipv6 || true)"
  cc="$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo unknown)"
  qdisc="$(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo unknown)"
  xver="$(xray_installed_version || true)"
  hver="$(hy2_installed_version || true)"
  steal_cnt="$(realities_enabled_count)"
  u_cnt="$(users_count)"

  printf '  主域名         : %s%s\n' "${DOMAIN:-（未配置）}" "${CDN_DOMAIN:+  |  CDN 子域名: $CDN_DOMAIN}"
  printf '  公网 IPv4/IPv6 : %s / %s\n' "${ip4:-无}" "${ip6:-无}"
  printf '  已启用协议栈   : %s（外部大站 REALITY: %s 个）\n' "$(format_protocol_summary)" "$steal_cnt"
  printf '  伪装站模式     : %s%s\n' "$SITE_MODE" "$( [[ $SITE_MODE == proxy ]] && echo " → $SITE_PROXY_URL" || true )"
  printf '  多用户 / 订阅  : %s 位用户 | 静态订阅：%s\n' "$u_cnt" "$( (( ENABLE_SUB )) && echo "开启" || echo "关闭" )"
  printf '  核心版本       : Xray %s | Hysteria2 %s\n' "${xver:-未装}" "${hver:-未装}"
  printf '  拥塞控制/队列  : %s / %s\n' "$cc" "$qdisc"

  if [[ -n $DOMAIN && -s $CERT_FULLCHAIN ]]; then
    exp="$(cert_expiry)"
    days_left="$(cert_days_left)"
    printf '  TLS 证书       : 有效至 %s（剩余 %s 天）\n' "$exp" "${days_left:-?}"
  else
    printf '  TLS 证书       : 未找到（%s）\n' "$CERT_FULLCHAIN"
  fi

  printf '\n  %s\n' "核心服务状态："
  local svc st en
  for svc in nginx xray hysteria-server cron chrony; do
    if systemctl list-unit-files "${svc}.service" >/dev/null 2>&1 || systemctl is-active --quiet "$svc" 2>/dev/null; then
      st="$(systemctl is-active "$svc" 2>/dev/null || echo inactive)"
      en="$(systemctl is-enabled "$svc" 2>/dev/null || echo disabled)"
      printf '    %-16s active=%-10s enabled=%s\n' "$svc" "$st" "$en"
    fi
  done

  printf '\n  %s\n' "关键端口监听："
  local p procs
  for p in 80 "$XRAY_PORT" "$NGINX_PORT" $( (( ENABLE_HY2 )) && echo "$NGINX_INTERNAL_HTTP_PORT" ) $(list_expected_xray_ports); do
    procs="$(listener_procs "$p" | tr '\n' ',' | sed 's/,$//')"
    printf '    TCP %-6s → %s\n' "$p" "${procs:-（未监听）}"
  done
  if (( ENABLE_HY2 )); then
    local uprocs
    uprocs="$({ ss -Hlunp "sport = :$HY2_PORT" 2>/dev/null || true; } | grep -oE 'users:\(\("[^"]+"' | cut -d'"' -f2 | sort -u | tr '\n' ',' | sed 's/,$//' || true)"
    printf '    UDP %-6s → %s\n' "$HY2_PORT" "${uprocs:-（未监听）}"
  fi
}

cmd_show() {
  need_root
  require_deployed_creds
  local u="${1:-default}"
  user_exists "$u" || die "用户不存在：$u（运行 ${CLI_NAME} user list 查看）"
  generate_all_client_exports
  print_client_summary "$u"
}

cmd_qr() {
  need_root
  require_deployed_creds
  local mode="${1:-ip}" u="${2:-default}"
  user_exists "$u" || die "用户不存在：$u"
  generate_all_client_exports
  print_qr_codes "$mode" "$u"
}

cmd_export() {
  need_root
  require_deployed_creds
  local fmt="${1:-all}" u="${2:-default}" out_dir
  user_exists "$u" || die "用户不存在：$u"
  generate_all_client_exports
  out_dir="$EXPORT_DIR"
  [[ $u != default ]] && out_dir="$EXPORT_DIR/users/$u"
  case $fmt in
    all) print_client_summary "$u" ;;
    uri | links) cat "$out_dir/links.txt" ;;
    b64 | base64) cat "$out_dir/links.b64" ;;
    xray) [[ -f $out_dir/xray-client.json ]] && cat "$out_dir/xray-client.json" || die "当前未启用 REALITY，无 xray-client.json" ;;
    xhttp) [[ -f $out_dir/xray-client-xhttp.json ]] && cat "$out_dir/xray-client-xhttp.json" || die "当前未启用 XHTTP" ;;
    clash | mihomo) cat "$out_dir/clash-mihomo.yaml" ;;
    singbox | sing-box) cat "$out_dir/sing-box.json" ;;
    *) die "未知导出格式：$fmt（可选：all / uri / b64 / xray / xhttp / clash / singbox）" ;;
  esac
}

cmd_user() {
  need_root
  require_deployed_creds
  local sub="${1:-list}"
  if (($#)); then shift; fi
  case $sub in
    list | ls)
      section "已配置用户列表（共 $(users_count) 位）"
      printf '  %-14s %-38s %-10s %s\n' '用户名' 'UUID' 'ShortID' 'Hy2/Trojan 密码(前缀)'
      local n u s p
      while IFS=$'\t' read -r n u s p; do
        printf '  %-14s %-38s %-10s %s\n' "$n" "$u" "$s" "${p:0:8}..."
      done < <(jq -r '.users[] | [.name, .uuid, .short_id, (.password // "")] | @tsv' "$USERS_FILE")
      ;;
    add)
      local name="${1:-}"
      [[ -n $name ]] || die "用法：${CLI_NAME} user add <用户名>（小写字母开头，如 phone / alice）"
      check_name "$name" || exit 1
      if user_exists "$name"; then die "用户 “$name” 已存在"; fi
      local nu nsid npass
      nu="$("$XRAY_BIN" uuid)"
      nsid="$(openssl rand -hex 4)"
      npass="$(gen_random_token 12)"
      snapshot_before_change "user-add-$name"
      add_user_record "$name" "$nu" "$nsid" "$npass"
      apply_proxy_stack
      apply_hy2_service
      generate_all_client_exports
      ok "已新增用户 “$name” 并同步更新全部已启用协议与订阅"
      print_client_summary "$name"
      ;;
    del | rm | remove)
      local name="${1:-}"
      [[ -n $name ]] || die "用法：${CLI_NAME} user del <用户名>"
      [[ $name != default ]] || die "不能删除默认主用户 default"
      user_exists "$name" || die "用户 “$name” 不存在"
      snapshot_before_change "user-del-$name"
      remove_user_record "$name"
      apply_proxy_stack
      apply_hy2_service
      generate_all_client_exports
      ok "已吊销并删除用户 “$name”，全部服务与订阅已热更新"
      ;;
    *)
      die "未知 user 子命令：$sub（可选：list / add / del）"
      ;;
  esac
}

cmd_reality() {
  local sub="${1:-list}"
  if (($#)); then shift; fi
  case $sub in
    list | ls)
      need_root
      require_deployed_creds
      section "已配置的 REALITY 节点（共用公网 TCP $XRAY_PORT）"
      printf '  %-8s %-30s %-18s %-26s %-10s %s\n' '类型' 'SNI' '本地回环' '回落目标' 'ShortID' 'PublicKey(前缀)'
      if (( ENABLE_REALITY_SELF )); then
        printf '  %-8s %-30s %-18s %-26s %-10s %s\n' \
          '自偷主力' "$DOMAIN" "127.0.0.1:$XRAY_SELF_PORT" "$NGINX_LISTEN:$NGINX_PORT (xver=1)" "$SHORT_ID" "${PUBLIC_KEY:0:14}..."
      fi
      if [[ -s $REALITIES_FILE ]]; then
        local sni port target sid pbk
        while IFS=$'\t' read -r sni port target sid pbk; do
          [[ -n $sni ]] || continue
          printf '  %-8s %-30s %-18s %-26s %-10s %s\n' \
            '外部大站' "$sni" "127.0.0.1:$port" "$target (xver=0)" "$sid" "${pbk:0:14}..."
        done < <(jq -r '.nodes[] | select(.enabled != false) | [.sni, (.port|tostring), .target, .short_id, .public_key] | @tsv' "$REALITIES_FILE" 2>/dev/null || true)
      fi
      ;;
    add)
      need_root
      require_deployed_creds
      local auto=0 force=0 target=''
      while (($#)); do
        case $1 in
          --auto) auto=1 ;;
          --force) force=1 ;;
          -*) die "未知参数：$1（用法：${CLI_NAME} reality add [--auto|<域名>] [--force]）" ;;
          *) [[ -z $target ]] || die "一次只能添加一个域名"; target=$1 ;;
        esac
        shift
      done
      if (( auto )); then
        run_sni_tls_test -n 10 || die "SNI-TLS-test 优选失败"
        [[ -n $LAST_SNI_RECOMMENDED ]] || die "未识别出推荐域名，请手工指定：${CLI_NAME} reality add <域名>"
        target="$LAST_SNI_RECOMMENDED"
        log "自动选用推荐域名：$target"
      fi
      [[ -n $target ]] || die "请指定外部大站域名或传 --auto"

      ensure_realities_file
      snapshot_before_change reality-add
      add_steal_reality_node "$target" "$force" || die "未能添加外部大站 REALITY（$target）"
      apply_proxy_stack
      generate_all_client_exports
      print_client_summary
      if [[ -t 1 ]]; then print_qr_codes "${target,,}"; fi
      ;;
    del | rm | remove)
      need_root
      require_deployed_creds
      local target="${1:-}"
      target="${target,,}"
      [[ -n $target ]] || die "用法：${CLI_NAME} reality del <外部大站域名>"
      [[ $target != "$DOMAIN" ]] || die "不能删除主自偷节点；如需停用请用 ${CLI_NAME} proto disable reality-self"
      reality_sni_exists "$target" || die "未找到外部大站 REALITY 节点：$target"
      snapshot_before_change reality-del
      remove_reality_node_record "$target"
      apply_proxy_stack
      generate_all_client_exports
      ok "已移除外部大站 REALITY（$target）并刷新客户端配置与订阅"
      ;;
    test)
      need_root
      run_sni_tls_test "$@"
      ;;
    *)
      die "未知 reality 子命令：$sub（可选：list / add / del / test）"
      ;;
  esac
}

cmd_proto() {
  need_root
  require_deployed_creds
  local sub="${1:-list}"
  if (($#)); then shift; fi
  case $sub in
    list | ls)
      section "协议模块状态"
      printf '  %-18s : %s\n' "reality-self" "$( (( ENABLE_REALITY_SELF )) && echo "开启（TCP $XRAY_PORT → 127.0.0.1:$XRAY_SELF_PORT）" || echo 关闭 )"
      printf '  %-18s : %s\n' "reality-steal" "$(realities_enabled_count) 个外部大站（用 srd reality list 查看）"
      printf '  %-18s : %s\n' "hy2" "$( (( ENABLE_HY2 )) && echo "开启（UDP $HY2_PORT）" || echo 关闭 )"
      printf '  %-18s : %s\n' "xhttp" "$( (( ENABLE_XHTTP )) && echo "开启（路径 $XHTTP_PATH，Host $TLS_HOST）" || echo 关闭 )"
      printf '  %-18s : %s\n' "ws" "$( [[ $WS_MODE != none ]] && echo "开启（${WS_MODE^^}，路径 $WS_PATH，Host $TLS_HOST）" || echo 关闭 )"
      printf '  %-18s : %s\n' "trojan" "$( (( ENABLE_TROJAN )) && echo "开启（WS，路径 $TROJAN_PATH，Host $TLS_HOST）" || echo 关闭 )"
      printf '  %-18s : %s\n' "pq (后量子)" "$PQ_MODE"
      ;;
    enable | disable)
      local mod="${1:-}" val=1
      [[ $sub == disable ]] && val=0
      [[ -n $mod ]] || die "用法：${CLI_NAME} proto ${sub} <reality-self|hy2|xhttp|ws-vless|ws-vmess|trojan>"
      snapshot_before_change "proto-${sub}-${mod}"
      case ${mod,,} in
        reality-self | self) ENABLE_REALITY_SELF=$val ;;
        hy2 | hysteria2) ENABLE_HY2=$val ;;
        xhttp) ENABLE_XHTTP=$val ;;
        ws-vless) [[ $val == 1 ]] && WS_MODE=vless || WS_MODE=none ;;
        ws-vmess) [[ $val == 1 ]] && WS_MODE=vmess || WS_MODE=none ;;
        ws) [[ $val == 1 ]] && WS_MODE=vless || WS_MODE=none ;;
        trojan) ENABLE_TROJAN=$val ;;
        *) die "未知协议模块：$mod（可选：reality-self / hy2 / xhttp / ws-vless / ws-vmess / trojan）" ;;
      esac
      validate_settings
      save_settings
      load_settings
      ensure_protocol_tokens
      install_cert_reload_hook
      apply_proxy_stack
      apply_hy2_service
      generate_all_client_exports
      ok "协议模块 $mod 已${sub}，当前协议栈：$(format_protocol_summary)"
      ;;
    pq)
      local mode="${1:-}"
      check_pq_mode "$mode" || die "用法：${CLI_NAME} proto pq <none|mldsa65|vlessenc>"
      snapshot_before_change "proto-pq-$mode"
      PQ_MODE="${mode,,}"
      save_settings
      load_settings
      ensure_pq_keys
      apply_proxy_stack
      generate_all_client_exports
      ok "后量子模式已切换为：$PQ_MODE（注意：mldsa65/vlessenc 仅推荐纯 Xray/v2rayN/v2rayNG 客户端）"
      ;;
    *)
      die "未知 proto 子命令：$sub（可选：list / enable / disable / pq）"
      ;;
  esac
}

cmd_site() {
  need_root
  require_deployed_creds
  local sub="${1:-status}"
  if (($#)); then shift; fi
  case $sub in
    status)
      section "伪装站状态"
      printf '  当前模式 : %s\n' "$SITE_MODE"
      [[ $SITE_MODE == proxy ]] && printf '  反代目标 : %s（502/503/504 自动降级到本地工具页）\n' "$SITE_PROXY_URL"
      [[ $SITE_MODE == custom ]] && printf '  自定义源 : %s\n' "$SITE_CUSTOM_SRC"
      printf '  本地目录 : %s\n' "$WEBROOT"
      ;;
    set)
      local mode="${1:-}" arg="${2:-}"
      check_site_mode "$mode" || die "用法：${CLI_NAME} site set <proxy|tool|custom|minimal> [URL或路径]"
      snapshot_before_change "site-$mode"
      SITE_MODE="${mode,,}"
      if [[ $SITE_MODE == proxy ]]; then
        [[ -n $arg ]] && SITE_PROXY_URL="$arg"
        check_https_url "$SITE_PROXY_URL" || exit 1
        probe_proxy_upstream "$SITE_PROXY_URL" || true
      elif [[ $SITE_MODE == custom ]]; then
        [[ -n $arg ]] && SITE_CUSTOM_SRC="$arg"
        [[ -n $SITE_CUSTOM_SRC ]] || die "site set custom 需要指定本地目录或 Git URL"
      fi
      save_settings
      load_settings
      install_site
      apply_proxy_stack
      ok "伪装站已热切换为模式：$SITE_MODE"
      ;;
    *)
      die "未知 site 子命令：$sub（可选：status / set）"
      ;;
  esac
}

cmd_sub() {
  need_root
  require_deployed_creds
  local sub="${1:-url}"
  if (($#)); then shift; fi
  case $sub in
    url | show)
      print_subscription_urls "${1:-default}"
      ;;
    on)
      snapshot_before_change sub-on
      ENABLE_SUB=1
      [[ -n ${SUB_TOKEN:-} ]] || SUB_TOKEN="$(gen_random_token 16)"
      save_settings
      load_settings
      apply_proxy_stack
      generate_all_client_exports
      ok "已开启静态聚合订阅"
      print_subscription_urls default
      ;;
    off)
      snapshot_before_change sub-off
      ENABLE_SUB=0
      save_settings
      load_settings
      apply_proxy_stack
      publish_static_subscriptions
      ok "已关闭并清理静态聚合订阅"
      ;;
    rotate)
      snapshot_before_change sub-rotate
      ENABLE_SUB=1
      SUB_TOKEN="$(gen_random_token 16)"
      save_settings
      load_settings
      apply_proxy_stack
      generate_all_client_exports
      ok "已轮换订阅 Token（旧订阅地址立即失效）"
      print_subscription_urls default
      ;;
    *)
      die "未知 sub 子命令：$sub（可选：on / off / rotate / url）"
      ;;
  esac
}

cmd_log() {
  local target='xray' follow=0 arg
  for arg in "$@"; do
    case $arg in
      -f | --follow) follow=1 ;;
      xray | nginx | hy2 | hysteria) target=$arg ;;
      *) die "未知 log 参数：$arg（用法：${CLI_NAME} log [xray|nginx|hy2] [-f]）" ;;
    esac
  done
  case $target in
    nginx)
      if (( follow )); then
        tail -n 50 -f /var/log/nginx/error.log /var/log/nginx/access.log
      else
        section "Nginx 错误日志（最近 30 条）"
        tail -n 30 /var/log/nginx/error.log 2>/dev/null || true
        section "Nginx 访问日志（最近 30 条）"
        tail -n 30 /var/log/nginx/access.log 2>/dev/null || true
      fi
      ;;
    hy2 | hysteria)
      if (( follow )); then journalctl -u hysteria-server -n 50 -f --no-pager; else journalctl -u hysteria-server -n 50 --no-pager; fi
      ;;
    *)
      if (( follow )); then journalctl -u xray -n 50 -f --no-pager; else journalctl -u xray -n 50 --no-pager; fi
      ;;
  esac
}

main() {
  local cmd="${1:-help}"
  if (($#)); then shift; fi
  case $cmd in
    status) cmd_status ;;
    show | links) cmd_show "$@" ;;
    qr) cmd_qr "$@" ;;
    export) cmd_export "$@" ;;
    user | users) cmd_user "$@" ;;
    reality) cmd_reality "$@" ;;
    proto | protocol) cmd_proto "$@" ;;
    site) cmd_site "$@" ;;
    sub | subscription) cmd_sub "$@" ;;
    log | logs) cmd_log "$@" ;;
    sni-test | sni) need_root; run_sni_tls_test "$@" ;;
    optimize | vps-optimize) need_root; run_vps_optimize "$@" ;;
    verify) exec bash "$HERE/verify.sh" "$@" ;;
    deploy | install) exec bash "$HERE/deploy.sh" "$@" ;;
    uninstall | remove) exec bash "$HERE/uninstall.sh" "$@" ;;
    help | -h | --help) usage ;;
    *) usage >&2; die "未知子命令：$cmd" ;;
  esac
}

main "$@"
