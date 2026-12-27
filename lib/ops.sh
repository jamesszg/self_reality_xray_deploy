#!/usr/bin/env bash
# lib/ops.sh -- 生产运维闭环能力：
#   · srd update  : Xray-core / Hysteria2 / geoip & geosite 规则库安全热升级（含 SHA-256 校验与失败自动回滚）
#   · srd backup  : 整套多节点多用户状态全量归档导出（可选 AES-256-CBC PBKDF2 口令加密）
#   · srd restore : 校验并恢复全量备份到本机或全新 VPS（含防路径穿越、严格凭据/JSON 校验与可选 --apply 一键拉起）
# 依赖：config.sh, lib/common.sh, lib/state.sh, lib/nodes.sh, lib/xray.sh, lib/hy2.sh, lib/export.sh

# ---- 核心与 Geo 规则库安全升级（srd update） --------------------------------

_update_geo_assets() {
  local base="https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download"
  local tmp_dir="$WORK_DIR/geo-update"
  install -d -m 700 "$tmp_dir"
  install -d -m 750 -o root -g "$XRAY_USER" "$XRAY_ASSET_DIR" 2>/dev/null || install -d -m 755 "$XRAY_ASSET_DIR"

  local f expected changed=0
  for f in geoip.dat geosite.dat; do
    log "下载最新规则库：${f} 及 SHA-256 校验文件"
    curl -sSfL --connect-timeout 15 --max-time 180 --retry 2 --retry-delay 2 -o "$tmp_dir/$f" "$base/$f" \
      || { warn "下载 ${f} 失败"; return 1; }
    curl -sSfL --connect-timeout 15 --max-time 60 --retry 2 --retry-delay 2 -o "$tmp_dir/${f}.sha256sum" "$base/${f}.sha256sum" \
      || { warn "下载 ${f}.sha256sum 失败"; return 1; }
    expected="$(awk '{print $1; exit}' "$tmp_dir/${f}.sha256sum" | tr -d ' \r\n')"
    [[ $expected =~ ^[0-9a-fA-F]{64}$ ]] || { warn "${f}.sha256sum 格式无效"; return 1; }
    printf '%s  %s\n' "$expected" "$tmp_dir/$f" | sha256sum -c --strict - >/dev/null \
      || { warn "${f} SHA-256 校验不一致"; return 1; }
    if ! same_content "$tmp_dir/$f" "$XRAY_ASSET_DIR/$f"; then
      atomic_install 644 root:root "$tmp_dir/$f" "$XRAY_ASSET_DIR/$f"
      changed=1
    fi
  done

  if (( changed )); then
    ok "geoip.dat / geosite.dat 规则库已更新并通过 SHA-256 校验"
    return 0
  fi
  ok "geoip.dat / geosite.dat 已是最新，无需替换"
  return 2
}

_restore_prev_xray() {
  local prev_dir=$1
  warn "正在回滚旧版 Xray 二进制与 geo 规则库..."
  if [[ -x $prev_dir/xray ]]; then
    atomic_install 755 root:root "$prev_dir/xray" "$XRAY_BIN"
  fi
  local gf
  for gf in "$prev_dir"/geo*.dat; do
    [[ -f $gf ]] || continue
    atomic_install 644 root:root "$gf" "$XRAY_ASSET_DIR/$(basename "$gf")"
  done
  if systemctl list-unit-files xray.service >/dev/null 2>&1; then
    systemctl restart xray >/dev/null 2>&1 || true
  fi
}

_restore_prev_hy2() {
  local prev_dir=$1
  warn "正在回滚旧版 Hysteria2 二进制..."
  if [[ -x $prev_dir/hysteria ]]; then
    atomic_install 755 root:root "$prev_dir/hysteria" "$HY2_BIN"
  fi
  if systemctl list-unit-files hysteria-server.service >/dev/null 2>&1; then
    systemctl restart hysteria-server >/dev/null 2>&1 || true
  fi
}

_restore_prev_singbox() {
  local prev_dir=$1
  warn "正在回滚旧版 sing-box 二进制..."
  if [[ -x $prev_dir/sing-box ]]; then
    atomic_install 755 root:root "$prev_dir/sing-box" "$SINGBOX_BIN"
  fi
  if systemctl list-unit-files sing-box.service >/dev/null 2>&1; then
    systemctl restart sing-box >/dev/null 2>&1 || true
  fi
}

SELF_TARGET_REF=''
SELF_TARGET_VER=''

_version_is_newer() { # _version_is_newer <have> <want>
  local have="${1#v}" want="${2#v}"
  [[ -n $have && -n $want && $have != "$want" ]] || return 1
  [[ "$(printf '%s\n%s\n' "$have" "$want" | sort -V | tail -n 1)" == "$want" ]]
}

# 解析 GitHub 最新版本标签（releases/latest → tags 最高版本 → raw main/config.sh）
_resolve_self_update_ref() { # _resolve_self_update_ref [explicit_ref]
  local req="${1:-}" ver='' tag='' tags_json=''
  SELF_TARGET_REF=''
  SELF_TARGET_VER=''

  if [[ -n $req ]]; then
    SELF_TARGET_REF="$req"
    ver="$(curl -fsSL --connect-timeout 10 --max-time 25 \
      "https://raw.githubusercontent.com/${SELF_REPO}/${req}/config.sh" 2>/dev/null \
      | sed -nE 's/^readonly PROJECT_VERSION="([^"]+)"$/\1/p' | head -n 1 || true)"
    SELF_TARGET_VER="${ver:-${req#v}}"
    return 0
  fi

  if command -v jq >/dev/null 2>&1; then
    tag="$(curl -fsSL --connect-timeout 8 --max-time 20 -H 'Accept: application/vnd.github+json' \
      "https://api.github.com/repos/${SELF_REPO}/releases/latest" 2>/dev/null \
      | jq -r '.tag_name // empty' 2>/dev/null || true)"
    if [[ -z $tag ]]; then
      tags_json="$(curl -fsSL --connect-timeout 8 --max-time 20 -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/${SELF_REPO}/tags?per_page=30" 2>/dev/null || true)"
      if [[ -n $tags_json ]]; then
        tag="$(jq -r '.[].name // empty' <<<"$tags_json" 2>/dev/null \
          | grep -E '^v[0-9]+\.[0-9]+(\.[0-9]+)?([-.][0-9A-Za-z.]+)?$' \
          | sort -V | tail -n 1 || true)"
      fi
    fi
  fi

  if [[ -n $tag ]]; then
    SELF_TARGET_REF="$tag"
    SELF_TARGET_VER="${tag#v}"
    return 0
  fi

  ver="$(curl -fsSL --connect-timeout 10 --max-time 25 \
    "https://raw.githubusercontent.com/${SELF_REPO}/main/config.sh" 2>/dev/null \
    | sed -nE 's/^readonly PROJECT_VERSION="([^"]+)"$/\1/p' | head -n 1 || true)"
  if [[ -n $ver ]]; then
    SELF_TARGET_REF="main"
    SELF_TARGET_VER="$ver"
    return 0
  fi
  return 1
}

_download_and_verify_self_bundle() { # _download_and_verify_self_bundle <ref> <dest>
  local ref=$1 dest=$2
  local url="https://raw.githubusercontent.com/${SELF_REPO}/${ref}/dist/${BUNDLE_NAME}"
  local tmp="${WORK_DIR:-/tmp}/self-update-bundle.$$.run"

  log "正在从 GitHub 下载安装包（${ref}）：$url"
  if ! curl -fsSL --connect-timeout 15 --max-time 300 --retry 3 --retry-delay 2 -o "$tmp" "$url"; then
    rm -f "$tmp"
    die "从 GitHub 下载安装包失败：$url"
  fi
  local sz
  sz="$(wc -c <"$tmp" 2>/dev/null || echo 0)"
  if (( sz < 50000 )) || ! head -n 1 "$tmp" | grep -qE '^#!.*(bash|sh)$'; then
    rm -f "$tmp"
    die "下载的安装包无效（大小 ${sz} 字节，请确认分支/标签 ${ref} 下存在 dist/${BUNDLE_NAME}）"
  fi
  bash -n "$tmp" || { rm -f "$tmp"; die "下载的安装脚本语法校验失败"; }

  local expected actual
  expected="$(sed -nE "s/^PAYLOAD_SHA256='([0-9a-fA-F]{64})'.*/\1/p" "$tmp" | head -n 1 || true)"
  [[ $expected =~ ^[0-9a-fA-F]{64}$ ]] || { rm -f "$tmp"; die "安装包缺少内置 PAYLOAD_SHA256 校验值"; }
  actual="$(awk 'f && $0 == "__PAYLOAD__" { f=0 } f { print } !f && /^base64 / && index($0, "__PAYLOAD__") > 0 { f=1 }' "$tmp" \
    | base64 -d -i 2>/dev/null | sha256sum | awk '{print $1}' || true)"
  if [[ ${actual,,} != "${expected,,}" ]]; then
    rm -f "$tmp"
    die "安装包载荷 SHA-256 校验不一致（期望 $expected，实际 ${actual:-空}）"
  fi
  ok "安装包语法与内嵌载荷 SHA-256 校验通过（${sz} 字节）"

  install -d -m 755 "$(dirname "$dest")"
  atomic_install 755 root:root "$tmp" "$dest"
  rm -f "$tmp"
}

cmd_self_update() {
  need_root
  local check_only=0 force=0 no_apply=0 ask_mode=0 req_ref='' arg
  while (($#)); do
    arg=$1
    case $arg in
      --check) check_only=1 ;;
      --force | -f) force=1 ;;
      --main) req_ref='main' ;;
      --ref=*) req_ref="${arg#--ref=}" ;;
      --ref)
        shift
        (($#)) || die "--ref 需要指定分支或版本标签（如 main 或 v${PROJECT_VERSION}）"
        req_ref=$1
        ;;
      --no-apply | --extract-only) no_apply=1 ;;
      --ask) ask_mode=1 ;;
      --yes | -y) ;;
      *) die "未知 self-update 参数：$arg（用法：${CLI_NAME} self-update [--check] [--force] [--main|--ref <版本>] [--no-apply] [--ask]）" ;;
    esac
    shift
  done

  if ! _resolve_self_update_ref "$req_ref"; then
    die "无法从 GitHub 查询 ${SELF_REPO} 的版本信息，请检查网络连通性"
  fi

  local want_label="${SELF_TARGET_VER:-$SELF_TARGET_REF}"
  if (( check_only )); then
    section "脚本工程版本检查（${PROJECT_NAME}）"
    printf '  当前安装   : v%s（目录：%s）\n' "$PROJECT_VERSION" "$HERE"
    printf '  GitHub最新 : v%s（源：%s）\n' "$want_label" "$SELF_TARGET_REF"
    if _version_is_newer "$PROJECT_VERSION" "$SELF_TARGET_VER"; then
      ok "发现新版本 v${SELF_TARGET_VER}，可执行 “${CLI_NAME} self-update” 直接从 GitHub 覆盖安装"
    else
      ok "${PROJECT_NAME} 当前已是最新（v${PROJECT_VERSION}）"
    fi
    return 0
  fi

  if (( ! force )) && [[ -z $req_ref ]] && ! _version_is_newer "$PROJECT_VERSION" "$SELF_TARGET_VER"; then
    ok "${PROJECT_NAME} 当前已是最新（v${PROJECT_VERSION}，GitHub：v${want_label}）；如需强制重新拉取覆盖，请加 --force"
    return 0
  fi

  section "从 GitHub 覆盖更新 ${PROJECT_NAME}（v${PROJECT_VERSION} → ${SELF_TARGET_REF}${SELF_TARGET_VER:+ / v$SELF_TARGET_VER}）"
  if [[ -s ${CRED_FILE:-} || -s ${NODES_FILE:-} ]]; then
    snapshot_before_change "self-update-${SELF_TARGET_VER:-custom}"
  fi
  _download_and_verify_self_bundle "$SELF_TARGET_REF" "$SELF_BUNDLE_PATH"

  if (( no_apply )); then
    local awk_prog='f && $0 == "__PAYLOAD__" { f=0 } f { print } !f && /^base64 / && index($0, "__PAYLOAD__") > 0 { f=1 }'
    log "仅覆盖脚本目录 $HERE（不重跑部署，配置与现有服务保持不变）"
    exec bash -c '
      set -eu
      bundle=$1 install_dir=$2 cli_bin=$3 cli_alias=$4 work_dir=$5 awk_prog=$6
      tmp_tgz="$work_dir/self-apply.tgz"
      awk "$awk_prog" "$bundle" | base64 -d -i >"$tmp_tgz"
      mkdir -p "$install_dir"
      tar -xzf "$tmp_tgz" -C "$install_dir" --no-same-owner
      chmod 755 "$install_dir/srd.sh"
      ln -sfn "$install_dir/srd.sh" "$cli_bin"
      ln -sfn "$install_dir/srd.sh" "$cli_alias"
      rm -rf "$work_dir"
      printf "\033[32m[完成]\033[0m 已覆盖更新 %s 与命令 %s（如需按新脚本重部署请运行：srd deploy --yes）\n" "$install_dir" "$cli_bin"
    ' _ "$SELF_BUNDLE_PATH" "$HERE" "$CLI_BIN" "$CLI_ALIAS_BIN" "$WORK_DIR" "$awk_prog"
  fi

  local -a run_args=()
  if (( ask_mode )); then
    run_args=(--ask)
  elif [[ -s $SETTINGS_FILE && -n ${DOMAIN:-} ]]; then
    run_args=(--yes)
  fi

  log "即将覆盖安装到 ${HERE} 并执行幂等升级部署（保留现有域名、节点、多用户与凭据）..."
  [[ -n ${WORK_DIR:-} ]] && rm -rf "$WORK_DIR"
  exec env INSTALL_DIR="$HERE" bash "$SELF_BUNDLE_PATH" ${run_args[@]+"${run_args[@]}"}
}

cmd_update() {
  need_root
  local target='all' check_only=0 force=0 assume_yes=0 cores_only=0 arg
  local -a self_args=()
  while (($#)); do
    arg=$1
    case $arg in
      --check) check_only=1; self_args+=(--check) ;;
      --force | -f) force=1; self_args+=(--force) ;;
      --yes | -y) assume_yes=1; self_args+=(--yes) ;;
      --cores-only) cores_only=1 ;;
      --main | --no-apply | --extract-only | --ask) target=self; self_args+=("$arg") ;;
      --ref=*) target=self; self_args+=("$arg") ;;
      --ref)
        shift
        (($#)) || die "--ref 需要指定分支或版本标签"
        target=self
        self_args+=(--ref "$1")
        ;;
      self | srd) target=self ;;
      all | xray | hy2 | hysteria | singbox | sing-box | geo) target=$arg ;;
      *) die "未知 update 参数：$arg（用法：${CLI_NAME} update [self|all|xray|hy2|singbox|geo] [--check] [--force] [--yes] [--cores-only]）" ;;
    esac
    shift
  done
  if [[ $target == self ]]; then
    cmd_self_update ${self_args[@]+"${self_args[@]}"}
    return $?
  fi
  [[ $target == hysteria ]] && target=hy2
  [[ $target == sing-box ]] && target=singbox

  local x_have x_want='' h_have h_want_tag='' h_want_ver='' s_have s_want='' s_self_want=''
  x_have="$(xray_installed_version || true)"
  h_have="$(hy2_installed_version || true)"
  s_have="$(singbox_installed_version || true)"

  if [[ $target == all ]] && (( ! cores_only )); then
    if _resolve_self_update_ref; then
      s_self_want="$SELF_TARGET_VER"
    fi
  fi
  if [[ $target == all || $target == xray ]]; then
    x_want="${XRAY_VERSION#v}"
    [[ -n $x_want ]] || x_want="$(xray_latest_version || true)"
  fi
  if [[ $target == all || $target == hy2 ]]; then
    if [[ -x $HY2_BIN ]] || nodes_has_hy2; then
      if [[ -n ${HY2_VERSION:-} ]]; then
        h_want_ver="${HY2_VERSION#v}"
        h_want_tag="app/v${h_want_ver}"
      else
        h_want_tag="$(hy2_latest_tag || true)"
        h_want_ver="${h_want_tag#app/v}"
        h_want_ver="${h_want_ver#v}"
      fi
    fi
  fi
  if [[ $target == all || $target == singbox ]]; then
    if [[ -x $SINGBOX_BIN ]] || nodes_has_singbox; then
      s_want="${SINGBOX_VERSION#v}"
      [[ -n $s_want ]] || s_want="$(singbox_latest_version || true)"
    fi
  fi

  if (( check_only )); then
    section "组件版本检查（--check 仅检查不改动）"
    if (( ! cores_only )) && [[ $target == all ]]; then
      printf '  srd 工程  : 当前 v%-11s | 最新 %s\n' "$PROJECT_VERSION" "${s_self_want:+v$s_self_want}${s_self_want:-查询失败}"
    fi
    printf '  Xray-core : 当前 %-12s | 最新 %s\n' "${x_have:-未安装}" "${x_want:-查询失败}"
    if [[ -x $HY2_BIN ]] || nodes_has_hy2; then
      printf '  Hysteria2 : 当前 %-12s | 最新 %s\n' "${h_have:-未安装}" "${h_want_ver:-查询失败}"
    else
      printf '  Hysteria2 : 未启用\n'
    fi
    if [[ -x $SINGBOX_BIN ]] || nodes_has_singbox; then
      printf '  sing-box  : 当前 %-12s | 最新 %s\n' "${s_have:-未安装}" "${s_want:-查询失败}"
    else
      printf '  sing-box  : 未启用\n'
    fi
    return 0
  fi

  if [[ $target == all ]] && (( ! cores_only )) && [[ -n $s_self_want ]]; then
    if _version_is_newer "$PROJECT_VERSION" "$s_self_want"; then
      if (( assume_yes )) || [[ ! -t 0 || ! -t 1 ]]; then
        cmd_self_update --ref "$SELF_TARGET_REF" --yes
        return $?
      elif ask_yn "检测到新版 ${PROJECT_NAME} v${s_self_want}（当前 v${PROJECT_VERSION}），是否从 GitHub 拉取并覆盖安装（同步升级核心与配置）？[Y/n] " y; then
        cmd_self_update --ref "$SELF_TARGET_REF"
        return $?
      else
        log "已跳过 ${PROJECT_NAME} 工程自身升级，仅继续升级本地核心与规则库"
      fi
    else
      ok "${PROJECT_NAME} v${PROJECT_VERSION} 已是最新"
    fi
  fi

  section "安全热升级（目标：${target}）"
  snapshot_before_change "update-${target}"
  local prev_dir="$WORK_DIR/prev-bin"
  install -d -m 700 "$prev_dir"
  if [[ -x $XRAY_BIN ]]; then cp -a "$XRAY_BIN" "$prev_dir/xray"; fi
  if [[ -x $HY2_BIN ]]; then cp -a "$HY2_BIN" "$prev_dir/hysteria"; fi
  if [[ -x $SINGBOX_BIN ]]; then cp -a "$SINGBOX_BIN" "$prev_dir/sing-box"; fi
  local gf
  for gf in "$XRAY_ASSET_DIR"/geo*.dat; do
    if [[ -f $gf ]]; then cp -a "$gf" "$prev_dir/"; fi
  done

  local xray_updated=0 hy2_updated=0 singbox_updated=0 geo_updated=0

  # 1. Xray-core 升级
  if [[ $target == all || $target == xray ]]; then
    if [[ ! -x $XRAY_BIN ]] && ! nodes_has_xray; then
      log "当前未安装或未启用 Xray，跳过 Xray 升级"
    elif [[ -z $x_want ]]; then
      warn "无法查询最新版 Xray-core（请检查到 github.com 的连通性），跳过 Xray 升级"
    elif [[ $x_have == "$x_want" ]] && (( ! force )); then
      ok "Xray-core ${x_have} 已是最新"
    else
      XRAY_ARCH="${HOST_ARCH:-$(detect_xray_arch)}"
      if ! download_xray "$x_want"; then
        _restore_prev_xray "$prev_dir"
        die "Xray-core v${x_want} 下载或校验失败，已保留原版本"
      fi
      if [[ -f $XRAY_CONF_DIR/config.json ]]; then
        if ! "$XRAY_BIN" run -test -c "$XRAY_CONF_DIR/config.json" >/dev/null 2>&1; then
          _restore_prev_xray "$prev_dir"
          die "新版 Xray-core v${x_want} 无法通过现有配置校验，已自动回滚到 ${x_have}"
        fi
      fi
      if systemctl is-active --quiet xray 2>/dev/null || nodes_has_xray; then
        if ! systemctl restart xray; then
          _restore_prev_xray "$prev_dir"
          die "新版 Xray-core v${x_want} 重启失败，已自动回滚到 ${x_have}"
        fi
        local p
        for p in $(list_expected_xray_ports); do
          if ! wait_for_listener "$p" 25; then
            _restore_prev_xray "$prev_dir"
            die "新版 Xray-core 启动后回环端口 127.0.0.1:${p} 未监听，已自动回滚到 ${x_have}"
          fi
        done
        if declare -F nodes_list_xray_standalone_ports >/dev/null 2>&1; then
          for p in $(nodes_list_xray_standalone_ports); do
            if ! wait_for_listener "$p" 25; then
              _restore_prev_xray "$prev_dir"
              die "新版 Xray-core 启动后独立公网端口 TCP:${p} 未监听，已自动回滚到 ${x_have}"
            fi
          done
        fi
      fi
      xray_updated=1
      ok "Xray-core 已升级：${x_have:-无} → ${x_want}"
    fi
  fi

  # 2. Geo 规则库升级（target=geo，或 target=all 且本次未刚随 Xray zip 替换）
  if [[ $target == geo || ( $target == all && $xray_updated -eq 0 && -x $XRAY_BIN ) ]]; then
    local geo_rc=0
    _update_geo_assets || geo_rc=$?
    if (( geo_rc == 0 )); then
      geo_updated=1
      if [[ -f $XRAY_CONF_DIR/config.json ]]; then
        if ! "$XRAY_BIN" run -test -c "$XRAY_CONF_DIR/config.json" >/dev/null 2>&1; then
          _restore_prev_xray "$prev_dir"
          die "新规则库导致 Xray 配置校验失败，已自动回滚旧版规则库"
        fi
      fi
      if systemctl is-active --quiet xray 2>/dev/null; then
        if ! systemctl restart xray; then
          _restore_prev_xray "$prev_dir"
          die "更新规则库后 Xray 重启失败，已自动回滚"
        fi
      fi
    elif (( geo_rc == 1 )); then
      warn "geo 规则库更新未成功，继续保留原规则库"
    fi
  fi

  # 3. Hysteria2 升级
  if [[ $target == all || $target == hy2 ]]; then
    if [[ ! -x $HY2_BIN ]] && ! nodes_has_hy2; then
      log "当前未安装或未启用 Hysteria2，跳过 Hysteria2 升级"
    elif [[ -z $h_want_ver ]]; then
      warn "无法查询最新版 Hysteria2（请检查到 github.com 的连通性），跳过 Hysteria2 升级"
    elif [[ $h_have == "$h_want_ver" ]] && (( ! force )); then
      ok "Hysteria2 ${h_have} 已是最新"
    else
      if ! download_hy2 "$h_want_tag"; then
        _restore_prev_hy2 "$prev_dir"
        die "Hysteria2 ${h_want_ver} 下载或校验失败，已保留原版本"
      fi
      if systemctl is-active --quiet hysteria-server 2>/dev/null || nodes_has_hy2; then
        if ! systemctl restart hysteria-server; then
          _restore_prev_hy2 "$prev_dir"
          die "新版 Hysteria2 ${h_want_ver} 重启失败，已自动回滚到 ${h_have}"
        fi
        local i ok_udp=0
        for ((i = 0; i < 30; i++)); do
          if ss -Hlun "sport = :$HY2_PORT" 2>/dev/null | grep -q .; then ok_udp=1; break; fi
          sleep 0.2
        done
        if (( ! ok_udp )); then
          _restore_prev_hy2 "$prev_dir"
          die "新版 Hysteria2 启动后 UDP :${HY2_PORT} 未监听，已自动回滚到 ${h_have}"
        fi
      fi
      hy2_updated=1
      ok "Hysteria2 已升级：${h_have:-无} → $(hy2_installed_version)"
    fi
  fi

  # 4. sing-box 升级
  if [[ $target == all || $target == singbox ]]; then
    if [[ ! -x $SINGBOX_BIN ]] && ! nodes_has_singbox; then
      log "当前未安装或未启用 sing-box，跳过 sing-box 升级"
    elif [[ -z $s_want ]]; then
      warn "无法查询最新版 sing-box（请检查到 github.com 的连通性），跳过 sing-box 升级"
    elif [[ $s_have == "$s_want" ]] && (( ! force )); then
      ok "sing-box ${s_have} 已是最新"
    else
      if ! download_singbox "$s_want"; then
        _restore_prev_singbox "$prev_dir"
        die "sing-box v${s_want} 下载或校验失败，已保留原版本"
      fi
      if [[ -f $SINGBOX_CONF ]]; then
        if ! "$SINGBOX_BIN" check -c "$SINGBOX_CONF" >/dev/null 2>&1; then
          _restore_prev_singbox "$prev_dir"
          die "新版 sing-box v${s_want} 无法通过现有配置校验，已自动回滚到 ${s_have}"
        fi
      fi
      if systemctl is-active --quiet sing-box 2>/dev/null || nodes_has_singbox; then
        if ! systemctl restart sing-box; then
          _restore_prev_singbox "$prev_dir"
          die "新版 sing-box v${s_want} 重启失败，已自动回滚到 ${s_have}"
        fi
        local sp
        for sp in $(nodes_list_singbox_loopback_ports) $(nodes_list_singbox_standalone_tcp_ports); do
          if ! wait_for_listener "$sp" 25; then
            _restore_prev_singbox "$prev_dir"
            die "新版 sing-box 启动后 TCP :${sp} 未监听，已自动回滚到 ${s_have}"
          fi
        done
        for sp in $(nodes_list_standalone_udp_ports); do
          local j ok_s_udp=0
          for ((j = 0; j < 30; j++)); do
            if ss -Hlun "sport = :$sp" 2>/dev/null | grep -q .; then ok_s_udp=1; break; fi
            sleep 0.2
          done
          if (( ! ok_s_udp )); then
            _restore_prev_singbox "$prev_dir"
            die "新版 sing-box 启动后 UDP :${sp} 未监听，已自动回滚到 ${s_have}"
          fi
        done
      fi
      singbox_updated=1
      ok "sing-box 已升级：${s_have:-无} → $(singbox_installed_version)"
    fi
  fi

  # 若核心有更新且已部署，刷新客户端导出（兼容未来客户端字段变更）
  if (( xray_updated || hy2_updated || singbox_updated )) && [[ -n $DOMAIN ]] && parse_credentials_file "$CRED_FILE" 0; then
    sync_users_state
    migrate_legacy_to_nodes
    generate_all_client_exports
  fi

  if (( ! xray_updated && ! hy2_updated && ! singbox_updated && ! geo_updated )); then
    ok "全部目标组件均已是最新状态"
  else
    ok "安全热升级完成（建议运行 “${CLI_NAME} verify” 做一次全链路体检）"
  fi
}

# ---- 全量状态备份与无缝换机恢复（srd backup / srd restore） -----------------

_prompt_backup_passphrase() { # _prompt_backup_passphrase <confirm=0|1>
  local confirm="${1:-0}" p1='' p2=''
  if [[ -n ${BACKUP_PASS:-} ]]; then
    return 0
  fi
  if [[ ! -t 1 ]] && ! sh -c ': </dev/tty' 2>/dev/null; then
    die "非交互模式下加密/解密备份必须通过环境变量 BACKUP_PASS 提供口令"
  fi
  if sh -c ': </dev/tty' 2>/dev/null; then
    printf '请输入备份加密口令（输入不回显）：' >/dev/tty
    IFS= read -r -s p1 </dev/tty || die "未读到口令，已取消"
    printf '\n' >/dev/tty
    [[ -n $p1 ]] || die "口令不能为空"
    if (( confirm )); then
      printf '请再次输入备份加密口令确认：' >/dev/tty
      IFS= read -r -s p2 </dev/tty || die "未读到口令，已取消"
      printf '\n' >/dev/tty
      [[ $p1 == "$p2" ]] || die "两次输入的口令不一致，已取消"
    fi
  else
    IFS= read -r -s -p '请输入备份加密口令：' p1 || die "未读到口令，已取消"
    printf '\n'
    [[ -n $p1 ]] || die "口令不能为空"
    if (( confirm )); then
      IFS= read -r -s -p '请再次输入确认：' p2 || die "未读到口令，已取消"
      printf '\n'
      [[ $p1 == "$p2" ]] || die "两次输入的口令不一致，已取消"
    fi
  fi
  BACKUP_PASS="$p1"
}

cmd_backup() {
  need_root
  require_deployed_creds

  local encrypt=0 out_path='' arg
  for arg in "$@"; do
    case $arg in
      --encrypt | -e) encrypt=1 ;;
      -*) die "未知 backup 参数：$arg（用法：${CLI_NAME} backup [输出路径] [--encrypt]）" ;;
      *) [[ -z $out_path ]] || die "多余的参数：$arg"; out_path=$arg ;;
    esac
  done

  if [[ -z $out_path ]]; then
    local ts
    ts="$(date +%Y%m%d-%H%M%S)"
    if (( encrypt )); then
      out_path="/root/srd-backup-${DOMAIN}-${ts}.tar.gz.enc"
    else
      out_path="/root/srd-backup-${DOMAIN}-${ts}.tar.gz"
    fi
  fi

  local stage="$WORK_DIR/backup-stage"
  (umask 077; mkdir -p "$stage")
  install -m 600 "$CRED_FILE" "$stage/reality.env"
  if [[ -s $SETTINGS_FILE ]]; then install -m 600 "$SETTINGS_FILE" "$stage/settings.env"; fi
  if [[ -s $NODES_FILE ]]; then install -m 600 "$NODES_FILE" "$stage/nodes.json"; fi
  if [[ -s $USERS_FILE ]]; then install -m 600 "$USERS_FILE" "$stage/users.json"; fi
  if [[ -s $PQ_KEYS_FILE ]]; then install -m 600 "$PQ_KEYS_FILE" "$stage/pq-keys.json"; fi
  if [[ -s $REALITIES_FILE ]]; then install -m 600 "$REALITIES_FILE" "$stage/realities.json"; fi

  local n_cnt u_cnt now_utc
  n_cnt="$(nodes_count)"
  u_cnt="$(users_count)"
  now_utc="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if command -v jq >/dev/null 2>&1; then
    jq -n \
      --arg proj "$PROJECT_NAME" --arg ver "$PROJECT_VERSION" \
      --arg created "$now_utc" \
      --arg dom "$DOMAIN" --arg cdn "${CDN_DOMAIN:-}" \
      --argjson nodes "$n_cnt" --argjson users "$u_cnt" '{
        manifest_version: 1,
        project: $proj,
        project_version: $ver,
        created_at: $created,
        domain: $dom,
        cdn_domain: $cdn,
        node_count: $nodes,
        user_count: $users
      }' >"$stage/manifest.json"
  else
    cat >"$stage/manifest.json" <<EOF
{
  "manifest_version": 1,
  "project": "${PROJECT_NAME}",
  "project_version": "${PROJECT_VERSION}",
  "created_at": "${now_utc}",
  "domain": "${DOMAIN}",
  "cdn_domain": "${CDN_DOMAIN:-}",
  "node_count": ${n_cnt:-0},
  "user_count": ${u_cnt:-0}
}
EOF
  fi
  chmod 600 "$stage/manifest.json"

  local raw_tgz="$WORK_DIR/state-backup.tar.gz"
  (umask 077; tar -C "$stage" --owner=0 --group=0 --numeric-owner -czf "$raw_tgz" .)

  local out_dir
  out_dir="$(dirname "$out_path")"
  [[ -d $out_dir ]] || (umask 077; mkdir -p "$out_dir")
  local tmp_out="${out_path}.tmp.$$"
  if (( encrypt )); then
    _prompt_backup_passphrase 1
    (
      umask 077
      BACKUP_PASS="$BACKUP_PASS" openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt \
        -in "$raw_tgz" -out "$tmp_out" -pass env:BACKUP_PASS
    ) || die "备份加密失败"
  else
    install -m 600 "$raw_tgz" "$tmp_out"
  fi
  chmod 600 "$tmp_out"
  mv -f "$tmp_out" "$out_path"

  local sha sz
  sha="$(sha256sum "$out_path" | awk '{print $1}')"
  sz="$(wc -c <"$out_path" | tr -d ' ')"

  section "全量状态备份已生成"
  printf '  归档文件 : %s（%s 字节，权限 600）\n' "$out_path" "$sz"
  printf '  加密状态 : %s\n' "$( (( encrypt )) && echo '已加密（AES-256-CBC + PBKDF2 200k）' || echo '未加密（建议跨公网传输时加 --encrypt）' )"
  printf '  SHA-256  : %s\n' "$sha"
  printf '  包含内容 : 主域名 %s | %s 个节点 | %s 位用户 | 全部凭据/后量子密钥/订阅令牌\n' "$DOMAIN" "$n_cnt" "$u_cnt"
  warn "此归档包含服务端私钥、用户密码与后量子密钥，请妥善加密保管，切勿上传到公开仓库！"
  printf '\n%s\n' "${C_BOLD}新 VPS 一键无缝迁移恢复命令：${C_RESET}"
  printf '  bash %s restore %s --apply\n' "$BUNDLE_NAME" "$(basename "$out_path")"
}

cmd_restore() {
  need_root

  local src='' force=0 apply=0 arg
  for arg in "$@"; do
    case $arg in
      --force | -f) force=1 ;;
      --apply) apply=1 ;;
      -*) die "未知 restore 参数：$arg（用法：${CLI_NAME} restore <归档文件> [--force] [--apply]）" ;;
      *) [[ -z $src ]] || die "多余的参数：$arg"; src=$arg ;;
    esac
  done
  [[ -n $src && -r $src ]] || die "用法：${CLI_NAME} restore <备份归档文件> [--force] [--apply]"

  local tgz="$WORK_DIR/restore.tar.gz"
  local magic
  magic="$(head -c 8 "$src" 2>/dev/null | LC_ALL=C tr -d '\0' || true)"
  if [[ $magic == 'Salted__' ]]; then
    log "检测到加密备份归档，正在使用 OpenSSL AES-256-CBC PBKDF2 解密..."
    _prompt_backup_passphrase 0
    if ! BACKUP_PASS="$BACKUP_PASS" openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 \
      -in "$src" -out "$tgz" -pass env:BACKUP_PASS 2>/dev/null; then
      die "解密失败：口令错误或归档文件已损坏"
    fi
  else
    cp -f "$src" "$tgz"
  fi

  # 解压前严格校验归档成员路径（防路径穿越与非法文件）
  local entries entry clean_entry
  entries="$(tar -tzf "$tgz" 2>/dev/null)" || die "$src 不是有效的 tar.gz 备份归档（若为加密归档请确认完整未损坏）"
  while IFS= read -r entry; do
    [[ -n $entry ]] || continue
    if [[ $entry == /* || $entry == *..* ]]; then
      die "备份归档包含非法路径 “$entry”，已拒绝恢复"
    fi
    clean_entry="${entry#./}"
    case $clean_entry in
      '' | . | manifest.json | reality.env | settings.env | nodes.json | users.json | pq-keys.json | realities.json) ;;
      *) die "备份归档包含未授权的未知文件 “$entry”，已拒绝恢复" ;;
    esac
  done <<<"$entries"

  local stage="$WORK_DIR/restore-stage"
  (umask 077; mkdir -p "$stage")
  tar -xzf "$tgz" -C "$stage" --no-same-owner

  [[ -s $stage/manifest.json ]] || die "备份归档缺少 manifest.json，无法确认来源"
  [[ -s $stage/reality.env ]] || die "备份归档缺少 reality.env 主凭据文件"

  # 严格校验主凭据格式（复用白名单解析器）
  parse_credentials_file "$stage/reality.env" 1 \
    || die "备份中的 reality.env 包含非法内容，拒绝恢复"
  [[ ${UUID:-} =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]] || die "备份 reality.env 缺少有效 UUID"
  [[ ${PRIVATE_KEY:-} =~ ^[A-Za-z0-9_-]{43}$ ]] || die "备份 reality.env 缺少有效 PRIVATE_KEY"
  [[ ${PUBLIC_KEY:-} =~ ^[A-Za-z0-9_-]{43}$ ]] || die "备份 reality.env 缺少有效 PUBLIC_KEY"
  [[ ${SHORT_ID:-} =~ ^([0-9a-fA-F]{2}){1,8}$ ]] || die "备份 reality.env 缺少有效 SHORT_ID"

  if command -v jq >/dev/null 2>&1; then
    local jf
    for jf in "$stage"/*.json; do
      [[ -f $jf ]] || continue
      jq empty "$jf" >/dev/null 2>&1 || die "备份中的 $(basename "$jf") 不是合法 JSON，拒绝恢复"
    done
  fi

  # 若 settings.env 指定了自定义 CRED_FILE，则恢复到对应路径
  local target_cred="$CRED_FILE"
  if [[ -s $stage/settings.env ]]; then
    local custom_cred
    custom_cred="$(_read_setting_from_file "$stage/settings.env" CRED_FILE || true)"
    if [[ -n $custom_cred && $custom_cred == /* && ! $custom_cred =~ [[:space:]] ]]; then
      target_cred="$custom_cred"
    fi
  fi

  if (( ! force )) && [[ -s $target_cred || -s $NODES_FILE ]]; then
    die "本机已存在部署状态（$target_cred 或 $NODES_FILE）；如需覆盖恢复请加 --force"
  fi

  snapshot_before_change restore
  ensure_state_dirs
  [[ -d $(dirname "$target_cred") ]] || (umask 077; mkdir -p "$(dirname "$target_cred")")
  install -m 600 "$stage/reality.env" "$target_cred"
  if [[ -s $stage/settings.env ]]; then install -m 600 "$stage/settings.env" "$SETTINGS_FILE"; fi
  if [[ -s $stage/nodes.json ]]; then install -m 600 "$stage/nodes.json" "$NODES_FILE"; fi
  if [[ -s $stage/users.json ]]; then install -m 600 "$stage/users.json" "$USERS_FILE"; fi
  if [[ -s $stage/pq-keys.json ]]; then install -m 600 "$stage/pq-keys.json" "$PQ_KEYS_FILE"; fi
  if [[ -s $stage/realities.json ]]; then install -m 600 "$stage/realities.json" "$REALITIES_FILE"; fi

  local r_dom='' r_nodes='?' r_users='?'
  if [[ -s $stage/settings.env ]]; then
    r_dom="$(_read_setting_from_file "$stage/settings.env" DOMAIN || true)"
  fi
  if command -v jq >/dev/null 2>&1; then
    r_dom="${r_dom:-$(jq -r '.domain // empty' "$stage/manifest.json" 2>/dev/null || true)}"
    r_nodes="$(jq -r '.node_count // "?"' "$stage/manifest.json" 2>/dev/null || echo '?')"
    r_users="$(jq -r '.user_count // "?"' "$stage/manifest.json" 2>/dev/null || echo '?')"
  fi

  ok "已完整恢复备份状态 → $STATE_DIR 与 $target_cred（主域名：${r_dom:-未知} | 节点：${r_nodes} | 用户：${r_users}）"

  if (( apply )); then
    log "已指定 --apply，正在自动执行幂等部署以签发证书并拉起全部原节点与订阅..."
    exec bash "$HERE/deploy.sh" --yes
  else
    printf '\n%s\n' "下一步：确认域名 DNS 已指向当前 VPS，然后运行以下任一命令一键恢复服务："
    printf '  · 若已安装 srd：srd deploy --yes\n'
    printf '  · 全新 VPS    ：bash %s --yes\n' "$BUNDLE_NAME"
  fi
}
