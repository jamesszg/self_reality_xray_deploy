#!/usr/bin/env bash
# local/test-prompt.sh -- 在不部署的情况下本地演练添加式节点构建器与交互式向导（答案从 stdin 读入）。
set -Eeuo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
_own_state=0
if [[ -z ${STATE_DIR:-} ]]; then
  export STATE_DIR="/tmp/srd-test-state.$$"
  _own_state=1
fi
export SETTINGS_FILE="${SETTINGS_FILE:-$STATE_DIR/settings.env}"
export NODES_FILE="${NODES_FILE:-$STATE_DIR/nodes.json}"
trap 'if (( _own_state )); then rm -rf "$STATE_DIR"; fi' EXIT
HERE="$REPO"
source "$REPO/config.sh"
source "$REPO/lib/common.sh"
source "$REPO/lib/state.sh"
source "$REPO/lib/nodes.sh"
source "$REPO/lib/site.sh"
source "$REPO/lib/settings.sh"

case "${1:-full}" in
  full) FORCE_ASK=1 ;;
  reuse) FORCE_ASK=0 ;;
  *) echo "usage: $0 full|reuse" >&2; exit 1 ;;
esac
INTERACTIVE=1
prompt_settings
printf 'RESULT domain=%s cdn=%s port=%s nodes=%s summary="%s" site=%s proxy=%s sub=%s bt=%s\n' \
  "$DOMAIN" "${CDN_DOMAIN:-none}" "$XRAY_PORT" "$(nodes_count)" "$(format_protocol_summary)" \
  "$SITE_MODE" "$SITE_PROXY_URL" "$ENABLE_SUB" "$BLOCK_BITTORRENT"
