# ASTRA_AUDIT_R1 — PASS

**Verdict: PASS — 0 P0 blockers.**

| Item | Verified |
|---|---|
| Branch | `fix/go-agy-high-load-timeout` |
| Audit SHA | `1e7e1622b909d0b69972df1d2ddf9e13c573c08b` |
| Base | `d74150453d7da9dc147e6a6fe38cd497d8d3bba4` |
| Candidate | 1.8.32 / 44 |
| Scope | 12 changed files, 197 insertions, 43 deletions |

## 1. Approved scope

| Requirement | Result | Assessment |
|---|---|---|
| 120-second GO timeout | PASS | Deadline implemented using system uptime. |
| Independent refresh | PASS | Other providers publish without awaiting GO. |
| Retain last successful GO | PASS | Repeated failures preserve values and original success timestamp. |
| Subtle stale indication | PASS | Neutral colors with explicit stale information in panel, tooltip and copied summary. |
| Child scheduling priority | PASS | Both detached task and macOS Process explicitly request `.userInitiated`. |
| Environment and proxy preservation | PASS | Existing allowlist and wrapper invocation remain unchanged. |
| No overlapping GO refreshes | PASS | Main-actor guard remains held through publication. |
| Other lanes and security | PASS | No introduced regression, credential access, secret logging or additional network calls identified. |

## 2. P0 findings

**None.**

The reviewed changes address the verified failure mechanism. I found no production-blocking issue under the supplied grading rules.

## 3. Backlog findings

### B1 — Stale readings lose genuine warning colors

**Grade: Backlog**

`Models.swift:542`, `MenuPanel.swift:566`

A previously critical reading, including 95–100% usage, becomes neutral after a refresh failure. Ordinary stale readings can look identical to fresh readings directly on the menu bar.

This follows the approved non-red presentation requirement. A future improvement could add a small unobtrusive stale indicator directly beside GO.

### B2 — Stale readings can survive quota resets indefinitely

**Grade: Backlog**

`Models.swift:471–483`

Retained readings have no expiry. During a prolonged outage they can survive multiple quota resets.

The original success timestamp remains intact, and recovery clears the stale state correctly. Consider strengthening the age indication after a prolonged outage while retaining the values.

### B3 — Empty and partial results have different retention behavior

**Grade: Backlog**

`UsageStore.swift:393`, `Models.swift:471–483`, `GoogleUsage.swift:169–177`

- An `.empty` result would overwrite retained readings and receive a success timestamp.
- The current production Google source is permanently registered and returns `true` from `hasSession()`, making that fallback unreachable under normal operation.
- A valid weekly-only or current-only response replaces the previous complete lane. The missing period becomes a red dash.

The partial-response behavior follows existing parser semantics and tests. Consider explicitly defining retention per period and requiring a usable Google bucket before recording success.

### B4 — Notification suppression persists across stale recovery

**Grade: Backlog**

`UsageStore.swift:506–522`

Stale GO correctly generates no quota alerts. The previous alert threshold remains recorded, so recovery at the same threshold does not trigger another alert.

This is consistent with existing deduplication behavior, although a lengthy outage could conceal an intervening quota reset.

### B5 — Child-priority verification has limited coverage

**Grade: Backlog**

`GoogleUsage.swift:22–25,53–56`, `GoogleChecks.swift:5–9,251–260`

The implementation explicitly raises both scheduling priorities. Apple documents `Process.qualityOfService` as controlling the default QoS applied to operations executed by the task. [Apple Foundation documentation](https://developer.apple.com/documentation/foundation/process/qualityofservice)

The recorded fake-child probe returned `low-qos=false nice=5`, matching the parent’s nice value. However, the probe accepts unspecified QoS and does not reproduce Mini1’s launchd environment under sustained CPU saturation.

The implementation is appropriate. Actual high-load performance remains unverified.

## 4. Concurrency and process lifecycle

The 120-second timeout exceeds the 90-second refresh cadence, but refreshes do not accumulate.

- `UsageStore.swift:406–423` prevents a second GO invocation while one is active.
- Other providers assemble their results with the latest GO snapshot.
- GO completion updates only its own lane.
- `GoogleUsage.swift:90–106` retains termination, forced-kill escalation and `waitUntilExit()` for the owned child.

For a continuously timing-out query, the expected automatic sequence is approximately:

| Elapsed | Behavior |
|---:|---|
| 0 s | GO starts |
| 90 s | Other lanes refresh, GO skipped |
| 120 s | GO times out, retained readings become stale |
| 180 s | Next automatic GO attempt |

I found no new overlapping-process or snapshot-corruption path during normal operation. Cross-restart child cleanup was not independently exercised.

## 5. Verification evidence

| Check | Result |
|---|---|
| Exact branch, HEAD and parent | Confirmed |
| `git diff --check d741504..1e7e162` | PASS |
| Base offline suite | 321 checks passed |
| Candidate offline suite | 331 checks passed |
| GO refresh component | 3 checks passed |
| Candidate executable and plist | Present, 1.8.32 / 44 |
| Live `agy` | Not run |
| Application launch | Not performed |

The supplied logs document a `swiftc` driver trap and successful fallback compilation using Swift frontend and Clang. Existing SDK macro and `UsageClient` lock warnings are outside this change.

I reviewed the source and existing evidence independently. I did not rerun compilation or tests.

## 6. Final disposition

**PASS. No blocking revision required for this SHA.**

The five backlog findings do not prevent acceptance of this focused fix. Production validation under Mini1’s actual high-load conditions remains outstanding.

---

**Report delivery:** The session is restricted to a read-only filesystem, so I could not create `logs/ASTRA_AUDIT_R1.md`. The complete report is provided above as requested. No files, applications, processes, credentials or network settings were modified.