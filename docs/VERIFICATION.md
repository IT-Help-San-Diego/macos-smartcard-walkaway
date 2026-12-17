# What is verified, how, and what is not

This project locks a screen when a key is pulled. The failure that matters is the silent one: the key is pulled and nothing happens. This page says which parts of "it locks" rest on a machine check, which rest on observation, and which have not been tested at all.

## 1. Machine-checked: the lock decisions (`Sources/WalkAwayCore`)

The decision logic is a pure state machine. It is checked three ways, all run by `swift test` and by CI on every pull request.

**Unit tests** (`Tests/WalkAwayCoreTests/GuardCoreTests.swift`): 27 scenarios, including the two regressions found in v0.2.0 (sleep disarming the guard; a stale retry timer cancelling a pending lock).

**Bounded exhaustive check** (`ExhaustiveTests.swift`): a model with one paired key, one unpaired key, a screen and a clock is driven through every sequence of 17 actions (insert, pull, unreported pull during sleep, sleep, wake, unlock with and without its notification, manual lock, re-scan, spurious insert report, slow certificate publication, and four lengths of waiting) up to a fixed length, from two starting states. After every step four properties are checked:

| | Property |
|---|---|
| S1 | A lock is never requested while the paired key is plugged in. |
| S2 | A lock is never requested unless the paired key had been armed. |
| L1 | If the paired key leaves an armed, unlocked Mac and stays away, the screen ends up locked: within 7 s when awake, or within 7 s of the next wake. |
| L2 | If the paired key is in, readable, and the Mac is awake and unlocked, the guard is armed within 100 s with no further events. |

Result at the time of writing: depth 5 (the CI default), 296,858 states, no violation. Depth 6 (`WALKAWAY_CHECK_DEPTH=6 swift test --filter testEverySequenceUpToDepth`), 3,125,747 states, no violation. A second test runs 3,000 seeded random sequences of up to 60 actions (93,127 steps), no violation.

**The check was itself checked.** Six bugs were planted one at a time (both v0.2.0 regressions among them); the exhaustive test produced a counterexample for each. A check that cannot fail proves nothing.

**Lean 4 model with proofs for traces of any length** (`lean/WalkAwayCore.lean`, pinned to `leanprover/lean4:v4.33.0`). CI type-checks it with no errors or warnings, no `sorry`, and `#print axioms` on 13 theorems showing only Lean's standard `propext`, `Quot.sound` and `Classical.choice`.

The model mirrors `GuardCore.handle` one event at a time, including the order in which generation numbers are handed out. Proved:

| | Theorem | Statement |
|---|---|---|
| S1 | `S1_no_lock_while_paired_key_present` | In every reachable state, when only one key can verify as paired, no step emits a lock while that key is present. |
| S2 | `S2_no_match_no_lock` | Over any trace in which no verification returns `matched`, no lock is emitted. |
| L1a | `pending_removal_has_locking_timer` | In every reachable state, every pending removal has a scheduled timer whose delivery emits a lock if the key is still absent and the screen unlocked. |
| L1b | `owed_lock_is_never_dropped` | If a key is armed or has a pending removal, then over any trace in which it stays absent, the screen stays unlocked and nobody unlocks, either a lock is emitted or the key is still owed one. |
| L1c | `wake_then_settle_locks` | After a wake, the settle timer that the wake schedules emits a lock for any owed key that is absent, even if its removal was never reported. |

L1b is the general form of "a stale retry cannot cancel a pending lock": no event of any kind can.

**The model is tied to the code by replay, not by reading.** `swift test` records 122,388 real `GuardCore.handle` calls over 2,000 seeded random runs (every event kind occurs). `lean --run lean/WalkAwayCore.lean <trace>` replays each call through the Lean `step` function and fails on the first difference in: lock emitted, generation counter, each key's phase, each key's pending removal, and whether a wake is settling. CI runs both halves. Five bugs planted in the Swift core (both v0.2.0 regressions among them) each produced a mismatch.

### What this does not establish

- **That a scheduled timer is delivered.** L1a to L1c say what happens when the timer fires. Delivering it is the macOS shell's job (`Task.sleep`), which is outside the model.
- **L2 for all sequences.** "A present, readable paired key ends up armed" is checked by the bounded Swift search only.
- **Anything about time.** The Lean model has no durations. The 0.4 s, 5 s and 30 s figures are covered by the Swift tests.
- **Agreement beyond the replayed traces.** The replay shows the model and the code agree on those 122,388 calls with two keys. It is evidence, not a proof of equivalence.
- **What macOS does.** That `TKTokenWatcher` reports insertions, that removals while awake are reported, and that the lock call locks.
- **An unreported removal while awake.** No event tells the guard about it. The guard only catches unreported removals at wake.

## 2. Compiled and exercised in CI, not behaviour-tested

- The macOS shell (`Sources/SmartCardGuard`) builds on the GitHub macOS runner with warnings treated as errors.
- `--status` with no guard running exits `3` and prints `AGENT_NOT_RUNNING` (asserted in CI).
- `provision-key.sh` refuses to run without `--serial` (asserted in CI).
- `scripts/test-provision-flow.sh` runs `provision-key.sh` against stand-in versions of `ykman`, `sc_auth`, `security` and the guard and makes 43 checks over 10 situations: a key with certificates is left alone without a flag; `--use-existing-piv` erases nothing; erasing needs the serial typed; only PIV is ever reset; the recovery code is saved and read back before it is set on the key, and is never set if saving fails; AES192 or TDES by firmware; a pairing that never happens is reported as such. This checks the script's decisions. It does not show that the real tools accept the commands.

## 3. Observed on one Mac only

Apple M4 Max, macOS 27.3, YubiKey 5Ci firmware 5.2.6, password-started session:

- Pairing, PIN unlock, pull-to-lock, wake-on-insert and re-arm worked (v0.1/v0.2.0 builds).
- Stock `tokenRemovalAction` logged `returning: 0` on 5 of 5 removals.
- Pull-to-lock took about 0.43–0.45 s in three timed trials.

## 4. Not yet run by anyone

Each line is a claim the code makes that no test or person has confirmed. Cheapest test first.

| Not established | Test |
|---|---|
| The 0.3.0 menu bar, welcome dialog (shown once the guard is armed or no key is in), Check Setup dialog and lock-not-confirmed dialog look and behave as intended | Install the branch; click through the menu; pull the key once |
| The lock is confirmed within 7 s (lock-state key or the system's lock notification), so a good lock is never reported as unconfirmed | Pull the key 10 times; the menu's last-lock line should say "confirmed" each time |
| Sleep behaviour on real hardware (reported and unreported removals, dock re-enumeration on wake) | Sleep with the key in, pull it, wake; repeat docked; read the log |
| `provision-key.sh` against a real key, including the AES192 branch | Run it on a firmware 5.4+ key (a YubiKey 5C NFC with 5.8) |
| `--use-existing-piv` on a key that was set up elsewhere | A key with existing PIV certificates and a known PIN |
| Filing the recovery code: the 1Password command-line save, and the guided route for Apple Passwords and Chrome | Run each choice once and check the entry exists |
| `install.sh` on a Mac that has never had the guard | Fresh user account or a second Mac |
| `--status` when run as root by an MDM agent | `sudo ~/.local/libexec/ithelp-smartcard-guard --status` |
| Stock macOS removal-lock after a smart-card login at the Login Window (the control for section 3) | Log out, log in with the PIN, guard unloaded, pull the key |
| An 8-character FIPS PIN at the macOS login prompt | Pair a FIPS 140-3 key |
| Any Mac other than the one above; any macOS before 27.3 | A second machine |
