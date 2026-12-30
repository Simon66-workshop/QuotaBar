#!/bin/bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
WORK="$(mktemp -d /private/tmp/quotabar-egress-log.XXXXXXXX)"
trap 'rm -rf -- "$WORK"' EXIT

TMPDIR=/tmp swiftc -parse-as-library -target arm64-apple-macos14.0 -module-cache-path "$WORK/module-cache" \
  "$HERE/EgressLogCheck.swift" "$ROOT/QuotaBar/EgressMonitor.swift" "$ROOT/QuotaBar/EgressStatusLog.swift" \
  -o "$WORK/check"
"$WORK/check" "$WORK"
