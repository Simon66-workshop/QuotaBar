#!/bin/bash
# Compile and run the local Mach sampler without starting QuotaBar.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
OUT="${QUOTABAR_CPU_CHECK_OUT:-${TMPDIR:-/tmp}/quotabar-cpu-check}"
CACHE="${QUOTABAR_MODULE_CACHE:-$(dirname "$OUT")/quotabar-module-cache}"
mkdir -p "$CACHE"
CACHE="$(cd "$CACHE" && pwd -P)"
swiftc -parse-as-library -module-cache-path "$CACHE" \
  "$HERE/CpuCheck.swift" \
  "$HERE/UsageSourcesStub.swift" \
  "$ROOT/QuotaBar/Models.swift" \
  "$ROOT/QuotaBar/CpuMonitor.swift" \
  -framework IOKit -o "$OUT"
"$OUT"
