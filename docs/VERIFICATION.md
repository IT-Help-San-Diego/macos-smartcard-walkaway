# What is verified, how, and what is not

This project locks a screen when a key is pulled. The failure that matters is the silent one: the key is pulled and nothing happens. This page says which parts of "it locks" rest on a machine check, which rest on observation, and which have not been tested at all.

## 1. Machine-checked: the lock decisions (`Sources/WalkAwayCore`)

The decision logic is a pure state machine. It is checked three ways, all run by `swift test` and by CI on every pull request.

**Unit tests** (`Tests/WalkAwayCoreTests/GuardCoreTests.swift`): 27 scenarios, including the two regressions found in v0.2.0 (sleep disarming the guard; a stale retry timer cancelling a pending lock). `ArmedRecheckTests.swift` adds 16 for the re-check of an armed key (section 3f).

**Bounded exhaustive check** (`ExhaustiveTests.swift`): a model with one paired key, one unpaired key, a screen and a clock is driven through every sequence of 18 actions (insert, pull, unreported pull during sleep, sleep, wake, unlock with and without its notification, manual lock, re-scan, spurious insert report, slow certificate publication, un-pairing or re-pairing the key while it is in, and four lengths of waiting) up to a fixed length, from two starting states. After every step five properties are checked:

| | Property |
|---|---|
| S1 | A lock is never requested while the paired key is plugged in. |
| S2 | A lock is never requested unless the paired key had been armed. |
| L1 | If the paired key leaves an armed, unlocked Mac and stays away, the screen ends up locked: within 7 s when awake, or within 7 s of the next wake. |
| L2 | If the paired key is in, readable, and the Mac is awake and unlocked, the guard is armed within 100 s with no further events. |
| L3 | If the key is in, readable, no longer paired, and the Mac is awake and unlocked, the guard is not armed within 100 s with no further events. |

S1, S2 and L1 are about a key the guard armed, whatever happened to its pairing afterwards.

Result at the time of writing (18 actions, 0.4.0): depth 5 (the CI default), 463,675 states, no violation. Depth 6 (`WALKAWAY_CHECK_DEPTH=6 swift test --filter testEverySequenceUpToDepth`), 5,339,881 states, no violation. A second test runs 3,000 seeded random sequences of up to 60 actions (97,691 steps), no violation.

**The check was itself checked.** Six bugs were planted one at a time (both v0.2.0 regressions among them); the exhaustive test produced a counterexample for each. A check that cannot fail proves nothing.

**Lean 4 model with proofs for traces of any length** (`lean/WalkAwayCore.lean`, pinned to `leanprover/lean4:v4.33.0`). CI type-checks it with no errors or warnings, no `sorry`, and `#print axioms` on 23 theorems showing only Lean's standard `propext`, `Quot.sound` and `Classical.choice`.

The model mirrors `GuardCore.handle` one event at a time, including the order in which generation numbers are handed out. Proved:

| | Theorem | Statement |
|---|---|---|
| S1 | `S1_no_lock_while_paired_key_present` | In every reachable state, when only one key can verify as paired, no step emits a lock while that key is present. |
| S2 | `S2_no_match_no_lock` | Over any trace in which no verification returns `matched`, no lock is emitted. |
| L1a | `pending_removal_has_locking_timer` | In every reachable state, every pending removal has a scheduled timer whose delivery emits a lock if the key is still absent and the screen unlocked. |
| L1b | `owed_lock_is_never_dropped` | If a key is armed or has a pending removal, then over any trace in which it stays absent, the screen stays unlocked and nobody unlocks, either a lock is emitted or the key is still owed one. |
| L1c | `wake_then_settle_locks` | After a wake, the settle timer that the wake schedules emits a lock for any owed key that is absent, even if its removal was never reported. |
| L2a | `matched_answer_arms` | In any state, an answer of "matched" to a present key's current check arms it, whatever the guard had concluded about it before. |
| L2b | `known_key_arms_while_unreadable` | A key already verified in this session arms even when its certificates cannot be read (re-insertion at the lock screen). |
| L2c | `stale_answer_changes_nothing` | An answer to an earlier check of a key leaves the state exactly as it was. |
| L2d | `recheck_covers_every_present_key` | After start, an unlock, or a re-scan (what the 30 s recheck delivers), every present key is armed or has a check in progress. No present key is left in a dead end. |
| R1 | `recheck_disarms_on_second_unmatched` | An armed, present key whose current re-check gets a second answer in a row of "read, and not paired" is disarmed, and is no longer remembered as paired. |
| R2 | `recheck_first_unmatched_keeps_armed` | The first such answer leaves it armed. |
| R3 | `recheck_other_answers_keep_armed` | An answer of "matched" or "unreadable" never disarms an armed key. |
| R4 | `recheck_ignores_absent_or_stale` | An answer about an armed key that is absent, or to a re-check that has been superseded, leaves the state exactly as it was. |
| R5 | `recheck_never_locks_or_touches_pending` | No answer to any check emits a lock, changes a pending removal, or changes the lock timers. |
| R6 | `armed_lost_only_for_a_stated_reason` | Over any single event, an armed key is still armed afterwards unless: its removal was reported; it was absent when a wake settled or the screen was unlocked; the guard was started; or R1 applied. |

L1b is the general form of "a stale retry cannot cancel a pending lock": no event of any kind can. R5 and R6 say the same of the re-check: it can take `Armed` away from a key that is plugged in, and it can do nothing else to the lock.

**The model is tied to the code by replay, not by reading.** `swift test` records 137,105 real `GuardCore.handle` calls over 2,008 runs: 2,000 seeded random ones (every event kind occurs; the re-check disarms an armed key 184 times) and 8 scripted ones that put the re-check's rarer orderings in the trace on purpose. `lean --run lean/WalkAwayCore.lean <trace>` replays each call through the Lean `step` function and fails on the first difference in: lock emitted, generation counter, each key's phase, each key's pending removal, and whether a wake is settling. CI runs both halves. Five bugs planted in the Swift core (both v0.2.0 regressions among them) each produced a mismatch. For the re-check, eight more were planted one at a time (three answers needed instead of two; a match that does not clear the count; "unreadable" clearing the count; an answer about an absent key counting; a stale answer accepted; a disarm that still remembers the key as paired; a re-scan that forgets the count; and, in the model, a re-scan that hands out no new generation) and each produced a mismatch. The scripted runs exist because the random ones were not enough: with only the random runs, "a match that does not clear the count" (planted in the model) and "an answer about an absent key counting" both replayed clean.

### What this does not establish

- **That a scheduled timer is delivered.** L1a to L1c say what happens when the timer fires. Delivering it is the macOS shell's job (`Task.sleep`), which is outside the model.
- **L2 as a timed, end-to-end statement.** "A present, readable paired key is armed within 100 s" is checked by the bounded Swift search only. Lean proves the pieces that need no clock (L2a to L2d). It does not prove that a check's answer arrives or that the recheck timer fires, because the model does not track verification requests or those timers. Two planted model bugs (a recheck that skips keys judged unpaired; a matched answer that does not arm) each broke a proof.
- **Anything about time.** The Lean model has no durations. The 0.4 s, 5 s and 30 s figures are covered by the Swift tests.
- **That macOS's answer to a check is right.** The re-check believes what it reads. Two wrong "not paired" answers in a row disarm a paired key (the menu then says so).
- **Agreement beyond the replayed traces.** The replay shows the model and the code agree on those 137,105 calls with two keys. It is evidence, not a proof of equivalence.
- **What macOS does.** That `TKTokenWatcher` reports insertions, that removals while awake are reported, and that the lock call locks.
- **An unreported removal while awake.** No event tells the guard about it. The guard only catches unreported removals at wake.

## 2. Compiled and exercised in CI, not behaviour-tested

- The macOS shell (`Sources/SmartCardGuard`) builds on the GitHub macOS runner with warnings treated as errors.
- `--status` with no guard running exits `3` and prints `AGENT_NOT_RUNNING` (asserted in CI).
- `provision-key.sh` refuses to run without `--serial` (asserted in CI).
- `scripts/test-provision-flow.sh` runs `provision-key.sh` against stand-in versions of `ykman`, `sc_auth`, `security` and the guard and makes 174 checks over 28 situations: a key with certificates is left alone without a flag; `--use-existing-piv` erases nothing; erasing needs the serial typed; only PIV is ever reset; the recovery code is saved and read back before it is set on the key, and is never set if saving fails; AES192 or TDES by firmware; a pairing that never happens is reported as such; when macOS still shows the key's old certificates the smart-card service is restarted before pairing, and pairing is not attempted if that does not help. This checks the script's decisions. It does not show that the real tools accept the commands.

## 3. Observed on one Mac only

Apple M4 Max, macOS 27.3, YubiKey 5Ci firmware 5.2.6, password-started session:

- Pairing, PIN unlock, pull-to-lock, wake-on-insert and re-arm worked (v0.1/v0.2.0 builds).
- Stock `tokenRemovalAction` logged `returning: 0` on 5 of 5 removals.
- Pull-to-lock took about 0.43–0.45 s in three timed trials.

**First real run of the 0.3.0 branch (commit `65943f0`, 17 Dec 2026), one run:**

- `provision-key.sh --wipe-existing-piv` ran every step against the real key: PIV reset, recovery code saved then set, PIN-protected management key (TDES branch), keys and certificates in 9a and 9d, PIN change, guard build and install.
- **It then failed to pair.** macOS reported "SmartCard pairing failed … OSStatus error -67808 - RSA signature verification failed, no match". `sc_auth identities` still listed the key's *previous* certificate hashes under the previous token ID: macOS had not re-read the key after it was wiped and re-provisioned. The script reported "NOT PAIRED YET", which was true.
- After unplugging the key, `sudo killall ctkd`, and replugging, macOS showed a new token ID and the new hashes, pairing succeeded, and the guard reported `ARMED`. Whether unplug and replug alone would have been enough was not tested.
- The typed-serial check stopped a stray `)` (left over from a pasted command block that the shell rejected) from being taken as confirmation: "That does not match (')'). Nothing was changed."
- The menu bar showed `Checking` while the key was unpaired.
- The four pairing dialogs and their wording were captured in screenshots and are now quoted in the script and the README.

**Second session on the same Mac, same day (guard log and terminal output read directly):**

- Three walk-away locks in all were requested and confirmed across three builds (the third is described under the defect below). For the first two: two walk-away locks were requested and confirmed by the screen's own lock state: one on the build from `65943f0`, one on the build from `eba0127`. From the removal being reported to the lock request took 0.467 s and 0.456 s; to "screen reports locked", 0.602 s and 0.605 s.
- Three removals while the screen was already locked each logged "Lock wanted ... but the screen is already locked", and each re-insertion re-armed. The owner reports that re-inserting woke the display onto the PIN prompt.
- Re-insertion at the lock screen twice logged "certificates not readable yet (Security status -25300)" and the guard armed from its earlier check of the same token, as designed.
- `install.sh` ran three times and each ended `ARMED`.
- Recovery-code filing through Apple Passwords was done twice, the second time with the private clipboard copy (`--copy-secret`); the owner reports the paste worked. Whether a clipboard-history app or another device saw it was not checked.
- **A defect was visible in the log:** the Swift runtime printed "data race detected: @MainActor function ... was not called on the main thread" at every key insertion and removal. CryptoTokenKit calls those handlers off the main thread. Both locks still happened. The handlers are now marked `@Sendable`. On the build from `d54c8e3` the next log shows one removal (lock requested 0.449 s later, confirmed at 0.586 s) and one re-insertion with no such warning. That is one of each, not a soak test.
- **Not exercised:** the sleep path. The log of that build did not record sleep or wake, so it cannot show whether the Mac actually slept; in any case macOS had already locked the screen before the key was pulled, so the guard's own "key gone after wake" lock was never needed. Sleep and wake are now logged.

Added afterwards (same day) and likewise **not yet run on the Mac** unless listed above: saving the recovery code to the keychain through `security -i` (standard input) instead of a command-line argument, with a fallback that says so; filing in 1Password through `op item create -` with a read-back; and the guard's `--copy-secret` option. The flow test checks, against stand-ins, that the code never appears in the arguments of `security` or `op`. CI checks on a real macOS runner that `--copy-secret` puts text on the clipboard. Nothing checks that clipboard-history apps or Universal Clipboard actually skip it, or that the real `security -i` and the real `op` accept what the script sends. The `ykman` step still takes the code as an argument; see [`THREAT-MODEL.md`](THREAT-MODEL.md).

Fixed in response, and covered by the flow test but **not yet re-run on the Mac**: the unplug/replug step with a check that macOS sees the new certificate, the service restart when it does not, the dialog-by-dialog walkthrough, discarding typed-ahead input before each question, and a single yes/no for filing the recovery code.

## 3a. Independent review of this branch (17 Dec 2026)

A second agent (Hermes, run by the owner on the same Mac) was asked to attack the branch at `dc47b00`. Its report is relayed here; the author of this branch did not re-run its hardware checks.

**Two defects found, both fixed afterwards:**

- **Pairing success was counted, not matched.** `provision-key.sh` decided "paired" by whether the number of pairings on the account went up, and where another smart card was already paired it could say "you are done" without this key being paired at all. It now looks for this key's own identity hash among the account's pairings, says so when the key is already paired, and reports "cannot confirm" when it cannot work the identity out. Five flow-test situations cover it; putting the old counting logic back fails three checks.
- **Uninstall guidance removed every pairing.** `uninstall.sh` suggested `sc_auth unpair -u <user>`, which per `sc_auth help` un-pairs all of the user's smart cards. It now shows how to remove one by hash and says what the unscoped form does.

**Reported by the reviewer as checked on the real Mac (relayed, not re-run here):** `security -i` accepts the keychain save on standard input and the code reads back; the identity hash this script computes (SHA-1 of the PKCS#1 RSA public key) is identical to what `sc_auth` shows for the live key, with both the system LibreSSL and Homebrew OpenSSL; `--copy-secret` puts the text on the clipboard with the concealed marker; no other off-main-thread handlers were found; the headline test numbers in this document reproduce.

**Reported as not checked:** the 1Password route (`op` not installed), whether clipboard-history apps honour the marker, a firmware 5.4+ key, and a full wipe and re-pair with the fixed script.

The reviewer also pointed out that a clean run on a Mac with no other pairing cannot exercise the first defect, so that fix rests on the flow test alone.

**Found by the owner during the clean-run teardown, same day:** with the paired key plugged in, `sudo` asked `Enter PIN for 'Certificate For PIV Authentication (<user> macOS Login)':`. It wanted the YubiKey PIN, but the certificate name this project had chosen made it read like a request for the login password, and a wrong entry costs one of three PIN tries. He stopped and asked before typing. The certificates are now named `<user> YubiKey <serial>` and `<user> YubiKey <serial> key management`, and the set-up script, the uninstall script and the README say what `sudo` asks for with the key in and out. That `sudo` uses the card's PIN when a paired card is present is this project's reading of the prompt, not something it has checked against Apple's documentation.

**Clean run on the same Mac at `98cabdf` (uninstall, unpair by hash, wipe, set up), terminal output read directly:**

- All eight steps ran. The keychain save took the standard-input route (no fallback message). Unplugging and replugging alone was enough for macOS to show the new certificate; the smart-card service did not need restarting. One run.
- Pairing was detected by this key's identity hash.
- **A defect was visible in the output:** the script printed "Paired." and "Try it now: pull the key and the screen locks" directly above the guard's own status, `UNARMED_KEY_NOT_PAIRED`. The script asked the guard four seconds after pairing; the guard had stopped its fast polling by then and re-checks every 30 s. For up to half a minute the script's instruction was false. The script now waits for the guard to report `ARMED` before saying "try it now", and says plainly when it has not armed.
- The script also printed "If no dialog appeared..." although pairing went through, because `sc_auth pairing_ui -f` returned a non-zero status. Why it does is not known. The hint is now printed as a hint, not as a failure.
- The guard log for the run confirms the cause: started with no pairing; logged "not paired ... checking again every 30 s" 128 s after starting (its fast polling had run out while the dialogs were open); armed 32 s later on the 30 s recheck.
- The first pull after that locked: request 0.474 s after the removal was reported, screen reported locked at 0.604 s. `--status` then showed `ARMED`, `last_lock_confirmed: true`. That is the fourth confirmed lock on this Mac and the first after a clean install.
- That session's log has two removals and two insertions with no threading warning (three of each in total since the fix).
- `sc_auth identities` shows the new certificate names (`<user> YubiKey 14421404`, and `... key management`).
- Screenshots of the run were read: the menu bar showed `Checking`, then `Unarmed` during pairing, and the welcome dialog appeared once armed. The dialog's icon was a generic folder; it is now a shield (compiled in CI, not yet seen on screen).

**First-timer review of that clean run, and the owner's proposal for a guided start (same day).** Changed in response, covered by the flow test, **not yet run on the Mac**:

- Run with no options, the script finds the key, says in plain words what is on its smart-card side, and where it is already in use asks keep, erase or stop before anything changes. No answer, or "stop", changes nothing. The flags still work.
- The 40 lines of key internals are replaced by a short summary (`--verbose` shows the rest); `ykman`'s own messages during steps 1 to 4 are hidden, including its "default PIN 123456" notice.
- The installer no longer prints "DONE" at step 7 of 8.
- The pairing text says the dialogs can overlap or be skipped and to go by each title.
- After pairing, the guard is restarted (`launchctl kickstart`) so it arms at once; the wait for `ARMED` remains as the backstop. Whether the restart works as intended on a real Mac is untested.
- The run ends with one closing card: the key, how to unlock, where the recovery code is, the guard's state, then "try it now".
- The script says when 1Password's command-line tool is missing, and `uninstall.sh` prints the unpair command with each paired hash filled in.

The flow test cannot see whether the real `ykman` still prints anything after its standard output is hidden; its stand-in prints nothing either way.

**Restart and Login Items (same day), from reading Apple's and Yubico's documentation and reports by others. Nothing in this paragraph has been run on the Mac:**

- The installer now uses `launchctl bootout`, `enable` and `bootstrap` in place of the legacy `load -w`, waits for the old copy to go, retries, falls back to `load -w`, and reports macOS's own error text. `scripts/test-install-flow.sh` made 24 checks over 6 situations at that point, against a stand-in `launchctl`: accepted, slow to stop, refused then accepted the old way, refused outright, previously switched off, and run as a step of set-up. Three planted bugs were each caught. What the real `launchctl` does in each case is not tested.
- `--status` reported `installed` and `startup_switch` (since renamed and reworked, see below), and worded the not-running case three ways: not installed, switched off, or installed but not running (check Login Items). The reader for `launchctl print-disabled` output is unit-tested against both spellings that have shipped; whether a switch flipped in System Settings shows up in that output on macOS 27 is not known, and reports by others describe a second mechanism that it would not show.
- The closing card, the welcome dialog and the README say what the first login after a restart asks for. That the first login wants the password and not Touch ID is Apple's documented rule. That a plugged-in key turns the box into a PIN box is documented by Yubico. Whether the PIN is accepted there on this Mac has not been tried.

**Restart and off-switch tests on the same Mac at `9e452bb` (terminal output and screenshots read directly):**

- After a login the guard was running 3 s later and `ARMED` 1 s after that, twice (20:09 and 20:18 local). The owner reports one restart and three log-outs in all, with the key plugged in throughout.
- **The owner reports that after the restart, and at every login, the box said PIN and took the YubiKey PIN**; he had "not seen password in a while". This project's first wording, "the first login wants your Mac login password", was wrong for a plugged-in key and has been corrected. Relayed by the owner; no screenshot of the login window exists. With the key out: not tried.
- With `ithelp-smartcard-guard` switched off in Login Items: the Settings row read "Not running in background" and the shield was gone from the menu bar within seconds, before any log-out. After logging out and in, `--status` said `AGENT_NOT_RUNNING`, `installed: true`, exit 3.
- **The switched-off state was not visible to launchd's list:** the same output said `startup_switch: on`. So on macOS 27.3 this switch is the Background Task Management kind that `launchctl print-disabled` does not show. The field has been renamed `launchd_disabled` so it cannot be read as "the Login Items switch is on", and the not-running message now puts Login Items first.
- Switched back on: the row read "Running in background" and the shield returned within seconds, before any log-out. After the next login, `ARMED`.
- One run of each.
- `sfltool dumpbtm` listed the guard with `Disposition: [enabled, allowed, not notified]` when the switch was on. See the next two entries for what happened when this project started calling it.

**The installer overrode the off switch, and then asked for administrator rights (found by the owner, same Mac, at `e6918f7` and `c1d5a92`; terminal output and screenshots read directly):**

- With `ithelp-smartcard-guard` switched OFF in Login Items, the owner ran `install.sh` at `e6918f7`. It ended `DONE. The guard is running and ARMED` and said nothing about the switch. Afterwards System Settings showed the switch still OFF with "Running in background" under it. So asking launchd to start the job gets round the switch for the current login. That is a defect: the README said this project does not turn the guard back on by itself.
- With the switch OFF, `sfltool dumpbtm` listed the guard as `Disposition: [enabled, disallowed, notified] (0x9)`. The first word stays `enabled`; the second changes from `allowed` to `disallowed`. The `[disabled, ...]` spelling that this project had taken from other people's reports is not what this Mac prints, so the reader added at `cf82797` and the installer check added at `c1d5a92` both read "on", and the installer at `c1d5a92` started the switched-off guard a second time.
- **`sfltool dumpbtm` asks for administrator rights.** Called from the installer and from `--status`, it put up "Allow administrator access for "sfltool"? This will allow "sfltool" to access and modify your data, files, and settings on this Mac. Touch ID or enter your PIN to continue", once per call, three times in one install. The prompt that appeared and vanished at `e6918f7` was the same thing, cut off by this project's own 3-second limit. A security tool must not train people to approve that prompt. This is also why the command never answered on the CI machine.
- **Changed in response:** nothing in the product calls `sfltool` any more (CI and the installer test both fail if it comes back). The reader for its output and its eight tests are removed. `install.sh` no longer tries to read the switch. It uses what it can see without privileges: the guard is kept alive, so if its start-up file is installed and launchd does not have it loaded, macOS or the person stopped it. In that case the installer starts nothing, says the usual reason is the Login Items switch, and waits up to two minutes for the person to switch it on; if the guard does not come back it stops and changes nothing. The automatic `launchctl enable` is gone too. `--status` reports `launchd_loaded`.
- `scripts/test-install-flow.sh`: 39 checks over 10 situations against stand-ins. Three planted bugs were each caught, including the override itself and a call to `sfltool`.
- **Not covered:** a guard that is running although its switch is off, which is the state those two installer runs left behind. Nothing this project is willing to run can see that. It ends at the next log-out, after which the guard is not loaded and the installer's check applies.
- **Run on the Mac at `9ef8a86` (terminal output and screenshots read directly):**
  - With the switch OFF and the guard still running from the earlier buggy run, `install.sh` did an ordinary install and ended `ARMED`. This is the documented gap: a guard already running with its switch off cannot be seen.
  - After logging out and in with the switch OFF, System Settings showed "Not running in background" and the shield was absent from the menu bar. So the switch does win at the next login; the earlier override lasted only for that login session.
  - `install.sh` then printed "The walk-away guard is installed, but macOS is not running it", pointed at Login Items with the "not in the top list, scroll down" hint, and waited. When the owner switched the guard on, it printed "It is running again. Carrying on." and finished `ARMED`.
  - No administrator or Touch ID prompt appeared during these runs (the owner's statement; none is visible in the screenshots either).
  - A screenshot of the login window after the log-out shows the field labelled `PIN` with the line "Your PIN is required to enable Touch ID", key plugged in. That is the first direct evidence here of what the login window asks for; it was a log-out, not a restart.
  - One run.

## 3b. Second independent review (17 Dec 2026, at `e17a654`)

The same second agent (Hermes, this time on a local model, run by the owner on the same Mac) reviewed the branch at `e17a654` against a written brief (`docs/REVIEW-BRIEF.md`, removed before release; it is in the history up to `c4ecc57`). Its report is relayed. It says it changed nothing and ran only read-only commands. Its builds, test runs, link checks and live readings were not re-run by the author of this branch.

All four findings were checked against the code by reading the lines named, and all four were confirmed. None was reproduced on a Mac: each fix below is checked against stand-ins only.

1. **`install.sh` could install over an earlier copy that would not stop, then report the earlier copy's status as the new one's.** Confirmed by reading. Fixed: if the earlier copy is still loaded after the wait, the installer stops and installs nothing.
2. **The older start-up command was run as `launchctl load -w`, and `-w` clears a `launchctl disable`.** Confirmed by reading. The reviewer's trigger needed `print-disabled` to fail once. Reading further gave a more ordinary one, not in the report and not tested on a Mac: `launchctl disable` leaves a running guard loaded until the next login, the installer only looked for a disable when the guard was *not* loaded, and a disabled job is expected to refuse `bootstrap`, which leads to the `-w` fallback. Fixed three ways: a disable now stops the installer before anything is touched, whether or not the guard is loaded; it is looked for again before the fallback; and the fallback no longer passes `-w`.
3. **Check Setup and the installer gave different remedies for the same reading.** Confirmed by reading. When `launchctl print-disabled` lists the guard as disabled, the installer and `--status` gave `launchctl enable ...` and the Check Setup window said to flip the Login Items switch. The reviewer could not tell from code which is right. The runs in section 3 settle it for this Mac: with the Login Items switch off, launchd still listed the guard as enabled, so a "disabled" reading is a launchctl disable and the Login Items advice was wrong. Fixed: all three now take the command from one function (`launchdEnableCommand`), and Check Setup says the Login Items switch does not undo it. Measured on one Mac, one macOS version.
4. **`provision-key.sh` quit the Yubico Authenticator app without saying so.** Confirmed by reading. Fixed: it asks whether the app is open, and only then says it is closing it and closes it. That `application "..." is running` asks without starting the app is standard AppleScript behaviour and was not tested on a Mac.

Checks after the fixes: 37 Swift tests pass; `test-install-flow.sh` 57 checks over 13 situations; `test-provision-flow.sh` 174 checks over 28 situations. The new checks were run against the scripts as they stood at `e17a654` and failed there (17 installer checks, 2 provisioning checks), and putting `-w` back alone fails one.

**Run on the Mac at `7a29eee` (the owner's report; no terminal output was sent):** `git pull` and `./scripts/install.sh` with the key plugged in ended `ARMED`. That is the ordinary-update path only. None of the four fixed situations was exercised.

**About the test set-up (the owner's statement):** the key is not plugged into the Mac directly. It goes through an OWC dock and a long USB-C extension cable, and has done throughout. Every lock time in this document was therefore measured through that path. No run has been made with the key directly in the Mac, or through a KVM switch.

**Not established:** any of these four on real hardware; whether a disabled job really refuses `bootstrap` on macOS 27.3; what `kickstart -k` does to a disabled, loaded job (the reviewer's open item).

## 3c. Guided start with nothing erased, on the Mac at `85888f8` (17 Dec 2026)

Terminal output and screenshots read directly. One run. The key went through the OWC dock and extension cable as before.

- `sc_auth list` showed one pairing, `253E1675...`. `sudo sc_auth unpair -u <user> -h <that hash>` asked `Enter PIN for 'Certificate For PIV Authentication (careybalboa YubiKey 14421404)'` and printed nothing more. `sc_auth list` then printed nothing.
- **The guard went on saying Armed.** A screenshot 1 to 2 minutes after the un-pair shows the menu reading "Armed. Pull your key to lock. Your paired key is plugged in." The instructions given to the owner said the icon would change within 30 seconds. That was the author's mistake: the 30-second re-check applies only to a key that is not armed. An armed key is not re-checked. Now listed as known weakness 11 in `THREAT-MODEL.md`.
- `./scripts/provision-key.sh` with no options found the key by itself, listed the two certificates with the date they were made, and asked keep, erase or stop. The owner typed `1`. Nothing was erased, and no serial had to be typed.
- The nested installer printed bullets, not numbered steps, and ended "The guard is running. It arms once the key is paired". During the pairing step the menu bar showed an hourglass and the word `Checking` (screenshot). So the restarted guard did re-check the key and stopped claiming Armed.
- The pairing dialogs were completed. The script printed `Paired.`, `Waiting for the guard to arm...`, `Armed.`, then the card headed `YOU ARE SET UP` with `Guard: ARMED`. From starting the command to the prompt returning took about three minutes by the terminal's clock (23:10 to 23:13), dialogs included. The time from pairing to armed was not measured.
- Pull test: the guard's menu and its Check Setup window both show "Last walk-away lock: 11:14 PM, confirmed."
- The Check Setup window shows a shield-with-lock icon, not the generic folder seen earlier. All four lines in it had a tick.
- **Not shown by this run:** the erase path of the guided start; the Yubico Authenticator notice (nothing about it was printed, so the app was presumably not open); the four fixes in section 3b in the situations they were written for.

**Changed afterwards, at the owner's request (he has low vision and could not pick the icon out of a full menu bar):** the menu-bar icon is larger and heavier, and coloured by state: green when armed, amber when a key is in but the guard is not armed or a lock is under way, red when the lock cannot be relied on, and uncoloured when no paired key is in. Three tests fix the rule that green means armed and nothing else. The drawing code runs only on macOS and has not been seen on a screen yet.

**Seen on the Mac at `99b612c` (screenshot read directly):** the shield is green and larger than before. The owner's judgement, next to a neighbouring menu-bar item that fills its space with text: still too small to find. He also reports that pulling the key and plugging it back in "within ten seconds", while the screens were going dark, left the screens dark; a later pull and re-plug behaved normally. The guard's log for that moment has not been read, so the cause is not known.

**Changed in response to the first point:** every state now shows a word beside the icon, in bold and in the icon's colour: `Armed`, `No key`, `Checking`, `Locking`, `Unarmed`, `Lock off`, `Check lock`. The words live in the core with tests that every state has one and only the armed state says `Armed`. Not yet seen on a screen.

**Seen on the Mac at `6318714` (screenshot read directly):** the menu bar shows the green shield and the word `Armed` in bold green. The owner's judgement: better, but the icon is still smaller than neighbouring apps' icons, which fill the bar's height.

**The dark screens after a fast re-plug, from the guard's log (pasted by the owner, read directly; times are UTC):**

| Pull, lock confirmed | Key back in | Gap | Screens |
|---|---|---|---|
| 07:23:10.68 | 07:23:15.54 | 4.9 s | stayed dark (owner's report) |
| already locked, pulled 07:23:30.79 | 07:23:38.54 | 7.7 s after the pull | came back (owner's report) |

In both cases the guard logged `ARMED ... (verified earlier in this session)`, so it saw the key return and armed. What it did about the display is not in the log: the wake request was never logged. So the cause is inferred, not measured: a wake request made while the monitors are still powering down is lost. Two cases are not enough to put a number on "too fast".

**Changed in response:** the wake request is now logged, and the guard looks again 2 s and 5 s later and asks again if the screen is still locked and the main display is still asleep. The menu-bar icon is drawn as tall as the bar allows, two-part symbols get a solid coloured body with a white mark, the word is larger, and the item is outlined in the state colour. None of this has been seen on a screen; the drawing and wake code compile only on macOS.

**Seen on the Mac at `cc969fb` (screenshot and guard log read directly):**

- The menu-bar item is a rounded green outline holding a solid green shield with a white lock and the word `Armed` in bold green. It is about as tall as the neighbouring apps' icons.
- Two pull-and-re-plug tries. The key came back 7.3 s and 7.6 s after the lock was confirmed. Both times the log shows `Asked macOS to wake the display so the unlock prompt shows.`, and the owner reports the screens came back both times.
- **Not shown:** the repeat of the wake request. Neither try logged "still dark", so the first request was enough, and neither gap was as short as the 4.9 s case that failed earlier. That failure has not been reproduced, so the fix for it is untested.
- Only the armed state was seen. The amber, red and uncoloured states of the new drawing have not been seen on a screen.

**The fast re-plug, reproduced on the Mac at `cc969fb` (guard log pasted by the owner, read directly):**

| Lock confirmed | Key back in | Gap | First wake request | Still dark at 2 s | Still dark at 5 s |
|---|---|---|---|---|---|
| 07:48:48.76 | 07:48:51.33 | 2.6 s | logged | no line | logged, asked again |
| 07:49:26.47 | 07:49:28.67 | 2.2 s | logged | no line | logged, asked again |

The owner reports the screens came back both times. So the first request was lost, the main display was not yet reported asleep 2 s after it, it was asleep at 5 s, and the request made then worked. That supports the earlier inference and puts the recovery at about 5 s after the key goes back in. Two cases. Whether the screens would have come back without the repeat was not tested in this run; the earlier 4.9 s case, without the repeat, stayed dark. A third look at 9 s was added afterwards in case a display takes longer to finish going dark; not tested.

**Added at the owner's request:** "Quit Walk-Away Guard…" in the menu. It asks first and says that pulling the key will not lock while the guard is quit. The start-up file now tells launchd to restart the guard after a failure but not after a clean exit (`KeepAlive` with `SuccessfulExit` false, per Apple's `launchd.plist` man page), so a quit lasts until the next login. `--status` reports a quit as such and gives the command to start it. The installer test checks the start-up file. The menu item, the dialog and what launchd does after the quit have not been run on a Mac.

**Quit, run on the Mac at `a428c58` (status output pasted by the owner and two screenshots, read directly; the rest is the owner's statement):**

- The guard was quit from its menu at 07:58:16 UTC. A screenshot two seconds later shows the menu bar without it.
- `--status` then printed `state: AGENT_NOT_RUNNING`, "The walk-away guard was quit from its menu (2026-12-18T07:58:16Z). Pulling the key will NOT lock this Mac...", the `launchctl kickstart` command, `launchd_loaded: yes`, and exited 3.
- The owner states the guard did not come back by itself, and came back when he ran the `launchctl kickstart` line. A screenshot 42 s after the quit shows the green `Armed` item again.
- **Not shown:** the Quit dialog itself (no screenshot of it); how long a quit lasts beyond those 42 s; that the guard starts by itself at the next login after a quit. One run.

**A defect found by a failing CI run (`01c9e74`, 17 Dec 2026).** One installer check failed in CI after passing three times with the same code. The cause was in `install.sh`, not the test: `launchctl print-disabled ... | grep -q` under `set -o pipefail`. `grep -q` stops reading at the first match; if `launchctl` is still writing, it is killed, the pipeline counts as failed, and the installer reads that as "not disabled". So a guard disabled with `launchctl` could be missed, depending on timing. Fixed by collecting the output before searching it, in `install.sh` and in three places in `provision-key.sh` that had the same shape (two of them decide whether a key is paired). The test stand-in now prints a long list after the match; with that, the old form fails 13 checks on every run instead of occasionally. Not reproduced on a Mac. The failed run is left in the history.

## 3d. After the 0.3.0 release (18 Dec 2026)

- **Merge-day install.** The owner merged pull request #1 with a signed merge commit (`17040b7`), pushed a signed tag `v0.3.0`, and ran `install.sh` on `main`. It printed `Installed ithelp-smartcard-guard 0.3.0` and ended `ARMED` (terminal output read directly). GitHub reports the merge commit and the tag as verified (read through its API).
- **Menu-bar item redrawn.** The owner judged the released item (bold word, full-strength green, thick outline) too loud beside other apps' icons, and chose a quieter design from a board of options: a ring in the state's colour around the symbol, with the word in the menu bar's own text colour. Same size as before. The ring colours are muted and differ for dark and light menu bars. The choice between the two is made when the item is redrawn, so a change of wallpaper may not show until the next state change. Drawn without being seen; compiles only on macOS.
- **First look on the Mac at `7e76312` (screenshot read directly): the ring showed, the word showed in white, and the symbol inside the ring was missing.** The ring was the darker green meant for light menu bars. So the guard had judged the bar to be light, and drew the symbol in black on a black bar. The button's reported appearance cannot be trusted here. Changed: the symbol is now a template image that macOS colours itself, as it does the word; the ring is a separate layer in one mid-tone per state that does not depend on knowing the bar's colour. Not yet seen.
- **Second look, at `e3cfee3` (screenshot read directly):** a white shield-with-lock sits centred inside a green ring, followed by `Armed` in white. The owner's judgement: good, except the word, which looks plainer than the neighbouring items. Changed: the word is now spaced capitals in the system's monospaced face. Only the armed state has been seen in this design. Not yet seen with the new lettering.
- **Third look, at `8b78751` (screenshot read directly):** `ARMED` in spaced monospaced capitals beside the ring. The owner's judgement: the word sat too far from the ring to read as one item. Changed: the gap is now a fixed 4 points built into the picture, replacing a space character. Not yet seen.
- **Fourth look, at `e596aa1` (screenshot read directly):** the word sits closer and the ring is still centred on the shield. The owner asked for a little closer still. The gap built into the picture went from 4 points to 1.5; the button adds its own small space on top. Not yet seen.
- **Fifth look, at `2b3cb46` (two screenshots read directly):** armed shows a green ring, a white shield and `ARMED` as one item; the owner's word for it was "good". With the key out it shows a grey ring, an open lock and `NO KEY`. Two flaws in the no-key state: the lock sat a little right of centre in its ring, and the space in `NO KEY` was as wide as a letter, which the owner called "a little weird". Changed: the lock is nudged left and spaces are pulled in. Not yet seen. The amber and red states have still not been seen in this design.

## 3e. Third independent review, of the `v0.3.0` tag (18 Dec 2026)

The second agent (Hermes, on a local model, run by the owner on the same Mac) reviewed tag `v0.3.0` against a written brief. Its report is relayed. It says it changed no state. Its test runs, link checks, `openssl` checks and its pipe experiments were not re-run by the author of this branch.

Six findings, none in the lock logic. Each was checked against the code by reading the lines named. All six were confirmed, with one correction to the reviewer's account.

1. **README said the guard is "restarted if it ever quits".** Wrong since 0.3.0: a quit from the menu is a clean exit and stays quit. The next point in the same list said so correctly. Fixed: "restarted if it ever crashes or is killed".
2. **`SECURITY.md` said there were no tagged releases.** Stale once `v0.3.0` was pushed. Fixed.
3. **A guard quit from its menu came back without a word when set-up was run again.** Confirmed, with a correction: the reviewer put this in `restart_guard_if_running` in `provision-key.sh`, but by the time that runs, the installer (always run first by that script) has already restarted the guard. The silent restart was in `install.sh`. Fixed there: if the installed guard reports that it was quit from its menu, the installer says so and says installing starts it again.
4. **"Nothing was changed" after the earlier copy would not stop.** The stop request had already been sent, so the claim was too strong. Reworded.
5. **"Is installed, but macOS is not running it" on a Mac where it is not installed.** Reached when a `launchctl disable` entry outlives an uninstall. Reworded for that case.
6. **The older start-up command is not expected to run on supported macOS versions.** An observation. A comment now says so.

Also acted on: `--status` now reports a `launchctl disable` ahead of a quit when both apply, because the start command it gives for a quit may be refused for a disabled job (not tested). The README's line on amber now includes a lock under way.

Relayed and not acted on: on a Lean toolchain newer than the pinned 4.33.0, the model prints deprecation warnings (the reviewer counted 59 on 4.37.1). At the pin it prints nothing. The model declares more theorems than the 17 whose axioms CI audits; 17 is the audited set, not the total.

Checks after these fixes: 43 Swift tests; `test-install-flow.sh` 66 checks over 15 situations; `test-provision-flow.sh` 174 checks over 28 situations. Not run on a Mac.

**A tag on the wrong commit (18 Dec 2026).** The merge instructions for this branch had seven steps. The owner's terminal output shows steps 1, 2 and 4 to 7 run and step 3, the merge itself, not run. So `git push origin main` reported "Everything up-to-date", and the signed tag `v0.3.1` was created and pushed on the unchanged `main`: the same commit as `v0.3.0` (`17040b7`, read through GitHub's API). The final install on `main` printed `Installed ithelp-smartcard-guard 0.3.0`, and the owner noticed the menu bar had gone back to the old look. The instructions gave no expected output for the merge step, so nothing flagged the miss until then; that was a fault in the instructions. The ruleset "release tags are permanent" forbids moving or deleting the tag, so it stays, the branch was renumbered 0.3.2, and `SECURITY.md` says there is no 0.3.1 release. Before the miss, the same output shows this branch at `33aaff8` installing as 0.3.1 and ending `ARMED` on the Mac.

## 3f. An armed key is now looked at again (0.4.0, 18 Dec 2026)

This is the fix for known weakness 11 as it stood up to 0.3.2: a key un-paired while plugged in went on showing `Armed`. It is the first change to the lock logic since `e17a654`.

**The rule.** While a key is armed and plugged in, the guard checks it again every 30 s and on "Re-scan Keys". Two checks in a row that read its certificates and find none paired to the account disarm it; the second comes 2 s after the first. One such answer, an unreadable key, an absent key, or an answer to a superseded check changes nothing. A disarmed key is forgotten as "paired", so it cannot come back as armed from an unreadable read. It goes into the ordinary 30 s check for unarmed keys and arms again when it matches.

**Why two answers.** "Not paired" is the one answer that can switch the lock off, so one wrong answer from the system must not be enough. For the same reason the shell no longer reports a failure to read the account's pairing list as "not paired": `verifyToken` now answers "unreadable" for that, and logs it once.

**Checked here (Linux, Swift 6 toolchain; Lean 4.33.0), by running:**

- 59 Swift tests pass (43 before). The 16 new ones are in `ArmedRecheckTests.swift`.
- Six bugs planted one at a time in the new code (never disarms; disarms on the first answer; no check that the key is present; a re-scan that keeps the old generation; a disarm that still remembers the key as paired; "unreadable" counted as "not paired") each failed at least one test. The first also failed the exhaustive check on L3.
- The Lean file type-checks with no output. `#print axioms` on the 23 listed theorems reports only `propext`, `Quot.sound` and `Classical.choice`.
- The replay agrees on 137,105 calls, and the eight planted bugs above each break it.

**Run on the owner's Mac at `3d06c40` (18 Dec 2026; terminal output, guard log and screenshots read directly; times are UTC). One run of each:**

- `install.sh` on the branch printed `Installed ithelp-smartcard-guard 0.4.0` and ended `ARMED`. The log has the guard armed at 17:41:25.797.
- **Un-pair while armed.** `sudo sc_auth unpair -u <user> -h <hash>` returned with no output; the terminal prompt shows 09:43 local when it was started. Log: 17:44:04.684 "was read and did not match a paired identity. Still armed; checking once more before disarming", then 17:44:06.763 "DISARMED: pulling it will NOT lock", 2.08 s later. Screenshots three seconds apart show the menu bar going from the green ring and `ARMED` to an amber ring with a warning triangle and `UNARMED`. `--status` afterwards: `UNARMED_KEY_NOT_PAIRED`, `armed_keys: 0`, `paired_identity_count: 0`.
- **How long it took is bounded, not measured.** The second at which the un-pair completed was not recorded, only the minute, so the delay was under about 65 s. The looks are not exactly 30 s apart: one was due at 17:43:55.8 by the arming time and came at 17:44:04.7, about 1.8 s late per 30 s cycle. The cause is not established (timer slack in `Task.sleep` is a guess). So the worst case after an un-pair is nearer 35 s than 32 s.
- **Pulling the disarmed key.** Four screenshots over 13 s (18:14:45 to 18:14:58) show the plain ring and `NO KEY` with the desktop in view. The log has no line between 17:44:06 and 18:17:13: no removal, no lock.
- **Plugging it back in, and pairing again.** The menu bar showed an amber ring with an hourglass and `CHECKING`. macOS itself put up its "SmartCard Pairing" notice. After **Pair** it asked, in this order (screenshots): "Do you want to connect the inserted SmartCard with the current user?"; Touch ID or the account password; the card's PIN; the login keychain password. Log: 18:17:13.720 "not paired ... checking again every 30 s" (the two minutes of fast polling ran out while the dialogs were open), then 18:17:45.417 `ARMED`, on the next 30 s look. `--status`: `ARMED`, `paired_identity_count: 1`.
- **An ordinary pull afterwards.** Log: 18:19:13.176 "removed; confirming after 400 ms"; 18:19:13.643 `LOCKING` (0.467 s after the removal); 18:19:13.894 "Lock confirmed" (0.718 s after the removal); 18:19:18.381 `ARMED ... (verified earlier in this session)` with the key back in at the lock screen; the display wake was asked for twice. One pull, through the dock. The owner then unlocked with the YubiKey PIN (his statement), so the pairing made through the macOS dialog a few minutes earlier works at the lock screen.

**Not established:**

- Anything above a second time, on a second Mac, or with the key not behind the dock.
- That the shell's new "could not read the pairing list" path does what the code says. It needs an Open Directory failure, which was not produced.
- A re-check answering behind the lock screen for longer than 30 s, a re-scan of an armed key from the menu, and a key un-paired while the Mac sleeps. Covered by the unit tests and the model only.
- What the 30 s look costs. It is one certificate query and one Open Directory query per armed key. The unarmed look has done the same since 0.2; idle CPU has not been measured with the armed one.
- The log line for an armed key behind the lock screen: each lock that lasts over 30 s will add one "certificates not readable yet" line. Expected from the code, not seen.

## 3g. After the 0.4.0 release (18 Dec 2026)

**Seen on the owner's Mac on 0.4.0 from `main` (`74a6696`; terminal output, guard log and a screenshot read directly):**

- `install.sh` on `main` printed `Installed ithelp-smartcard-guard 0.4.0` and `--status` gave `ARMED`, `agent_version: 0.4.0`.
- **"Re-scan Keys" with the key armed and paired.** The log has `Re-scan requested from the menu.` at 19:11:03.248 and nothing after it; the owner states the menu bar stayed `ARMED`. This shows a re-scan of a paired, armed key does no harm. It does not show a re-scan catching an un-paired key.
- **The Quit dialog.** The wording is as written. Two faults were visible. Neither button was highlighted, although the author had told the owner that Cancel would be: macOS gives a button titled "Cancel" the Escape key, and with Cancel first no button was left as the default. And the start command was broken across two lines in the middle of a word (`gui/501/tech.it-` / `help.smartcard-guard`), in text that cannot be selected or copied.

- **Quit, log out, log in.** Log (UTC, 19 Dec): 05:10:30.547 "Quit from the menu by the person at this Mac"; 05:11:19.965 `0.4.0 started for user=...`, 49 s later, after a log out and log in with the key left in; 05:11:20.215 `ARMED`. `--status` afterwards: `ARMED`, a new process id, `agent_started_at: 2026-12-19T05:11:19Z`. The owner was told not to start it by hand, and the log has no line between the quit and the start. One run. A restart, as opposed to a log out, was not tried in this state.

**Changed in 0.4.1, in response:** Cancel is set as the default button explicitly, and choosing Quit Guard copies the start command to the clipboard; the dialog says so. Only the dialog changed. Why no button was highlighted in 0.4.0 is the author's reading of Apple's `NSAlert` behaviour, not something checked against Apple's documentation.

**0.4.1 seen on the owner's Mac at `53b0c00` (19 Dec 2026 UTC; terminal output, guard log and screenshots read directly):**

- `install.sh` on the branch printed `Installed ithelp-smartcard-guard 0.4.1` and ended `ARMED`.
- **The dialog.** Screenshot: Cancel is the highlighted button, on the right; Quit Guard is plain; the new line about the clipboard is there. The dialog came out wider than the 0.4.0 one and the start command is on one line. Why it is wider is not known, and it is not relied on.
- **Return.** The owner pressed Return; a screenshot 29 s after the first shows the dialog gone and the menu bar still `ARMED`, and he states it worked as expected. The log has no quit line at that time.
- **Quit Guard and the clipboard.** Log: 05:18:11.555 "Quit from the menu". The owner pasted into Terminal; the terminal shows `launchctl kickstart gui/501/tech.it-help.smartcard-guard`, exactly the command. Log: 05:18:52.982 `0.4.1 started`, 05:18:53.011 `ARMED`.
- **The login window after a log out, key in** (screenshot from the quit, log out, log in run above): the field is labelled `PIN`, with "Your PIN is required to enable Touch ID" under it.

One run of each. Escape in the dialog was not tried.

## 4. Not yet run by anyone

Each line is a claim the code makes that no test or person has confirmed. Cheapest test first.

| Not established | Test |
|---|---|
| The red menu-bar states (`Lock off`, `Check lock`), the amber `Locking` state, the welcome dialog, and the lock-not-confirmed dialog. Seen so far: green `Armed`, plain `No key`, amber `Unarmed` and amber `Checking` (section 3f), the Check Setup window, and the 0.4.0 Quit dialog (section 3g) | The red states cannot be forced safely |
| "Re-scan Keys" catching an un-paired armed key (0.4.0), and the time from an un-pair to `Unarmed` measured to the second | Note the clock second when the un-pair returns; un-pair, then choose Re-scan Keys at once and read the log |
| What happens when a lock is NOT confirmed. Every pull logged so far was confirmed, so the `Check lock` path has never run on a Mac | Cannot be forced safely; watch for it |
| Sleep behaviour on real hardware (reported and unreported removals, dock re-enumeration on wake) | Sleep with the key in, pull it, wake; repeat docked; read the log |
| The AES192 branch of `provision-key.sh` on a real key | Run it on a firmware 5.4+ key (a YubiKey 5C NFC with 5.8) |
| That the guard starts by itself after a restart (not a log out) when it was quit from its menu. After a log out it does (section 3g) | Quit it, restart, log in, look for the menu-bar item |
| The four fixes in section 3b, and the pipe fix, in the situations they were written for | `launchctl disable` the running guard, then run `install.sh`: it should stop and change nothing |
| The third look for a dark display, at 9 s | Not reachable on purpose so far; watch the log for "still dark 9 s later" |
| The erase path of the guided start at the current head (it last ran at `98cabdf`, before the guided start existed) | Needs a key whose smart-card side can be erased |
| The key plugged straight into the Mac, or through a KVM switch. Every run so far went through one dock and extension cable | Pull and re-plug directly at the Mac; repeat through a KVM |
| `--use-existing-piv` on a key that was set up elsewhere | A key with existing PIV certificates and a known PIN |
| Filing the recovery code: the 1Password command-line save, and the guided route for Apple Passwords and Chrome | Run each choice once and check the entry exists |
| `install.sh` on a Mac that has never had the guard | Fresh user account or a second Mac |
| `--status` when run as root by an MDM agent | `sudo ~/.local/libexec/ithelp-smartcard-guard --status` |
| Stock macOS removal-lock after a smart-card login at the Login Window (the control for section 3) | Log out, log in with the PIN, guard unloaded, pull the key |
| An 8-character FIPS PIN at the macOS login prompt | Pair a FIPS 140-3 key |
| Any Mac other than the one above; any macOS before 27.3 | A second machine |
