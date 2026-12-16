#!/usr/bin/env bash
# build.sh -- 将整套 self_reality_xray_deploy 打包为单文件 dist/self_reality_xray_deploy.run（不含任何密钥或域名）。
#   bash build.sh        # 语法检查 + 换行符检查 + 打包并输出 sha256
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE="$ROOT/packaging/launcher.sh"
OUT="$ROOT/dist/self_reality_xray_deploy.run"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# 打包前校验全部脚本语法与 LF 换行符
scripts=(
  "$ROOT/deploy.sh"
  "$ROOT/verify.sh"
  "$ROOT/uninstall.sh"
  "$ROOT/srd.sh"
  "$ROOT/config.sh"
  "$ROOT/templates/cert-reload.sh"
  "$TEMPLATE"
)
for f in "$ROOT"/lib/*.sh; do
  scripts+=("$f")
done

for script in "${scripts[@]}"; do
  bash -n "$script" || { printf 'syntax error in %s -- nothing was built\n' "$script" >&2; exit 1; }
  if grep -q $'\r' "$script"; then
    printf 'CRLF line endings found in %s -- convert to LF first\n' "$script" >&2
    exit 1
  fi
done
for tmpl in "$ROOT"/templates/*; do
  if [[ -f $tmpl ]] && grep -q $'\r' "$tmpl"; then
    printf 'CRLF line endings found in %s -- convert to LF first\n' "$tmpl" >&2
    exit 1
  fi
done
[[ -f $ROOT/site/index.html && -f $ROOT/site/tool/index.html && -f $ROOT/templates/xray.service && -f $ROOT/templates/hysteria-server.service && -f $ROOT/templates/sing-box.service && -f $ROOT/templates/cert-reload.sh ]] || { echo 'bundle is incomplete' >&2; exit 1; }

tar -C "$ROOT" \
  --exclude=./local --exclude=./dist --exclude=./packaging --exclude=./build.sh --exclude=./.git \
  --exclude=./.editorconfig --exclude=./.gitignore --exclude=./.gitattributes --exclude=./LICENSE \
  --exclude='*.run' --exclude=./result.txt --exclude=./client.json --exclude=./settings.env \
  --owner=0 --group=0 --numeric-owner \
  -czf "$WORK/payload.tgz" .
sha="$(sha256sum "$WORK/payload.tgz" | awk '{print $1}')"
ver="$(sed -nE 's/^readonly PROJECT_VERSION="([^"]+)"$/\1/p' "$ROOT/config.sh" | head -n 1)"
[[ -n $ver ]] || ver="dev"

# 按占位符拼接 launcher.sh 与 base64 编码的 payload.tgz
awk '/^# __PAYLOAD_GOES_HERE__$/ { exit } { print }' "$TEMPLATE" \
  | sed -e "s|__PAYLOAD_SHA256__|$sha|" -e "s|__BUNDLE_VERSION__|$ver|" >"$WORK/part1"
awk 'f { print } /^# __PAYLOAD_GOES_HERE__$/ { f = 1 }' "$TEMPLATE" >"$WORK/part2"
mkdir -p "$(dirname "$OUT")"
{
  cat "$WORK/part1"
  base64 -w 76 "$WORK/payload.tgz"
  cat "$WORK/part2"
} >"$OUT"
chmod 755 "$OUT"

bash -n "$OUT"
[[ $(grep -c "$(printf '\r')" "$OUT") -eq 0 ]] || { echo 'built file contains carriage returns' >&2; exit 1; }
printf 'built %s\n  size:   %s bytes (%s files, payload %s bytes)\n  sha256: %s\n' \
  "$OUT" "$(wc -c <"$OUT")" "$(tar -tzf "$WORK/payload.tgz" | grep -vc '/$')" "$(wc -c <"$WORK/payload.tgz")" \
  "$(sha256sum "$OUT" | awk '{print $1}')"
