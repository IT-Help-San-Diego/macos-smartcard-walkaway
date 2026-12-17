# What is verified, how, and what is not

This project locks a screen when a key is pulled. The failure that matters is the silent one: the key is pulled and nothing happens. This page says which parts of "it locks" rest on a machine check, which rest on observation, and which have not been tested at all.

## 1. Machine-checked: the lock decisions (`Sources/WalkAwayCore`)

The decision logic is a pure state machine. It is checked three ways, all run by `swift test` and by CI on every pull request.

**Unit tests** (`Tests/WalkAwayCoreTests/GuardCoreTests.swift`): 26 scenarios, including the two regressions found in v0.2.0 (sleep disarming the guard; a stale retry timer cancelling a pending lock).

**Bounded exhaustive check** (`ExhaustiveTests.swift`): a model with one paired key, one unpaired key, a screen and a clock is driven through every sequence of 17 actions (insert, pull, unreported pull during sleep, sleep, wake, unlock with and without its notification, manual lock, re-scan, spurious insert report, slow certificate publication, and four lengths of waiting) up to a fixed length, from two starting states. After every step four properties are checked:

| | Property |
|---|---|
| S1 | A lock is never requested while the paired key is plugged in. |
| S2 | A lock is never requested unless the paired key had been armed. |
| L1 | If the paired key leaves an armed, unlocked Mac and stays away, the screen ends up locked: within 7 s when awake, or within 7 s of the next wake. |
| L2 | If the paired key is in, readable, and the Mac is awake and unlocked, the guard is armed within 100 s with no further events. |

Result at the time of writing: depth 5 (the CI default), 296,858 states, no violation. Depth 6 (`WALKAWAY_CHECK_DEPTH=6 swift test --filter testEverySequenceUpToDepth`), 3,125,747 states, no violation. A second test runs 3,000 seeded random sequences of up to 60 actions (93,127 steps), no violation.

**The check was itself checked.** Six bugs were planted one at a time (both v0.2.0 regressions among them); the exhaustive test produced a counterexample for each. A check that cannot fail proves nothing.

**Lean 4 model, safety proved for traces of any length** (`lean/WalkAwayCore.lean`, pinned to `leanprover/lean4:v4.33.0`, type-checked in CI; no `sorry`; `#print axioms` reports only Lean's standard `propext`, `Quot.sound` and `Classical.choice`). The file re-states the lock-emitting part of `GuardCore` as a Lean function over traces `List (Event × Env)` and proves:

- `S1_no_lock_while_paired_present_unbounded`: in every state reachable by any sequence of events, when only one key can verify as paired, no step emits a lock while that key is present.
- `S2_unpaired_never_locks_unbounded`: over any trace in which no verification returns `matched`, no lock is emitted.
- `verified_preserves_pendingRemoval`: a verification result, stale or not, never clears a pending removal.

It also contains two **single-scenario lemmas**, which are not liveness proofs:

- `L1_awake_pull_locks`: armed key removed, then its debounce timer fires with the key absent and the screen unlocked: a lock is emitted.
- `L1_unreported_sleep_pull_locks`: armed key, wake, then the wake-settle timer fires with the key absent and unlocked: a lock is emitted.

Both fix the exact two events and allow nothing in between. Liveness under interleaved events (L1 and L2 above) rests on the bounded Swift check only.

Limits of the Lean model as written:

- It is a hand-written model, not extracted from the Swift. Its agreement with `GuardCore.swift` is by reading.
- It leaves out: the re-verification that Swift starts on unlock, re-scan, wake and sleep; clearing an absent key on a retry timer; lock confirmation and its failure state; and time itself (timers are events that may arrive at any moment, which is sound for safety and is why liveness is not provable in it as it stands).
- `retry_preserves_pendingRemoval` and `rescan_preserves_pendingRemoval` are true but say little: those two events do nothing in the model.

### What this does not establish

- The bounded Swift check runs the real `GuardCore.swift`, but only **up to the stated depth**. The Lean proofs cover **all trace lengths**, but only for the two safety properties and only for the Lean model. Neither is a proof that the shipped code satisfies L1 or L2 for all sequences.
- It assumes macOS behaves as modelled: that `TKTokenWatcher` reports insertions, that removals while awake are reported, and that the lock call locks. None of that is checked here.
- L1 excludes one case on purpose: a removal that macOS never reports **while awake**. No event-driven design can see that. The guard only catches unreported removals at wake.

## 2. Compiled and exercised in CI, not behaviour-tested

- The macOS shell (`Sources/SmartCardGuard`) builds on the GitHub macOS runner with warnings treated as errors.
- `--status` with no guard running exits `3` and prints `AGENT_NOT_RUNNING` (asserted in CI).
- `provision-key.sh` refuses to run without `--serial` (asserted in CI).

## 3. Observed on one Mac only

Apple M4 Max, macOS 27.3, YubiKey 5Ci firmware 5.2.6, password-started session:

- Pairing, PIN unlock, pull-to-lock, wake-on-insert and re-arm worked (v0.1/v0.2.0 builds).
- Stock `tokenRemovalAction` logged `returning: 0` on 5 of 5 removals.
- Pull-to-lock took about 0.43–0.45 s in three timed trials.

## 4. Not yet run by anyone

Each line is a claim the code makes that no test or person has confirmed. Cheapest test first.

| Not established | Test |
|---|---|
| The 0.3.0 menu bar, welcome dialog, Check Setup dialog and lock-not-confirmed dialog look and behave as intended | Install the branch; click through the menu; pull the key once |
| The lock state is readable within 3 s of the lock call, so a good lock is never reported as unconfirmed | Pull the key 10 times; the menu's last-lock line should say "confirmed" each time |
| Sleep behaviour on real hardware (reported and unreported removals, dock re-enumeration on wake) | Sleep with the key in, pull it, wake; repeat docked; read the log |
| `provision-key.sh` end to end, including the AES192 branch | Run it on a firmware 5.4+ key (a YubiKey 5C NFC with 5.8) |
| `install.sh` on a Mac that has never had the guard | Fresh user account or a second Mac |
| `--status` when run as root by an MDM agent | `sudo ~/.local/libexec/ithelp-smartcard-guard --status` |
| Stock macOS removal-lock after a smart-card login at the Login Window (the control for section 3) | Log out, log in with the PIN, guard unloaded, pull the key |
| An 8-character FIPS PIN at the macOS login prompt | Pair a FIPS 140-3 key |
| Any Mac other than the one above; any macOS before 27.3 | A second machine |
