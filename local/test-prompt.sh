#!/usr/bin/env bash
# local/test-prompt.sh -- 在不部署的情况下本地演练 lib/settings.sh 的交互流程（答案从 stdin 读入）。
#   bash local/test-prompt.sh full  <<'IN' ... IN
#   bash local/test-prompt.sh reuse <<'IN' ... IN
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
printf 'RESULT domain=%s xray_port=%s nginx_port=%s fp=%s ver=[%s] max_time_diff=%s bt=%s strat=%s webroot=%s user=%s\n' \
  "$DOMAIN" "$XRAY_PORT" "$NGINX_PORT" "$XRAY_FINGERPRINT" "$XRAY_VERSION" \
  "$MAX_TIME_DIFF" "$BLOCK_BITTORRENT" "$OUTBOUND_DOMAIN_STRATEGY" "$WEBROOT" "$XRAY_USER"
