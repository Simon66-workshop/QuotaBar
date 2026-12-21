# QuotaBar 1.8.32 / 44 · GO under high load

## Branch and commit

- Worktree branch `fix/go-agy-high-load-timeout`, with no upstream.
- Commit SHA unavailable. Branch HEAD is still `d74150453d7da9dc147e6a6fe38cd497d8d3bba4`. The tested changes are in the working tree.
- `git add` failed because the sandbox denied `.git/index.lock`. The approval service rejected the sandbox-exempt local commit request with `approval request failed`. The remaining step is the local commit on this branch.

## Design

- GO uses a 120-second hard deadline, leaving about 44 seconds of margin over the reported 76-second slow sample. The detached fetch and macOS `Process` both use user-initiated QoS. The child still receives only the original named environment allowlist, including the proxy keys. The wrapper, CLI arguments, and `UsageClient` are unchanged.
- GO retains the last successful lane in memory after a process error, timeout, or invalid response. Stale numbers use neutral colors. The GO panel, tooltip, and copied summary show the last successful date and time and the latest failure reason. The values remain available for the rest of the app run even after a long outage. The alert loop skips stale GO. A new success replaces the old values and clears the stale note. A failure before the first success still shows red dashes.
- GO retains its single in-flight slot through publication. Grok, Codex, and Claude publish independently. The command still caps stdout at 1 MiB, discards stderr, gives the child EOF on stdin, and stops only its owned process on timeout.

## Files changed

- `QuotaBar/GoogleUsage.swift`, `QuotaBar/Models.swift`, `QuotaBar/UsageStore.swift`, `QuotaBar/MenuPanel.swift`
- `QuotaBar/Info.plist`, `QuotaBar.xcodeproj/project.pbxproj`, `Start QuotaBar.command`, `Install.txt`, `README.md`
- `QuotaBarTests/GoogleChecks.swift`, `QuotaBarTests/GoogleCheck.swift`, `QuotaBarTests/main.swift`

## Verification

- Base `d741504` passed 321 offline checks. The fix passed 331 offline checks and three additional `UsageStore` refresh checks. The latter hold a fake GO request open, verify the other lanes publish, verify a repeat refresh starts no additional GO query, and verify GO completion preserves the latest other-lane snapshot.
- The old `process failure replaces any old result` assertion was relabeled to cover an isolated error lane without retained values. New snapshot checks cover first failure, process exit, timeout, invalid JSON, repeated failures, day-old stale data, neutral coloring, timestamps, and recovery. The base suite had no 30-second constant assertion. The new one checks 120 seconds.
- A fake child reported neither background nor utility thread QoS and used the same nice value as the test runner. Both used nice 5 in this session. This measured the child's observable scheduling in the offline harness. The allowlist, proxy, stdin, timeout, and output-limit checks passed.
- `git diff --check`, `bash -n 'Start QuotaBar.command'`, and `plutil -lint` on the source plist, project file, and candidate plist passed.

The requested `run.sh` command was attempted on the base and the fix. The `swiftc` driver trapped with SIGTRAP during startup. The same source list and fixture passed using the installed Swift frontend and Clang linker with the macOS 26.5 SDK. The base used `baseline.o` in place of `offline.o` below.

```zsh
BASE='/Volumes/2T扩展盘/Agent文件/QuotaBar-GO高负载修复-20261221'
cd "$BASE/worktree"
export TMPDIR="$BASE/candidate/tmp" TMP="$BASE/candidate/tmp"
export QUOTABAR_TEST_OUT="$BASE/candidate/quotabar-tests"
export QUOTABAR_MODULE_CACHE="$BASE/candidate/module-cache"
CLT=/Library/Developer/CommandLineTools/usr/bin
SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk

bash QuotaBarTests/run.sh
"$CLT/swift-frontend" -frontend -c -whole-module-optimization \
  -target arm64-apple-macos14.0 -sdk "$SDK" -module-cache-path "$QUOTABAR_MODULE_CACHE" \
  QuotaBarTests/{main,UsageSourcesStub,GoogleChecks}.swift \
  QuotaBar/{Models,GoogleUsage,ClaudeUsage,PanelFit}.swift -o "$TMPDIR/offline.o"
"$CLT/clang" -isysroot "$SDK" -arch arm64 -mmacosx-version-min=14 \
  -L "$SDK/usr/lib/swift" "$TMPDIR/offline.o" -o "$QUOTABAR_TEST_OUT"
"$QUOTABAR_TEST_OUT" "$PWD/QuotaBarTests/Fixtures/google-usage.json"

"$CLT/swift-frontend" -frontend -c -parse-as-library -D QUOTABAR_COMPONENT_CHECK \
  -module-name QuotaBarGoogleCheck -whole-module-optimization -target arm64-apple-macos14.0 \
  -sdk "$SDK" -module-cache-path "$BASE/candidate/refresh-module-cache" \
  QuotaBarTests/GoogleCheck.swift QuotaBar/*.swift -o "$TMPDIR/refresh-check.o"
"$CLT/clang" -isysroot "$SDK" -arch arm64 -mmacosx-version-min=14 -L "$SDK/usr/lib/swift" \
  "$TMPDIR/refresh-check.o" -o "$BASE/candidate/quotabar-google-check" \
  -framework AppKit -framework SwiftUI -framework Combine -framework UserNotifications \
  -framework Security -framework CryptoKit -framework IOKit -framework DiskArbitration -lsqlite3
"$BASE/candidate/quotabar-google-check" "$PWD/QuotaBarTests/Fixtures/google-usage.json" \
  "$BASE/candidate" --refresh-offline
```

Logs are `baseline-tests.log`, `baseline-fallback.log`, `offline-tests-swiftc.log`, `offline-tests.log`, `go-refresh-check.log`, and `candidate-build.log` in this directory. The candidate and component builds reported non-fatal SDK macro import warnings and existing `UsageClient` async lock warnings.

## Compile-only candidate

- Bundle `/Volumes/2T扩展盘/Agent文件/QuotaBar-GO高负载修复-20261221/candidate/QuotaBar.app`
- Mach-O arm64 binary `Contents/MacOS/QuotaBar`
- Binary SHA-256 `00b369a4ee8b47bb2555a41f76cf46fc2631f293856c7ad4eb5af3a3ef2b9161`
- Compiled `QuotaBar/*.swift` with `swift-frontend -frontend -c -parse-as-library -O -whole-module-optimization -target arm64-apple-macos14.0` against the macOS 26.5 SDK and linked with the same frameworks as the component command above. The plist is 1.8.32 / 44 with executable `QuotaBar` and identifier `app.quotabar.mac`. The asset catalog only contains metadata and is unused by this compile-only bundle.
- The candidate was never launched. No live agy was run. The installed `/Applications/QuotaBar.app` plist still reads 1.8.31 / 43. There were no installed-app, push, merge, or PR actions.
