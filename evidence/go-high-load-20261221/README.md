# Evidence · QuotaBar 1.8.32 GO under high load

Code commit under review: 1e7e1622b909d0b69972df1d2ddf9e13c573c08b (base d741504 = main 1.8.31).
This evidence folder was added in a later commit that does not change any code.

- diff-d741504..1e7e162.patch — full diff
- WRITE_RESULT.md — Codex (gpt-6.2-sol, high) write report
- ASTRA_AUDIT_R1.md — independent audit (gpt-6.3-astra, read-only, high): PASS, 0 blockers, backlog B1–B5
- baseline-fallback.log — base offline suite: ok 321 checks
- offline-tests.log / coord-offline-tests.log — fix offline suite: ok 331 checks (Codex run / coordinator rerun)
- go-refresh-check.log — GO independent refresh component check: ok 3 GO refresh checks
- candidate-sha256.txt — compile-only candidate hashes (never launched)

Note: bash QuotaBarTests/run.sh fails on this Studio because the swiftc driver traps (SIGTRAP); the same sources were compiled with swift-frontend + clang and the macOS 26.5 SDK.
