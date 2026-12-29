#!/bin/bash
# Render the real monitor panel and Settings offscreen, then exercise PanelFit scrolling.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
OUT="${QUOTABAR_MONITOR_PANEL_OUT_DIR:-}"
WORK="$(mktemp -d /private/tmp/quotabar-monitor-panel.XXXXXXXX)"
CACHE_RUN=""
trap 'rm -rf -- "$WORK" ${CACHE_RUN:+"$CACHE_RUN"}' EXIT

CACHE="$WORK/module-cache"
if [[ -n "${QUOTABAR_MODULE_CACHE:-}" ]]; then
  mkdir -p -- "$QUOTABAR_MODULE_CACHE"
  CACHE_PARENT="$(cd -- "$QUOTABAR_MODULE_CACHE" && pwd -P)"
  CACHE_RUN="$(mktemp -d "$CACHE_PARENT/quotabar-monitor-panel.XXXXXXXX")"
  CACHE="$CACHE_RUN"
fi
SDK="${QUOTABAR_SDK:-$(xcrun --sdk macosx --show-sdk-path)}"
TMPDIR="$WORK" swiftc -parse-as-library -D QUOTABAR_COMPONENT_CHECK -target arm64-apple-macos14.0 -sdk "$SDK" -module-cache-path "$CACHE" \
  "$HERE/MonitorPanelCheck.swift" "$ROOT"/QuotaBar/*.swift -lsqlite3 -o "$WORK/check"
"$WORK/check" "$WORK"

if [[ -n "$OUT" ]]; then
  mkdir -p -- "$OUT"
  OUT="$(cd -- "$OUT" && pwd -P)"
  for artifact in check monitors.png settings.png; do
    if [[ -d "$OUT/$artifact" && ! -L "$OUT/$artifact" ]]; then
      printf 'Output path is a directory: %s\n' "$OUT/$artifact" >&2
      exit 1
    fi
    mv -fh -- "$WORK/$artifact" "$OUT/$artifact"
  done
fi
