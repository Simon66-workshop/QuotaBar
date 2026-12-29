#!/bin/bash
# Compile and run the local IOKit sampler without starting QuotaBar.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
OUT="${QUOTABAR_GPU_CHECK_OUT:-${TMPDIR:-/tmp}/quotabar-gpu-check}"
CACHE="${QUOTABAR_MODULE_CACHE:-$(dirname "$OUT")/quotabar-module-cache}"
mkdir -p "$CACHE"
CACHE="$(cd "$CACHE" && pwd -P)"
swiftc -parse-as-library -module-cache-path "$CACHE" \
  "$HERE/GpuCheck.swift" \
  "$HERE/UsageSourcesStub.swift" \
  "$ROOT/QuotaBar/Models.swift" \
  "$ROOT/QuotaBar/GpuMonitor.swift" \
  -framework IOKit -o "$OUT"
"$OUT"
