#!/usr/bin/env bash
# srd.sh -- self_reality_xray_deploy 统一日常运维 CLI（部署后自动安装为 /usr/local/bin/srd 与 rd）。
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
# shellcheck source=lib/bootstrap.sh
source "$HERE/lib/bootstrap.sh"
# shellcheck source=lib/sni.sh
source "$HERE/lib/sni.sh"
# shellcheck source=lib/nginx.sh
source "$HERE/lib/nginx.sh"
# shellcheck source=lib/xray.sh
source "$HERE/lib/xray.sh"
# shellcheck source=lib/export.sh
source "$HERE/lib/export.sh"

WORK_DIR="$(mktemp -d /tmp/srd-cli.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

usage() {
  cat <<EOF
${CLI_NAME}（${PROJECT_NAME} 日常运维命令行）

用法：
  ${CLI_NAME} status                        查看服务、端口、BBR、证书剩余天数与多 REALITY 总览
  ${CLI_NAME} show                          立即打印全部 REALITY 节点分享链接（不含服务端私钥）
  ${CLI_NAME} qr [ip|domain|all|<SNI>]      在终端输出扫码二维码（默认主自偷 IP 版）
  ${CLI_NAME} export [all|uri|b64|xray|clash|singbox]
                                            生成并输出指定客户端配置（自动包含全部 REALITY 节点）
  ${CLI_NAME} reality list                  列出自偷主力与全部外部大站 REALITY 节点
  ${CLI_NAME} reality add [--auto|<域名>] [--force]
                                            新增外部大站 REALITY（同走 TCP ${XRAY_PORT}，--auto 自动优选）
  ${CLI_NAME} reality del <域名>            移除指定外部大站 REALITY 并热重载
  ${CLI_NAME} reality test [参数...]        运行 GitHub SNI-TLS-test_forked 测速优选
  ${CLI_NAME} log [xray|nginx] [-f]         查看最近日志（默认 xray 最近 50 条，加 -f 实时跟踪）
  ${CLI_NAME} sni-test [参数...]            运行 GitHub SNI-TLS-test_forked（等同 reality test）
  ${CLI_NAME} optimize [参数...]            运行 GitHub vps_optimize 进行初始化与 BBR 优化
  ${CLI_NAME} verify [--no-e2e]             运行全链路健康、多 REALITY 与抗探测校验
  ${CLI_NAME} deploy [--yes|--ask]          重新运行交互式/幂等部署流程
  ${CLI_NAME} uninstall [--purge] [--yes]   卸载部署内容
  ${CLI_NAME} help                          显示本帮助
EOF
}

require_deployed_creds() {
  [[ -n $DOMAIN ]] || die "尚未配置域名，请先运行 “${CLI_NAME} deploy” 完成部署"
  parse_credentials_file "$CRED_FILE" 1 \
    || die "凭据文件 $CRED_FILE 不存在或格式异常，请先运行 “${CLI_NAME} deploy”"
  [[ -n $UUID && -n $PRIVATE_KEY && -n $PUBLIC_KEY && -n $SHORT_ID ]] || die "凭据字段不完整，请先运行 “${CLI_NAME} deploy”"
}

cmd_status() {
  section "${PROJECT_NAME} 运行状态总览"
  local ip4 ip6 cc qdisc xver days_left exp steal_cnt
  ip4="$(public_ipv4 || true)"
  ip6="$(public_ipv6 || true)"
  cc="$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo unknown)"
  qdisc="$(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo unknown)"
  xver="$(xray_installed_version || true)"
  steal_cnt="$(realities_enabled_count)"

  printf '  主域名（自偷） : %s\n' "${DOMAIN:-（未配置）}"
  printf '  公网 IPv4/IPv6 : %s / %s\n' "${ip4:-无}" "${ip6:-无}"
  printf '  公网入口       : %s:%s（Nginx stream SNI 分流）\n' "$XRAY_LISTEN" "$XRAY_PORT"
  printf '  内部回环       : Xray 自偷 127.0.0.1:%s | Nginx 伪装站 %s:%s\n' "$XRAY_SELF_PORT" "$NGINX_LISTEN" "$NGINX_PORT"
  printf '  外部大站节点   : %s 个\n' "$steal_cnt"
  printf '  Xray 版本      : %s\n' "${xver:-未安装}"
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
  for svc in xray nginx cron chrony; do
    if systemctl list-unit-files "${svc}.service" >/dev/null 2>&1 || systemctl is-active --quiet "$svc" 2>/dev/null; then
      st="$(systemctl is-active "$svc" 2>/dev/null || echo inactive)"
      en="$(systemctl is-enabled "$svc" 2>/dev/null || echo disabled)"
      printf '    %-10s active=%-10s enabled=%s\n' "$svc" "$st" "$en"
    fi
  done

  printf '\n  %s\n' "关键端口监听："
  local p procs
  for p in 80 "$XRAY_PORT" "$NGINX_PORT" "$XRAY_SELF_PORT" $(list_steal_reality_ports); do
    procs="$(listener_procs "$p" | tr '\n' ',' | sed 's/,$//')"
    printf '    TCP %-6s → %s\n' "$p" "${procs:-（未监听）}"
  done

  printf '\n  配置目录       : %s\n' "$STATE_DIR"
  printf '  客户端导出目录 : %s\n' "$EXPORT_DIR"
}

cmd_show() {
  need_root
  require_deployed_creds
  generate_all_client_exports
  print_client_summary
}

cmd_qr() {
  need_root
  require_deployed_creds
  generate_all_client_exports
  print_qr_codes "${1:-ip}"
}

cmd_export() {
  need_root
  require_deployed_creds
  generate_all_client_exports
  local fmt="${1:-all}"
  case $fmt in
    all)
      print_client_summary
      ;;
    uri | links)
      cat "$EXPORT_DIR/links.txt"
      ;;
    b64 | base64)
      cat "$EXPORT_DIR/links.b64"
      ;;
    xray)
      cat "$EXPORT_DIR/xray-client.json"
      ;;
    clash | mihomo)
      cat "$EXPORT_DIR/clash-mihomo.yaml"
      ;;
    singbox | sing-box)
      cat "$EXPORT_DIR/sing-box.json"
      ;;
    *)
      die "未知导出格式：$fmt（可选：all / uri / b64 / xray / clash / singbox）"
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
      printf '  %-8s %-30s %-18s %-26s %-10s %s\n' \
        '自偷主力' "$DOMAIN" "127.0.0.1:$XRAY_SELF_PORT" "$NGINX_LISTEN:$NGINX_PORT (xver=1)" "$SHORT_ID" "${PUBLIC_KEY:0:14}..."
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
          *) [[ -z $target ]] || die "一次只能添加一个域名（多余参数：$1）"; target=$1 ;;
        esac
        shift
      done
      if (( auto )); then
        run_sni_tls_test -n 10 || die "SNI-TLS-test 优选失败"
        [[ -n $LAST_SNI_RECOMMENDED ]] || die "未从测速结果中识别出推荐域名，请手工指定：${CLI_NAME} reality add <域名>"
        target="$LAST_SNI_RECOMMENDED"
        log "自动选用推荐域名：$target"
      fi
      [[ -n $target ]] || die "请指定要添加的外部大站域名，或传入 --auto 自动优选（例如：${CLI_NAME} reality add --auto）"

      ensure_realities_file
      snapshot_before_change reality-add
      if ! add_steal_reality_node "$target" "$force"; then
        die "未能添加外部大站 REALITY（$target）"
      fi
      apply_proxy_stack
      generate_all_client_exports
      print_client_summary
      if [[ -t 1 ]]; then
        printf '\n'
        print_qr_codes "${target,,}"
      fi
      ;;
    del | rm | remove)
      need_root
      require_deployed_creds
      local target="${1:-}"
      target="${target,,}"
      [[ -n $target ]] || die "用法：${CLI_NAME} reality del <外部大站域名>"
      [[ $target != "$DOMAIN" ]] || die "不能删除主自偷 REALITY 节点（$DOMAIN）；如需更换主域名请重新运行 ${CLI_NAME} deploy"
      reality_sni_exists "$target" || die "未找到外部大站 REALITY 节点：$target"

      snapshot_before_change reality-del
      remove_reality_node_record "$target"
      apply_proxy_stack
      generate_all_client_exports
      ok "已移除外部大站 REALITY（$target）并刷新全部客户端配置"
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

cmd_log() {
  local target='xray' follow=0 arg
  for arg in "$@"; do
    case $arg in
      -f | --follow) follow=1 ;;
      xray | nginx) target=$arg ;;
      *) die "未知 log 参数：$arg（用法：${CLI_NAME} log [xray|nginx] [-f]）" ;;
    esac
  done
  if [[ $target == nginx ]]; then
    if (( follow )); then
      tail -n 50 -f /var/log/nginx/error.log /var/log/nginx/access.log
    else
      section "Nginx 错误日志（最近 30 条）"
      tail -n 30 /var/log/nginx/error.log 2>/dev/null || true
      section "Nginx 访问日志（最近 30 条）"
      tail -n 30 /var/log/nginx/access.log 2>/dev/null || true
    fi
  else
    if (( follow )); then
      journalctl -u xray -n 50 -f --no-pager
    else
      journalctl -u xray -n 50 --no-pager
    fi
  fi
}

main() {
  local cmd="${1:-help}"
  if (($#)); then shift; fi
  case $cmd in
    status) cmd_status ;;
    show | links) cmd_show ;;
    qr) cmd_qr "$@" ;;
    export) cmd_export "$@" ;;
    reality) cmd_reality "$@" ;;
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
