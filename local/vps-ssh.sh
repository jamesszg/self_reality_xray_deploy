#!/usr/bin/env bash
# local/vps-ssh.sh -- 从本机（Git Bash / Linux / macOS）向目标 VPS 推送并驱动 self_reality_xray_deploy。
#
#   VPS_HOST=your.vps.ip VPS_PORT=22 VPS_PASS='...' bash local/vps-ssh.sh exec 'uptime'
#   VPS_HOST=your.vps.ip VPS_PORT=22 VPS_PASS='...' bash local/vps-ssh.sh put dist/self_reality_xray_deploy.run /root/self_reality_xray_deploy.run
#   VPS_HOST=your.vps.ip VPS_PORT=22 VPS_PASS='...' bash local/vps-ssh.sh push
#   VPS_HOST=your.vps.ip VPS_PORT=22 VPS_PASS='...' bash local/vps-ssh.sh deploy DOMAIN=example.com --yes
#   VPS_HOST=your.vps.ip VPS_PORT=22 VPS_PASS='...' bash local/vps-ssh.sh verify [--no-e2e]
#   VPS_HOST=your.vps.ip VPS_PORT=22 VPS_PASS='...' bash local/vps-ssh.sh srd status
#   VPS_HOST=your.vps.ip VPS_PORT=22 VPS_PASS='...' bash local/vps-ssh.sh uninstall [--purge] --yes
#
# 环境变量：VPS_HOST（必填）, VPS_PORT（默认 22）, VPS_USER（默认 root）, REMOTE_DIR（默认 /root/self_reality_xray_deploy）, VPS_PASS（可选，留空走密钥/交互登录）, VPS_TTY=1（分配伪终端用于交互式运行）。
set -euo pipefail

VPS_HOST="${VPS_HOST:-}"
VPS_PORT="${VPS_PORT:-22}"
VPS_USER="${VPS_USER:-root}"
REMOTE_DIR="${REMOTE_DIR:-/root/self_reality_xray_deploy}"

local_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
bundle_dir="$(cd "$local_dir/.." && pwd)"

export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'

usage() { sed -n '2,13p' "${BASH_SOURCE[0]}" | sed -E 's/^# ?//'; exit "${1:-0}"; }

[[ -n $VPS_HOST ]] || { printf '错误：必须通过环境变量指定 VPS_HOST（例如 VPS_HOST=203.0.113.10 bash local/vps-ssh.sh ...）\n\n' >&2; usage 1; }

common_opts=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=20)
if [[ -n "${VPS_PASS:-}" ]]; then
  export VPS_SSH_PASS="$VPS_PASS"
  export SSH_ASKPASS="$local_dir/askpass.sh" SSH_ASKPASS_REQUIRE=force DISPLAY="${DISPLAY:-none:0}"
  common_opts+=(-o PreferredAuthentications=password -o PubkeyAuthentication=no -o NumberOfPasswordPrompts=1)
fi

ssh_opts=(-p "$VPS_PORT" "${common_opts[@]}")
scp_opts=(-P "$VPS_PORT" "${common_opts[@]}")
if [[ ${VPS_TTY:-0} == 1 ]]; then ssh_opts+=(-tt); fi
target="$VPS_USER@$VPS_HOST"

push_bundle() {
  tar -C "$bundle_dir" --exclude=./local --exclude=./dist --exclude=./packaging --exclude=./build.sh \
    --exclude=./.git --exclude=./.editorconfig --exclude=./.gitignore --exclude=./.gitattributes --exclude=./LICENSE \
    --exclude='*.run' --exclude=./settings.env -czf - . \
    | ssh "${ssh_opts[@]}" "$target" "mkdir -p '$REMOTE_DIR' && tar -xzf - --no-same-owner -C '$REMOTE_DIR'"
}

remote_command() { # remote_command <script> [argument...]
  local script=$1 arg
  local -a overrides=() passthrough=()
  shift
  for arg in "$@"; do
    if [[ $arg == [A-Z_]*=* ]]; then overrides+=("$arg"); else passthrough+=("$arg"); fi
  done
  local remote="cd '$REMOTE_DIR' && env"
  for arg in ${overrides[@]+"${overrides[@]}"}; do remote+=" $(printf '%q' "$arg")"; done
  remote+=" bash '$script.sh'"
  for arg in ${passthrough[@]+"${passthrough[@]}"}; do remote+=" $(printf '%q' "$arg")"; done
  printf '%s\n' "$remote"
}

case "${1:-}" in
  exec)
    shift
    [[ $# -gt 0 ]] || usage 1
    exec ssh "${ssh_opts[@]}" "$target" "$@"
    ;;
  put)
    [[ $# -eq 3 ]] || usage 1
    exec scp "${scp_opts[@]}" "$2" "$target:$3"
    ;;
  push)
    push_bundle
    ;;
  deploy | verify | uninstall | srd)
    script="$1"
    shift
    push_bundle
    exec ssh "${ssh_opts[@]}" "$target" "$(remote_command "$script" "$@")"
    ;;
  *)
    usage 1
    ;;
esac
