#!/usr/bin/env bash
# lib/sni.sh -- 调用 jamesszg/SNI-TLS-test_forked GitHub 单命令流，实现 REALITY TLS 优选与多 REALITY 节点添加。
# 依赖：config.sh, lib/common.sh, lib/state.sh

LAST_SNI_RECOMMENDED=''
LAST_SNI_CANDIDATES=()
PENDING_STEAL_SNIS=()

# 直接执行 GitHub 单命令流：bash -c "$(curl -sSL ...)" [args...]
# 实时展示测速结果，同时提取推荐域名及前 5 个稳定 TLS 1.3 候选域名。
run_sni_tls_test() { # run_sni_tls_test [传递给 sni_tls_test.sh 的参数...]
  LAST_SNI_RECOMMENDED=''
  LAST_SNI_CANDIDATES=()
  local script_src='' out_file="${WORK_DIR:-/tmp}/sni-tls-test.$$.out"

  log "正在从 GitHub 拉取并运行 SNI-TLS-test：$SNI_TLS_TEST_URL"
  script_src="$(curl -fsSL --connect-timeout 15 --max-time 60 "$SNI_TLS_TEST_URL")" \
    || { warn "无法拉取 SNI-TLS-test 脚本，请检查到 raw.githubusercontent.com 的连通性。"; return 1; }
  [[ -n $script_src ]] || { warn "拉取到的 SNI-TLS-test 脚本为空。"; return 1; }

  local rc=0
  if (($# > 0)); then
    if bash -c "$script_src" -- "$@" 2>&1 | tee "$out_file"; then
      rc=0
    else
      rc=${PIPESTATUS[0]}
    fi
  else
    if bash -c "$script_src" 2>&1 | tee "$out_file"; then
      rc=0
    else
      rc=${PIPESTATUS[0]}
    fi
  fi

  if [[ -f $out_file ]]; then
    local clean_out
    clean_out="$(sed -r 's/\x1B\[[0-9;]*[A-Za-z]//g' "$out_file" | tr -d '\r')"
    LAST_SNI_RECOMMENDED="$(sed -nE 's/^Reality 推荐[^:：]*[:：][[:space:]]*([a-zA-Z0-9.-]+).*$/\1/p' <<<"$clean_out" | head -n 1 || true)"
    mapfile -t LAST_SNI_CANDIDATES < <(
      awk '/^[0-9]+[[:space:]]+[a-zA-Z0-9.-]+[[:space:]]+[0-9]+[[:space:]]+ms[[:space:]]+yes/ { print $2 }' <<<"$clean_out" | head -n 5
    )
    rm -f "$out_file"
  fi

  if [[ -n $LAST_SNI_RECOMMENDED ]]; then
    ok "SNI 优选推荐结果：$LAST_SNI_RECOMMENDED"
  fi
  return "$rc"
}

# 校验并把一个外部大站 SNI 写入 nodes.json（依赖已安装的 $XRAY_BIN 生成密钥）
# 返回 0 表示成功添加，1 表示跳过/失败
add_steal_reality_node() { # add_steal_reality_node <sni> [force=0|1] [transport=tcp] [feature=vision]
  local sni="${1,,}" force="${2:-0}" transport="${3:-tcp}" feature="${4:-vision}"
  sni="${sni#https://}"
  sni="${sni#http://}"
  sni="${sni%%/*}"
  sni="${sni%%:*}"

  if [[ ! $sni =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]; then
    warn "“$1”不是有效的域名，跳过添加。"
    return 1
  fi
  if [[ -n $DOMAIN && $sni == "$DOMAIN" ]]; then
    warn "域名 $sni 已用于主自偷 REALITY，无需重复添加为外部大站。"
    return 1
  fi
  if declare -F nodes_has_shared_steal_sni >/dev/null 2>&1 && nodes_has_shared_steal_sni "$sni"; then
    ok "外部大站 REALITY（$sni）已在节点列表中，沿用现有配置"
    return 0
  fi

  local existing_cnt
  if declare -F nodes_steal_count >/dev/null 2>&1; then
    existing_cnt="$(nodes_steal_count)"
  else
    existing_cnt="$(realities_enabled_count)"
  fi
  if (( existing_cnt >= 2 )); then
    warn "抗检测提示：当前已有 ${existing_cnt} 个外部大站 REALITY。同一 IP:443 替过多无关巨头吐证书可能增加被枚举关联的风险，通常建议控制在 1~2 个。"
  fi

  if (( ! force )); then
    log "正在通过 SNI-TLS-test --check 深度校验 $sni（TLS 1.3 / 证书受信 / H2）..."
    if ! run_sni_tls_test --check "$sni"; then
      warn "域名 $sni 未通过 REALITY 目标深度校验（如确需强制添加，可使用 --force）。"
      return 1
    fi
  fi

  local port keyset priv pub sid new_id
  if declare -F allocate_node_port >/dev/null 2>&1; then
    port="$(allocate_node_port reality-steal)"
  else
    port="$(allocate_steal_reality_port)"
  fi
  keyset="$(generate_reality_keyset)"
  IFS=$'\t' read -r priv pub sid <<<"$keyset"
  if declare -F append_node_record >/dev/null 2>&1; then
    new_id="$(append_node_record vless "$transport" reality-steal "$feature" "$sni" "$port" "" "$priv" "$pub" "$sid")"
    ok "已登记外部大站 REALITY [${new_id}]：$sni（回环 127.0.0.1:$port，short_id $sid）"
  else
    add_reality_node_record "$sni" "$port" "$priv" "$pub" "$sid"
    ok "已登记外部大站 REALITY：$sni（回环 127.0.0.1:$port，short_id $sid）"
  fi
  return 0
}

# 部署向导中的可选工作流：运行 SNI-TLS-test 并允许用户直接选 1~2 个优选大站与自偷同走 443
maybe_run_sni_test() {
  PENDING_STEAL_SNIS=()
  case "${RUN_SNI_TEST:-ask}" in
    0 | no | false | skip)
      return 0
      ;;
    1 | yes | true)
      section "可选工作流：REALITY TLS 域名优选（SNI-TLS-test）"
      run_sni_tls_test -n 10 || warn "SNI-TLS-test 执行未完全成功，将继续后续流程。"
      return 0
      ;;
  esac

  if (( ! INTERACTIVE )); then
    return 0
  fi

  section "可选工作流：多 REALITY 外部大站优选（SNI-TLS-test）"
  local cur_cnt
  if declare -F nodes_steal_count >/dev/null 2>&1; then
    cur_cnt="$(nodes_steal_count)"
  else
    cur_cnt="$(realities_enabled_count)"
  fi
  log "单 443 端口支持「自偷 REALITY + 1~2 个外部优选大站 REALITY」共存（Nginx stream 按 SNI 无损分流）。"
  if (( cur_cnt > 0 )); then
    log "当前已配置 ${cur_cnt} 个外部大站 REALITY（可在部署后用 “${CLI_NAME} reality list” 管理）。"
  fi

  if ! ask_yn "是否现在运行 SNI-TLS-test 优选/检测外部 REALITY 目标域名？[y/N] " n; then
    log "已跳过（日后随时可运行 “${CLI_NAME} reality add --auto” 或 “${CLI_NAME} sni-test”）"
    return 0
  fi

  printf '%s\n' "  1) 批量优选低延迟大站（展示最快前 10 个，默认）"
  printf '%s\n' "  2) 深度检测单个指定域名（--check <域名>）"
  local choice='' target='' pick=''
  prompt_input choice "请选择检测方式 [回车 = 1]："
  choice="${choice:-1}"

  case $choice in
    2)
      prompt_input target "请输入要深度检测的域名（如 www.nvidia.com）："
      target="${target// /}"
      if [[ -n $target ]]; then
        if run_sni_tls_test --check "$target"; then
          if ask_yn "是否将 $target 一并添加为外部大站 REALITY 节点（同走 TCP $XRAY_PORT）？[Y/n] " y; then
            PENDING_STEAL_SNIS+=("${target,,}")
          fi
        else
          warn "域名 $target 未通过深度检测，未加入配置。"
        fi
      fi
      ;;
    *)
      if run_sni_tls_test -n 10; then
        if [[ -n $LAST_SNI_RECOMMENDED ]]; then
          printf '\n'
          if ask_yn "是否将优选推荐域名（$LAST_SNI_RECOMMENDED）直接加入本次多 REALITY 配置？[Y/n] " y; then
            PENDING_STEAL_SNIS+=("${LAST_SNI_RECOMMENDED,,}")
          else
            prompt_input pick "如需改为其他域名请输入（多个用空格隔开，直接回车跳过）："
            local item
            for item in $pick; do
              PENDING_STEAL_SNIS+=("${item,,}")
            done
          fi
        fi
      else
        warn "SNI-TLS-test 批量检测未完全成功"
      fi
      ;;
  esac
}
