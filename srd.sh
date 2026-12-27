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
# shellcheck source=lib/nodes.sh
source "$HERE/lib/nodes.sh"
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
# shellcheck source=lib/singbox.sh
source "$HERE/lib/singbox.sh"
# shellcheck source=lib/export.sh
source "$HERE/lib/export.sh"
# shellcheck source=lib/ops.sh
source "$HERE/lib/ops.sh"

WORK_DIR="$(mktemp -d /tmp/srd-cli.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

usage() {
  cat <<EOF
${CLI_NAME}（${PROJECT_NAME} v${PROJECT_VERSION} 日常运维命令行）

用法：
  ${CLI_NAME} status                              查看服务、端口、BBR、证书天数、节点清单与用户总览
  ${CLI_NAME} node <list|add|del|builder> [...]   添加式节点管理（快捷模板 / 自由搭配协议·传输·安全·特性）
  ${CLI_NAME} show [用户名]                       打印全部启用节点的分享链接与订阅地址（不含私钥）
  ${CLI_NAME} qr [ip|domain|all|<关键词>] [用户]  终端输出扫码二维码（默认主节点）
  ${CLI_NAME} export [all|uri|b64|xray|clash|singbox|<ID>] [用户]
                                                  导出全协议客户端配置
  ${CLI_NAME} user <list|add|del> [用户名]        多用户管理（自动同步 Xray + Hysteria2 + 订阅）
  ${CLI_NAME} reality <list|add|del|test> [...]   管理外部大站 REALITY（同走 TCP ${XRAY_PORT}）
  ${CLI_NAME} proto <list|enable|disable|pq> ...  快捷开关常用协议（hy2/xhttp/ws-vless/ws-vmess/trojan/grpc/pq）
  ${CLI_NAME} site [status|set <模式> [目标]]     查看或热切换伪装站模式（proxy/tool/custom/minimal）
  ${CLI_NAME} sub <on|off|rotate|url> [用户]      开关或轮换高熵路径静态聚合订阅
  ${CLI_NAME} prefix [新前缀|none]                查看、设置或清空全部节点分享链接统一别名头
  ${CLI_NAME} update [self|all|xray|hy2|singbox|geo] [--check] [--yes]
                                                  检查或安全升级脚本工程、核心与 geo 规则库
  ${CLI_NAME} self-update [--check] [--force] [--main] [--no-apply]
                                                  直接从 GitHub 拉取最新版一键脚本并覆盖安装
  ${CLI_NAME} backup [输出文件] [--encrypt]       全量归档备份全部节点、多用户与密钥（可选口令加密）
  ${CLI_NAME} restore <归档> [--force] [--apply]  恢复全量备份用于无缝换机（加 --apply 一键拉起服务）
  ${CLI_NAME} log [xray|nginx|hy2|singbox] [-f]   查看最近 3 天请求/运行日志（-f 实时跟踪）
  ${CLI_NAME} sni-test [参数...]                  在线运行 SNI-TLS-test_forked 优选 REALITY 域名
  ${CLI_NAME} optimize [参数...]                  在线运行 vps_optimize 初始化与 BBR 优化
  ${CLI_NAME} verify [--no-e2e]                   全链路健康、多协议与抗探测校验
  ${CLI_NAME} deploy [--yes|--ask]                重新运行交互式/幂等部署流程
  ${CLI_NAME} uninstall [--purge] [--yes]         卸载部署内容
  ${CLI_NAME} version                             显示当前工程版本
  ${CLI_NAME} help                                显示本帮助
EOF
}

require_deployed_creds() {
  [[ -n $DOMAIN ]] || die "尚未配置域名，请先运行 “${CLI_NAME} deploy” 完成部署"
  parse_credentials_file "$CRED_FILE" 1 \
    || die "凭据文件 $CRED_FILE 不存在或格式异常，请先运行 “${CLI_NAME} deploy”"
  [[ -n $UUID && -n $PRIVATE_KEY && -n $PUBLIC_KEY && -n $SHORT_ID ]] || die "凭据字段不完整，请先运行 “${CLI_NAME} deploy”"
  sync_users_state
  migrate_legacy_to_nodes
  sync_flags_from_nodes
}

_commit_nodes_change() {
  sync_flags_from_nodes
  validate_settings
  save_settings
  load_settings
  ensure_protocol_tokens
  install_cert_reload_hook
  # 若新增了 AnyTLS 等专属本地 TLS 子域名且尚未覆盖在单套 ECC 证书 SAN 中，自动热补签合并
  if ! cert_covers_all_domains; then
    configure_nginx_http
    issue_cert
  fi
  apply_proxy_stack
  save_settings
  apply_hy2_service
  apply_singbox_service
  ensure_firewall
  generate_all_client_exports
}

cmd_status() {
  section "${PROJECT_NAME} 运行状态总览"
  if [[ -n $DOMAIN ]] && command -v jq >/dev/null 2>&1; then
    migrate_legacy_to_nodes
    sync_flags_from_nodes
  fi
  local ip4 ip6 cc qdisc xver hver sver steal_cnt node_cnt u_cnt
  ip4="$(public_ipv4 || true)"
  ip6="$(public_ipv6 || true)"
  cc="$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo unknown)"
  qdisc="$(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo unknown)"
  xver="$(xray_installed_version || true)"
  hver="$(hy2_installed_version || true)"
  sver="$(singbox_installed_version || true)"
  node_cnt="$(nodes_count)"
  steal_cnt="$(nodes_steal_count)"
  u_cnt="$(users_count)"

  printf '  主域名         : %s%s\n' "${DOMAIN:-（未配置）}" "${CDN_DOMAIN:+  |  CDN 子域名: $CDN_DOMAIN}"
  printf '  公网 IPv4/IPv6 : %s / %s\n' "${ip4:-无}" "${ip6:-无}"
  printf '  已启用节点数   : %s 个（外部大站 REALITY/ShadowTLS: %s 个）\n' "$node_cnt" "$steal_cnt"
  printf '  协议栈摘要     : %s\n' "$(format_protocol_summary)"
  printf '  伪装站模式     : %s%s\n' "$SITE_MODE" "$( [[ $SITE_MODE == proxy ]] && echo " → $SITE_PROXY_URL" || true )"
  printf '  多用户 / 订阅  : %s 位用户 | 静态订阅：%s%s\n' "$u_cnt" "$( (( ENABLE_SUB )) && echo "开启" || echo "关闭" )" "${NODE_NAME_PREFIX:+ | 别名头: $NODE_NAME_PREFIX}"
  printf '  核心版本       : Xray %s | Hysteria2 %s | sing-box %s\n' "${xver:-未装}" "${hver:-未装}" "${sver:-未装}"
  printf '  拥塞控制/队列  : %s / %s\n' "$cc" "$qdisc"

  if [[ -n $DOMAIN && -s $CERT_FULLCHAIN ]]; then
    local exp days_left
    exp="$(cert_expiry)"
    days_left="$(cert_days_left)"
    printf '  TLS 证书       : 有效至 %s（剩余 %s 天）\n' "$exp" "${days_left:-?}"
  else
    printf '  TLS 证书       : 未找到（%s）\n' "$CERT_FULLCHAIN"
  fi

  if (( node_cnt > 0 )); then
    print_nodes_table
  fi

  printf '\n  %s\n' "核心服务状态："
  local svc st en
  for svc in nginx xray hysteria-server sing-box cron chrony; do
    if systemctl list-unit-files "${svc}.service" >/dev/null 2>&1 || systemctl is-active --quiet "$svc" 2>/dev/null; then
      st="$(systemctl is-active "$svc" 2>/dev/null || echo inactive)"
      en="$(systemctl is-enabled "$svc" 2>/dev/null || echo disabled)"
      printf '    %-16s active=%-10s enabled=%s\n' "$svc" "$st" "$en"
    fi
  done

  printf '\n  %s\n' "关键端口监听："
  local p procs has_hy2=0 has_int_http=0 has_sb_bridge=0 has_nopp=0
  if nodes_has_hy2 || (( ENABLE_HY2 )); then has_hy2=1; has_int_http=1; fi
  if nodes_has_standalone_tls_fallback; then has_int_http=1; fi
  if nodes_has_singbox_shared_443; then has_sb_bridge=1; fi
  if nodes_has_singbox_reality_self; then has_nopp=1; fi
  for p in 80 "$XRAY_PORT" "$NGINX_PORT" \
    $( (( has_nopp )) && echo "$NGINX_NOPP_PORT" ) \
    $( (( has_int_http )) && echo "$NGINX_INTERNAL_HTTP_PORT" ) \
    $( (( has_sb_bridge )) && echo "$NGINX_SB_BRIDGE_PORT" ) \
    $(list_expected_xray_ports) \
    $(nodes_list_singbox_loopback_ports); do
    procs="$(listener_procs "$p" | tr '\n' ',' | sed 's/,$//')"
    printf '    TCP %-6s → %s\n' "$p" "${procs:-（未监听）}"
  done
  for p in $(nodes_list_standalone_ports); do
    [[ -n $p ]] || continue
    procs="$(listener_procs "$p" | tr '\n' ',' | sed 's/,$//')"
    printf '    独立TCP %-4s → %s\n' "$p" "${procs:-（未监听）}"
  done
  if (( has_hy2 )); then
    local uprocs
    uprocs="$({ ss -Hlunp "sport = :$HY2_PORT" 2>/dev/null || true; } | grep -oE 'users:\(\("[^"]+"' | cut -d'"' -f2 | sort -u | tr '\n' ',' | sed 's/,$//' || true)"
    printf '    UDP %-6s → %s\n' "$HY2_PORT" "${uprocs:-（未监听）}"
  fi
  for p in $(nodes_list_standalone_udp_ports); do
    [[ -n $p ]] || continue
    local suprocs
    suprocs="$({ ss -Hlunp "sport = :$p" 2>/dev/null || true; } | grep -oE 'users:\(\("[^"]+"' | cut -d'"' -f2 | sort -u | tr '\n' ',' | sed 's/,$//' || true)"
    printf '    独立UDP %-4s → %s\n' "$p" "${suprocs:-（未监听）}"
  done
}

cmd_node() {
  need_root
  require_deployed_creds
  local sub="${1:-list}"
  if (($#)); then shift; fi

  case $sub in
    list | ls)
      print_nodes_table
      printf '\n%s\n' "${C_DIM}添加节点：${CLI_NAME} node add（交互式）或 ${CLI_NAME} node add <协议> <传输> <安全> <特性> [SNI] [--standalone|--port <端口>] | 删除：${CLI_NAME} node del <ID>${C_RESET}"
      ;;
    add)
      if (($# == 0)); then
        INTERACTIVE=1
        snapshot_before_change node-add
        local before_cnt
        before_cnt="$(nodes_count)"
        printf '\n%s\n' "添加方式： 1) 从快捷模板添加  2) 自由搭配新建节点（协议 → 传输 → 安全 → 特性，自动校验兼容性与独立端口适配）"
        local pick=''
        prompt_input pick "请选择 [回车 = 2]："
        case "${pick:-2}" in
          1) prompt_quick_template_node || return 0 ;;
          *) prompt_custom_combo_node || return 0 ;;
        esac
        if (( $(nodes_count) > before_cnt )); then
          _commit_nodes_change
          ok "新节点已热生效并刷新客户端配置与订阅"
          print_nodes_table
        fi
      else
        local -a pos=()
        local want_standalone=0 custom_port='' req_engine='' arg
        while (($#)); do
          arg=$1
          case $arg in
            --standalone) want_standalone=1 ;;
            --port=*) want_standalone=1; custom_port="${arg#--port=}" ;;
            --port)
              shift
              (($#)) || die "--port 需要指定端口号（推荐 2053/2083/2087/2096）"
              want_standalone=1
              custom_port="$1"
              ;;
            --engine=*) req_engine="${arg#--engine=}" ;;
            --engine)
              shift
              (($#)) || die "--engine 需要指定引擎（xray / sing-box / hy2）"
              req_engine="$1"
              ;;
            -*) die "未知参数：$arg（可选：--standalone / --port <端口> / --engine <xray|sing-box>）" ;;
            *) pos+=("$arg") ;;
          esac
          shift
        done
        if ((${#pos[@]} < 4 || ${#pos[@]} > 5)); then
          die "用法：${CLI_NAME} node add  或  ${CLI_NAME} node add <vless|vmess|trojan|hysteria2|anytls|tuic|shadowtls> <tcp|xhttp|ws|grpc|quic> <reality-self|reality-steal|steal|tls> <none|vision|vlessenc|mldsa65|...> [SNI] [--standalone|--port <端口>] [--engine xray|sing-box]"
        fi
        local proto="${pos[0],,}" tr="${pos[1],,}" sec="${pos[2],,}" feat="${pos[3],,}" sni="${pos[4]:-}"
        sni="${sni,,}"
        local engine
        engine="$(infer_node_engine "$proto" "$req_engine")"
        if [[ $proto == hysteria2 ]] && (( want_standalone )); then
          die "Hysteria2 固定监听 UDP ${HY2_PORT}，无需 --standalone / --port 参数"
        fi
        if [[ $sec == reality-steal || $proto == shadowtls ]]; then
          [[ -n $sni ]] || die "${proto}/${sec} 必须提供外部大站 SNI（第 5 个参数）"
          check_domain "$sni" || exit 1
        elif [[ -n $sni ]]; then
          check_domain "$sni" || exit 1
        fi
        local v_rc=0 pub_port=0
        validate_node_combo "$proto" "$tr" "$sec" "$feat" "$sni" "$engine" || v_rc=$?
        if (( v_rc == 1 )); then
          exit 1
        elif [[ $proto == tuic ]]; then
          if [[ -n $custom_port ]]; then
            validate_standalone_udp_port "$custom_port" || exit 1
            pub_port="$custom_port"
          else
            pub_port="$(allocate_standalone_udp_port)"
          fi
        elif (( v_rc == 2 )); then
          if (( want_standalone )); then
            if [[ -n $custom_port ]]; then
              validate_standalone_port "$custom_port" || exit 1
              pub_port="$custom_port"
            else
              pub_port="$(allocate_standalone_port)"
            fi
          elif [[ -t 0 && -t 1 ]] || sh -c ': </dev/tty' 2>/dev/null; then
            _prompt_standalone_adaptation pub_port "$proto" "$tr" "$sec" "$feat" || return 0
          else
            die "架构冲突（${COMBO_ADAPT_REASON}）。如需强制分配独立公网端口（2053/2083/2087/2096），请追加 --standalone 或 --port <端口>。"
          fi
        elif (( want_standalone )); then
          if [[ -n $custom_port ]]; then
            validate_standalone_port "$custom_port" || exit 1
            pub_port="$custom_port"
          else
            pub_port="$(allocate_standalone_port)"
          fi
        fi
        snapshot_before_change "node-add-${proto}-${tr}"
        local new_id
        new_id="$(append_node_record "$proto" "$tr" "$sec" "$feat" "$sni" "$pub_port" "" "" "" "" "$pub_port" "$engine")"
        _commit_nodes_change
        if [[ $proto == tuic ]]; then
          ok "已添加 TUIC v5 (${engine}) 节点 [$new_id]（公网 UDP:${pub_port}）并热生效"
        elif (( pub_port > 0 )); then
          ok "已以独立公网端口模式添加节点 [$new_id]（${engine}: ${proto}+${tr}+${sec}+${feat}，公网 TCP:${pub_port}）并热生效"
        else
          ok "已添加节点 [$new_id]（${engine}: ${proto}+${tr}+${sec}+${feat}）并热生效"
        fi
        print_nodes_table
      fi
      ;;
    builder | edit)
      INTERACTIVE=1
      snapshot_before_change node-builder
      run_interactive_node_builder
      _commit_nodes_change
      ok "节点清单已热更新并刷新客户端配置与订阅"
      print_nodes_table
      ;;
    del | rm | remove)
      local key="${1:-}"
      [[ -n $key ]] || die "用法：${CLI_NAME} node del <节点ID（如 n2）| SNI | Tag>"
      local k_low="${key,,}" mcnt
      mcnt="$(node_match_count "$k_low")"
      (( mcnt > 0 )) || die "未找到匹配 “$key” 的节点（运行 ${CLI_NAME} node list 查看 ID）"
      if (( mcnt > 1 )) && [[ $k_low != n[0-9]* ]]; then
        die "“$key” 同时匹配了 ${mcnt} 个节点，为防误删请使用精确节点 ID（运行 ${CLI_NAME} node list 查看）"
      fi
      local remain
      remain="$(jq -r --arg k "$k_low" '[.nodes[] | select(.enabled != false and ((.id // "") | ascii_downcase) != $k and ((.sni // "") | ascii_downcase) != $k and ((.tag // "") | ascii_downcase) != $k)] | length' "$NODES_FILE")"
      (( remain > 0 )) || die "不能删除最后一个可用节点（至少需保留 1 个节点）"
      snapshot_before_change "node-del-${k_low}"
      remove_node_by_id "$k_low"
      _commit_nodes_change
      ok "已删除节点 “$key” 并热更新服务与订阅"
      print_nodes_table
      ;;
    *)
      die "未知 node 子命令：$sub（可选：list / add / del / builder）"
      ;;
  esac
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
    xray) [[ -f $out_dir/xray-client.json ]] && cat "$out_dir/xray-client.json" || die "当前未启用任何 Xray 节点，无 xray-client.json" ;;
    xhttp)
      local xf
      xf="$(ls "$out_dir"/xray-client-*-xhttp.json 2>/dev/null | head -n 1 || true)"
      [[ -n $xf && -f $xf ]] && cat "$xf" || die "当前未启用 XHTTP 节点"
      ;;
    clash | mihomo) cat "$out_dir/clash-mihomo.yaml" ;;
    singbox | sing-box) cat "$out_dir/sing-box.json" ;;
    n[0-9]*)
      local nf
      nf="$(ls "$out_dir"/xray-client-"${fmt}"-*.json 2>/dev/null | head -n 1 || true)"
      if [[ -n $nf && -f $nf ]]; then
        cat "$nf"
      elif [[ -f $out_dir/xray-client.json && -s $NODES_FILE ]] \
        && jq -e --arg id "$fmt" '.nodes[] | select(.enabled != false and .id == $id and .security == "reality-self" and (.public_port // 0) == 0)' "$NODES_FILE" >/dev/null 2>&1; then
        cat "$out_dir/xray-client.json"
      else
        die "未找到节点 ${fmt} 对应的 Xray 客户端配置"
      fi
      ;;
    *) die "未知导出格式：$fmt（可选：all / uri / b64 / xray / xhttp / clash / singbox / <节点ID如 n2>）" ;;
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
      if [[ -x $XRAY_BIN ]]; then
        nu="$("$XRAY_BIN" uuid)"
      elif [[ -x $SINGBOX_BIN ]]; then
        nu="$("$SINGBOX_BIN" generate uuid)"
      else
        nu="$(cat /proc/sys/kernel/random/uuid)"
      fi
      nsid="$(openssl rand -hex 4)"
      npass="$(gen_random_token 12)"
      snapshot_before_change "user-add-$name"
      add_user_record "$name" "$nu" "$nsid" "$npass"
      apply_proxy_stack
      apply_hy2_service
      apply_singbox_service
      generate_all_client_exports
      ok "已新增用户 “$name” 并同步更新 Xray / Hysteria2 / sing-box 与订阅"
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
      apply_singbox_service
      generate_all_client_exports
      ok "已吊销并删除用户 “$name”，全部引擎与订阅已热更新"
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
      section "已配置的 REALITY 节点（单 443 分流 + 独立公网端口）"
      printf '  %-5s %-8s %-11s %-26s %-16s %-14s %-10s %s\n' 'ID' '类型' '传输' 'SNI' '监听端点' '特性' 'ShortID' 'PublicKey(前缀)'
      local id sec tr sni port pub_port feat sid pbk label listen_disp
      while IFS=$'\x1f' read -r id sec tr sni port pub_port feat sid pbk; do
        [[ -n $id ]] || continue
        if [[ $sec == reality-self ]]; then label='自偷主力'; else label='外部大站'; fi
        if (( ${pub_port:-0} > 0 )); then listen_disp="独立TCP:${pub_port}"; else listen_disp="127.0.0.1:${port}"; fi
        printf '  %-5s %-8s %-11s %-26s %-16s %-14s %-10s %s\n' \
          "$id" "$label" "$tr" "$sni" "$listen_disp" "$feat" "${sid:-$SHORT_ID}" "${pbk:0:14}..."
      done < <(jq -r '.nodes[] | select(.enabled != false and (.security == "reality-self" or .security == "reality-steal")) | [
        (.id // ""), (.security // ""), (.transport // ""), (.sni // ""), ((.port // 0)|tostring), ((.public_port // 0)|tostring), (.feature // "none"), (.short_id // ""), (.public_key // "")
      ] | join("\u001f")' "$NODES_FILE" 2>/dev/null || true)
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

      snapshot_before_change reality-add
      add_steal_reality_node "$target" "$force" || die "未能添加外部大站 REALITY（$target）"
      _commit_nodes_change
      print_client_summary
      if [[ -t 1 ]]; then print_qr_codes "${target,,}"; fi
      ;;
    del | rm | remove)
      need_root
      require_deployed_creds
      local target="${1:-}"
      target="${target,,}"
      [[ -n $target ]] || die "用法：${CLI_NAME} reality del <外部大站域名>"
      [[ $target != "$DOMAIN" ]] || die "不能用本命令删除主自偷节点；请使用 ${CLI_NAME} node del <ID> 或 ${CLI_NAME} proto disable reality-self"
      nodes_has_steal_sni "$target" || die "未找到外部大站 REALITY 节点：$target"
      local remain
      remain="$(jq -r --arg s "$target" '[.nodes[] | select(.enabled != false and ((.security != "reality-steal") or (((.sni // "") | ascii_downcase) != $s)))] | length' "$NODES_FILE")"
      (( remain > 0 )) || die "不能删除最后一个可用节点"
      snapshot_before_change reality-del
      remove_node_by_id "$target"
      remove_reality_node_record "$target" >/dev/null 2>&1 || true
      _commit_nodes_change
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
      print_nodes_table
      printf '\n%s\n' "${C_DIM}快捷开关：${CLI_NAME} proto <enable|disable> <reality-self|hy2|xhttp|ws-vless|ws-vmess|trojan|grpc-vless|grpc-trojan> | 后量子：${CLI_NAME} proto pq <none|mldsa65|vlessenc>${C_RESET}"
      printf '%s\n' "${C_DIM}自由组合任意节点：${CLI_NAME} node add  或  ${CLI_NAME} node builder${C_RESET}"
      ;;
    enable | disable)
      local mod="${1:-}"
      [[ -n $mod ]] || die "用法：${CLI_NAME} proto ${sub} <reality-self|hy2|xhttp|ws-vless|ws-vmess|trojan|grpc-vless|grpc-trojan>"
      snapshot_before_change "proto-${sub}-${mod}"
      local tmp="$NODES_FILE.tmp.$$"
      if [[ $sub == enable ]]; then
        case ${mod,,} in
          reality-self | self)
            nodes_has_reality_self || append_node_record vless tcp reality-self vision "$DOMAIN" "$XRAY_SELF_PORT" >/dev/null ;;
          hy2 | hysteria2)
            nodes_has_hy2 || append_node_record hysteria2 quic tls none "$DOMAIN" "$HY2_PORT" >/dev/null ;;
          xhttp)
            jq -e '.nodes[] | select(.enabled != false and .proto == "vless" and .transport == "xhttp" and .security == "tls")' "$NODES_FILE" >/dev/null 2>&1 \
              || append_node_record vless xhttp tls none "${CDN_DOMAIN:-$DOMAIN}" >/dev/null ;;
          ws-vless | ws)
            jq -e '.nodes[] | select(.enabled != false and .proto == "vless" and .transport == "ws" and .security == "tls")' "$NODES_FILE" >/dev/null 2>&1 \
              || append_node_record vless ws tls none "${CDN_DOMAIN:-$DOMAIN}" >/dev/null ;;
          ws-vmess)
            jq -e '.nodes[] | select(.enabled != false and .proto == "vmess" and .transport == "ws" and .security == "tls")' "$NODES_FILE" >/dev/null 2>&1 \
              || append_node_record vmess ws tls none "${CDN_DOMAIN:-$DOMAIN}" >/dev/null ;;
          trojan)
            jq -e '.nodes[] | select(.enabled != false and .proto == "trojan" and .transport == "ws" and .security == "tls")' "$NODES_FILE" >/dev/null 2>&1 \
              || append_node_record trojan ws tls none "${CDN_DOMAIN:-$DOMAIN}" >/dev/null ;;
          grpc-vless)
            jq -e '.nodes[] | select(.enabled != false and .proto == "vless" and .transport == "grpc" and .security == "tls")' "$NODES_FILE" >/dev/null 2>&1 \
              || append_node_record vless grpc tls none "${CDN_DOMAIN:-$DOMAIN}" >/dev/null ;;
          grpc-trojan)
            jq -e '.nodes[] | select(.enabled != false and .proto == "trojan" and .transport == "grpc" and .security == "tls")' "$NODES_FILE" >/dev/null 2>&1 \
              || append_node_record trojan grpc tls none "${CDN_DOMAIN:-$DOMAIN}" >/dev/null ;;
          *)
            die "未知协议模块：$mod（可选：reality-self / hy2 / xhttp / ws-vless / ws-vmess / trojan / grpc-vless / grpc-trojan）" ;;
        esac
      else
        local filter=''
        case ${mod,,} in
          reality-self | self) filter='.security != "reality-self"' ;;
          hy2 | hysteria2) filter='.proto != "hysteria2"' ;;
          xhttp) filter='(.transport == "xhttp" and .security == "tls") | not' ;;
          ws-vless) filter='(.proto == "vless" and .transport == "ws") | not' ;;
          ws-vmess) filter='(.proto == "vmess" and .transport == "ws") | not' ;;
          ws) filter='((.proto == "vless" or .proto == "vmess") and .transport == "ws") | not' ;;
          trojan) filter='.proto != "trojan"' ;;
          grpc-vless) filter='(.proto == "vless" and .transport == "grpc" and .security == "tls") | not' ;;
          grpc-trojan) filter='(.proto == "trojan" and .transport == "grpc" and .security == "tls") | not' ;;
          *)
            die "未知协议模块：$mod（可选：reality-self / hy2 / xhttp / ws-vless / ws-vmess / trojan / grpc-vless / grpc-trojan）" ;;
        esac
        local remain
        remain="$(jq -r "[.nodes[] | select($filter)] | length" "$NODES_FILE")"
        (( remain > 0 )) || die "关闭 $mod 后将没有任何可用节点，已中止"
        jq ".nodes |= map(select($filter))" "$NODES_FILE" >"$tmp"
        chmod 600 "$tmp"
        mv -f "$tmp" "$NODES_FILE"
      fi
      _commit_nodes_change
      ok "协议模块 $mod 已${sub}，当前节点：$(format_protocol_summary)"
      ;;
    pq)
      local mode="${1:-}"
      check_pq_mode "$mode" || die "用法：${CLI_NAME} proto pq <none|mldsa65|vlessenc>"
      mode="${mode,,}"
      if ! nodes_has_reality_self; then
        die "当前没有自偷 REALITY 节点；请使用 “${CLI_NAME} node add” 直接为任意 VLESS 节点配置后量子特性。"
      fi
      snapshot_before_change "proto-pq-$mode"
      local tmp="$NODES_FILE.tmp.$$"
      jq --arg m "$mode" '
        .nodes |= map(if .security == "reality-self" then
          .feature = (
            if .transport == "tcp" then
              (if $m == "none" then "vision" else ("vision+" + $m) end)
            else
              $m
            end
          )
        else . end)
      ' "$NODES_FILE" >"$tmp"
      chmod 600 "$tmp"
      mv -f "$tmp" "$NODES_FILE"
      _commit_nodes_change
      ok "主自偷 REALITY 后量子模式已切换为：$PQ_MODE（注意：mldsa65/vlessenc 仅推荐纯 Xray/v2rayN/v2rayNG 客户端）"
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

cmd_prefix() {
  need_root
  require_deployed_creds
  if (($# == 0)); then
    printf '当前节点分享链接别名头：%s\n' "${NODE_NAME_PREFIX:-（未设置）}"
    printf '%s\n' "${C_DIM}设置示例：${CLI_NAME} prefix myhk  |  清空：${CLI_NAME} prefix none${C_RESET}"
    return 0
  fi
  local val="$1"
  if [[ ${val,,} == none || $val == - ]]; then
    NODE_NAME_PREFIX=''
  else
    val="${val%-}"
    check_optional_node_prefix "$val" || exit 1
    NODE_NAME_PREFIX="$val"
  fi
  save_settings
  load_settings
  generate_all_client_exports
  if [[ -n $NODE_NAME_PREFIX ]]; then
    ok "已设置节点别名头为 “${NODE_NAME_PREFIX}”（导出名称如 ${NODE_NAME_PREFIX}-Reality-...），全部链接/二维码/订阅已刷新"
  else
    ok "已清空节点别名头，全部链接/二维码/订阅已刷新"
  fi
}

cmd_log() {
  local target='xray' follow=0 arg
  for arg in "$@"; do
    case $arg in
      -f | --follow) follow=1 ;;
      xray | nginx | hy2 | hysteria | singbox | sing-box) target=$arg ;;
      *) die "未知 log 参数：$arg（用法：${CLI_NAME} log [xray|nginx|hy2|singbox] [-f]）" ;;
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
    singbox | sing-box)
      if (( follow )); then journalctl -u sing-box -n 50 -f --no-pager; else journalctl -u sing-box -n 50 --no-pager; fi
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
    node | nodes) cmd_node "$@" ;;
    show | links) cmd_show "$@" ;;
    qr) cmd_qr "$@" ;;
    export) cmd_export "$@" ;;
    user | users) cmd_user "$@" ;;
    reality) cmd_reality "$@" ;;
    proto | protocol) cmd_proto "$@" ;;
    site) cmd_site "$@" ;;
    sub | subscription) cmd_sub "$@" ;;
    prefix | alias) cmd_prefix "$@" ;;
    update | upgrade) cmd_update "$@" ;;
    self-update | selfupdate | upgrade-self) cmd_self_update "$@" ;;
    backup) cmd_backup "$@" ;;
    restore) cmd_restore "$@" ;;
    log | logs) cmd_log "$@" ;;
    sni-test | sni) need_root; run_sni_tls_test "$@" ;;
    optimize | vps-optimize) need_root; run_vps_optimize "$@" ;;
    verify) exec bash "$HERE/verify.sh" "$@" ;;
    deploy | install) exec bash "$HERE/deploy.sh" "$@" ;;
    uninstall | remove) exec bash "$HERE/uninstall.sh" "$@" ;;
    version | -v | --version) printf '%s v%s\n' "$PROJECT_NAME" "$PROJECT_VERSION" ;;
    help | -h | --help) usage ;;
    *) usage >&2; die "未知子命令：$cmd" ;;
  esac
}

main "$@"
