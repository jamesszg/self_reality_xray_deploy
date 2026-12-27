#!/usr/bin/env bash
# self_reality_xray_deploy.run -- 整套 self_reality_xray_deploy 工程的单文件自解压安装包（不含任何密钥或域名）。
#
#   bash self_reality_xray_deploy.run                        交互式一键部署（默认）
#   DOMAIN=example.com bash self_reality_xray_deploy.run --yes   非交互自动化部署
#   bash self_reality_xray_deploy.run status                 查看运行状态与证书剩余天数
#   bash self_reality_xray_deploy.run show                   打印全部客户端分享链接（不含私钥）
#   bash self_reality_xray_deploy.run qr [ip|domain|all|<SNI>]
#   bash self_reality_xray_deploy.run export [all|uri|xray|clash|singbox]
#   bash self_reality_xray_deploy.run reality <list|add|del|test>
#   bash self_reality_xray_deploy.run log [xray|nginx] [-f]
#   bash self_reality_xray_deploy.run sni-test [参数...]      运行 GitHub SNI-TLS-test 优选 REALITY 域名
#   bash self_reality_xray_deploy.run optimize [参数...]      运行 GitHub vps_optimize 初始化与 BBR 优化
#   bash self_reality_xray_deploy.run verify [--no-e2e]      全链路健康与抗探测检查
#   bash self_reality_xray_deploy.run uninstall [--purge]    卸载服务
#   bash self_reality_xray_deploy.run export-credentials     打印本机凭据（含私钥，请妥善保管）
#   bash self_reality_xray_deploy.run import-credentials [--force] 文件
#
if [ -z "${BASH_VERSION:-}" ]; then
  if [ -f "$0" ]; then exec bash "$0" "$@"; else printf '请使用 bash 运行本脚本（例如 curl ... | bash）\n' >&2; exit 1; fi
fi #
_r='x'
# 若文件传输把换行符改成了 CRLF，自动清理后重跑（仅限本地文件执行场景）。
if [ "$_r" != x ] && [ -f "$0" ]; then _t="$(mktemp)" && sed 's/\r$//' -- "$0" >"$_t" && exec env _RD_SELFCLEAN=1 bash "$_t" "$@"; fi #
set -Eeuo pipefail

readonly BUNDLE_VERSION='__BUNDLE_VERSION__'
INSTALL_DIR="${INSTALL_DIR:-/root/self_reality_xray_deploy}"
PAYLOAD_SHA256='__PAYLOAD_SHA256__'
WORK_DIR=''
FINISHED=0
BUNDLE_SCRIPT=deploy
BUNDLE_ARGS=()

fail() { FINISHED=1; printf 'self_reality_xray_deploy.run: %s\n' "$*" >&2; exit 1; }

on_exit() {
  if [ -n "${_RD_SELFCLEAN:-}" ]; then rm -f -- "$0"; fi
  if [ -n "$WORK_DIR" ]; then rm -rf "$WORK_DIR"; fi
  if [ "$FINISHED" != 1 ]; then
    printf 'self_reality_xray_deploy.run: 文件不完整或已损坏 —— 请重新复制（建议用 scp）\n' >&2
    exit 1
  fi
}
trap on_exit EXIT
trap 'FINISHED=1; printf "self_reality_xray_deploy.run: 第 %s 行失败：%s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

usage() {
  cat <<__USAGE__
self_reality_xray_deploy.run (v${BUNDLE_VERSION}) —— 自建 REALITY + Xray + 伪装站单文件部署包

  bash self_reality_xray_deploy.run                        交互式一键部署（默认）
  bash self_reality_xray_deploy.run --yes                  非交互部署（读环境变量/已保存配置）
  DOMAIN=example.com bash self_reality_xray_deploy.run --yes
  bash self_reality_xray_deploy.run status                 查看服务、端口、BBR、节点清单与证书状态
  bash self_reality_xray_deploy.run node <list|add|del|builder>
                                                           添加式节点管理（快捷模板 / 协议·传输·安全·特性自由搭配）
  bash self_reality_xray_deploy.run show [用户]            打印全部协议分享链接与订阅地址（不含私钥）
  bash self_reality_xray_deploy.run qr [all|<关键词>]      打印终端二维码
  bash self_reality_xray_deploy.run export [all|uri|b64|xray|clash|singbox|<ID>] [用户]
                                                           生成/输出全协议客户端配置
  bash self_reality_xray_deploy.run user <list|add|del>    多用户管理（自动同步 Xray + Hy2 + 订阅）
  bash self_reality_xray_deploy.run reality <list|add|del|test>
                                                           管理外部大站 REALITY（共用 443 端口）
  bash self_reality_xray_deploy.run proto <list|enable|disable|pq>
                                                           热开关协议模块或后量子实验选项
  bash self_reality_xray_deploy.run site [status|set ...]  热切换伪装站模式（proxy/tool/custom/minimal）
  bash self_reality_xray_deploy.run sub <on|off|rotate|url> 管理高熵路径静态聚合订阅
  bash self_reality_xray_deploy.run prefix [前缀|none]     设置或清空分享链接统一节点别名头
  bash self_reality_xray_deploy.run update [self|all|xray|hy2|singbox|geo] [--check]
                                                           检查或安全升级脚本工程、核心与 geo 规则库
  bash self_reality_xray_deploy.run self-update [--check] [--force] [--main] [--no-apply]
                                                           从 GitHub 拉取最新版脚本包覆盖安装
  bash self_reality_xray_deploy.run backup [文件] [--encrypt]
                                                           全量归档备份多节点/多用户/密钥（支持口令加密）
  bash self_reality_xray_deploy.run restore <文件> [--force] [--apply]
                                                           无缝换机恢复全量状态（加 --apply 一键拉起服务）
  bash self_reality_xray_deploy.run log [xray|nginx|hy2|singbox] [-f]
                                                           查看最近请求/运行日志（保留 3 天）
  bash self_reality_xray_deploy.run sni-test [参数...]     在线运行 SNI-TLS-test 测速优选
  bash self_reality_xray_deploy.run optimize [参数...]     在线运行 vps_optimize 初始化与 BBR
  bash self_reality_xray_deploy.run verify [--no-e2e]      健康与抗探测检查
  bash self_reality_xray_deploy.run uninstall [--purge]    卸载（非交互须加 --yes）
  bash self_reality_xray_deploy.run export-credentials     打印本机 UUID / 密钥 / short_id（保密！）
  bash self_reality_xray_deploy.run import-credentials [--force] 文件
                                                           沿用导出的凭据用于跨机迁移
  bash self_reality_xray_deploy.run version                查看部署包版本

以 root 在 Debian / Ubuntu 上运行。脚本会释放到 /root/self_reality_xray_deploy（可用 INSTALL_DIR 覆盖），
部署完成后会自动安装全局短命令 srd（别名 rd）。
__USAGE__
}

need_root() { [[ ${EUID:-$(id -u)} -eq 0 ]] || fail '此操作必须以 root 身份运行'; }

credentials_file() { printf '%s\n' "${CRED_FILE:-${XRAY_CONF_DIR:-/usr/local/etc/xray}/reality.env}"; }

cmd_export_credentials() {
  local file
  file="$(credentials_file)"
  [[ -r $file ]] || fail "找不到凭据文件 $file —— 这台机器还没有部署过"
  cat "$file"
}

# 严格校验导入的凭据文件：逐行白名单过滤，拒绝任何非预期的键值或恶意命令
cmd_import_credentials() { # cmd_import_credentials [--force] 文件
  local force=0 src=''
  while (($#)); do
    case $1 in
      --force) force=1 ;;
      *) [[ -z $src ]] || fail "多余的参数 “$1”"; src=$1 ;;
    esac
    shift
  done
  [[ -n $src && -r $src ]] || fail '用法：bash self_reality_xray_deploy.run import-credentials [--force] 文件'

  local line key val uuid='' priv='' pub='' sid=''
  while IFS= read -r line || [[ -n $line ]]; do
    line="${line%$'\r'}"
    [[ -z $line || $line =~ ^[[:space:]]*# ]] && continue
    [[ $line == *=* ]] || fail "$src 包含非法行，拒绝导入"
    key="${line%%=*}"
    val="${line#*=}"
    [[ $val =~ ^[A-Za-z0-9_-]+$ ]] || fail "$src 中 $key 的值格式不合法，拒绝导入"
    case $key in
      UUID) uuid=$val ;;
      PRIVATE_KEY) priv=$val ;;
      PUBLIC_KEY) pub=$val ;;
      SHORT_ID) sid=$val ;;
      *) fail "$src 包含未知键 “$key”，拒绝导入（仅允许 UUID/PRIVATE_KEY/PUBLIC_KEY/SHORT_ID）" ;;
    esac
  done <"$src"

  [[ $uuid =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]] || fail "$src 缺少有效 UUID"
  [[ $priv =~ ^[A-Za-z0-9_-]{43}$ ]] || fail "$src 缺少有效 PRIVATE_KEY"
  [[ $pub =~ ^[A-Za-z0-9_-]{43}$ ]] || fail "$src 缺少有效 PUBLIC_KEY"
  [[ $sid =~ ^([0-9a-fA-F]{2}){1,8}$ ]] || fail "$src 缺少有效 SHORT_ID"

  local dst
  dst="$(credentials_file)"
  if [[ -e $dst && $force -eq 0 ]]; then
    fail "$dst 已存在；如需覆盖请加 --force（此前发出的所有分享链接都会失效）"
  fi
  install -d -m 700 "$(dirname "$dst")"
  (umask 077; cat >"$dst" <<EOF
# VLESS / REALITY 凭据 —— 由 import-credentials 导入。请保密。
UUID=$uuid
PRIVATE_KEY=$priv
PUBLIC_KEY=$pub
SHORT_ID=$sid
EOF
  )
  printf '凭据已安全导入到 %s\n接着运行 “bash self_reality_xray_deploy.run” 完成部署：节点会保留原来的 UUID 和密钥。\n' "$dst"
}

parse_command() {
  local cmd="${1:-deploy}"
  if (($#)); then shift; fi
  case $cmd in
    deploy | install) BUNDLE_SCRIPT=deploy ;;
    --yes | --ask | -y) BUNDLE_SCRIPT=deploy; set -- "$cmd" "$@" ;;
    verify) BUNDLE_SCRIPT=verify ;;
    uninstall | remove) BUNDLE_SCRIPT=uninstall ;;
    status | node | nodes | show | links | qr | export | user | users | reality | proto | protocol | site | sub | subscription | prefix | alias | update | upgrade | self-update | selfupdate | upgrade-self | backup | restore | log | logs | sni-test | sni | optimize | vps-optimize)
      BUNDLE_SCRIPT=srd
      set -- "$cmd" "$@"
      ;;
    export-credentials) need_root; cmd_export_credentials; FINISHED=1; exit 0 ;;
    import-credentials) need_root; cmd_import_credentials "$@"; FINISHED=1; exit 0 ;;
    version | -v | --version) printf 'self_reality_xray_deploy v%s\n' "$BUNDLE_VERSION"; FINISHED=1; exit 0 ;;
    help | -h | --help) usage; FINISHED=1; exit 0 ;;
    -*) usage >&2; fail "未知选项 “$cmd”" ;;
    *) usage >&2; fail "未知命令 “$cmd”" ;;
  esac
  BUNDLE_ARGS=("$@")
  need_root
}

parse_command "$@"
WORK_DIR="$(mktemp -d /tmp/self-reality-run.XXXXXX)"
base64 -d -i >"$WORK_DIR/payload.tgz" <<'__PAYLOAD__'
# __PAYLOAD_GOES_HERE__
__PAYLOAD__
printf '%s  %s\n' "$PAYLOAD_SHA256" "$WORK_DIR/payload.tgz" | sha256sum -c --strict - >/dev/null 2>&1 \
  || fail '校验值不一致 —— 文件已损坏，请重新复制（建议用 scp）'
mkdir -p "$INSTALL_DIR"
tar -xzf "$WORK_DIR/payload.tgz" -C "$INSTALL_DIR" --no-same-owner
FINISHED=1
printf 'self_reality_xray_deploy.run: 已释放到 %s —— 运行 %s.sh\n' "$INSTALL_DIR" "$BUNDLE_SCRIPT"
bash "$INSTALL_DIR/$BUNDLE_SCRIPT.sh" ${BUNDLE_ARGS[@]+"${BUNDLE_ARGS[@]}"}
