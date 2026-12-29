#!/bin/bash
# Default: offline tests. --live checks local counters. --live-egress uses only the local HTTP proxy.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
OUT="${QUOTABAR_MONITOR_CHECK_OUT:-}"
WORK="$(mktemp -d /private/tmp/quotabar-monitor-check.XXXXXXXX)"
CACHE_RUN=""
trap 'rm -rf -- "$WORK" ${CACHE_RUN:+"$CACHE_RUN"}' EXIT

CACHE="$WORK/module-cache"
if [[ -n "${QUOTABAR_MODULE_CACHE:-}" ]]; then
  mkdir -p -- "$QUOTABAR_MODULE_CACHE"
  CACHE_PARENT="$(cd -- "$QUOTABAR_MODULE_CACHE" && pwd -P)"
  CACHE_RUN="$(mktemp -d "$CACHE_PARENT/quotabar-monitor-check.XXXXXXXX")"
  CACHE="$CACHE_RUN"
fi
TMPDIR="$WORK" swiftc -parse-as-library -target arm64-apple-macos14.0 -module-cache-path "$CACHE" \
  "$HERE/MonitorChecks.swift" "$HERE/UsageSourcesStub.swift" "$ROOT/QuotaBar/Models.swift" \
  "$ROOT/QuotaBar/EgressMonitor.swift" "$ROOT/QuotaBar/ProcessMonitor.swift" \
  "$ROOT/QuotaBar/SystemIOMonitor.swift" -o "$WORK/check"
"$WORK/check" "$@"

if [[ -n "$OUT" ]]; then
  mkdir -p -- "$(dirname -- "$OUT")"
  if [[ -d "$OUT" && ! -L "$OUT" ]]; then
    printf 'Output path is a directory: %s\n' "$OUT" >&2
    exit 1
  fi
  mv -fh -- "$WORK/check" "$OUT"
fi
