#!/usr/bin/env bash
# local/test-prompt.sh -- 在不部署的情况下本地演练 Phase 3 交互式向导（答案从 stdin 读入）。
set -Eeuo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
_own_state=0
if [[ -z ${STATE_DIR:-} ]]; then
  export STATE_DIR="/tmp/srd-test-state.$$"
  _own_state=1
fi
export SETTINGS_FILE="${SETTINGS_FILE:-$STATE_DIR/settings.env}"
trap 'if (( _own_state )); then rm -rf "$STATE_DIR"; fi' EXIT
HERE="$REPO"
source "$REPO/config.sh"
source "$REPO/lib/common.sh"
source "$REPO/lib/settings.sh"

case "${1:-full}" in
  full) FORCE_ASK=1 ;;
  reuse) FORCE_ASK=0 ;;
  *) echo "usage: $0 full|reuse" >&2; exit 1 ;;
esac
INTERACTIVE=1
prompt_settings
printf 'RESULT domain=%s cdn=%s port=%s self=%s hy2=%s xhttp=%s ws=%s trojan=%s pq=%s site=%s proxy=%s sub=%s bt=%s\n' \
  "$DOMAIN" "${CDN_DOMAIN:-none}" "$XRAY_PORT" "$ENABLE_REALITY_SELF" "$ENABLE_HY2" "$ENABLE_XHTTP" \
  "$WS_MODE" "$ENABLE_TROJAN" "$PQ_MODE" "$SITE_MODE" "$SITE_PROXY_URL" "$ENABLE_SUB" "$BLOCK_BITTORRENT"
