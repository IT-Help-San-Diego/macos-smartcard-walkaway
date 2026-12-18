# Review brief for a second reviewer

This file is a working document for an independent reviewer (human or AI agent) of pull request
#1, branch `claude/testable-core-guided-ux`. It is not part of the product. It will be removed
or archived before the first release.

It is written so that a reviewer with no memory of earlier sessions can start from here.

---

## 0. Rules for the reviewer. Read these first.

1. **Do not merge, push, tag, rebase or force-push anything.** Report findings only. The owner
   decides what happens next.
2. **Do not run anything that changes the YubiKey.** That means: do not run
   `scripts/provision-key.sh` without `--file-recovery-code`, and never with
   `--wipe-existing-piv`. Do not run any `ykman piv` command that writes (reset, change-pin,
   change-puk, generate, import).
3. **Do not type, ask for, read or log any PIN, password or recovery code.** If a command
   prompts for one, stop and tell the owner. Never run
   `security find-generic-password ... -w` for the service
   `tech.it-help.smartcard-walkaway.piv-puk`: it prints the recovery code.
4. **Do not change System Settings**, and do not run `sc_auth unpair`, `sc_auth pair`,
   `sfltool resetbtm`, `launchctl bootout`, `launchctl disable` or `scripts/uninstall.sh`.
   The owner's working set-up must still work when you are done.
5. **Read-only commands are fine.** A list of safe ones is in section 6.
6. **Report what you checked, what you did not check, and how you checked each thing.**
   "Looks fine" is not a finding. A claim you relay from a document without re-running it must
   be marked as relayed.
7. **A wrong statement in the project's documents counts as a bug.** Finding one is as
   valuable as finding a code defect.
8. If two instructions here conflict, the stricter one wins. If something is unclear, ask the
   owner instead of guessing.

---

## 1. What this project is

`macos-smartcard-walkaway`: pull a paired YubiKey out of a Mac and the screen locks; plug it
back in and unlock with a 6 to 8 digit PIN or Touch ID. It never turns on "require smart card",
so the Mac login password and Touch ID always work. The owner wants it solid enough to set up
for clients.

Three parts:

| Part | Where | What it is |
|---|---|---|
| Decision core | `Sources/WalkAwayCore/GuardCore.swift` | Pure state machine. Events in, effects out. No clock, no AppKit. |
| macOS shell | `Sources/SmartCardGuard/*.swift` | Menu-bar program. Watches CryptoTokenKit, feeds the core, carries out its effects, writes a state file, answers `--status`. |
| Scripts | `scripts/*.sh` | `provision-key.sh` (set up and pair a key), `install.sh`, `uninstall.sh`, and two test scripts that run the first two against stand-in tools. |

Also: `lean/WalkAwayCore.lean` (a Lean 4 model of the core, with proofs, replayed against the
Swift code in CI), `docs/VERIFICATION.md` (what is proven, what was seen once, what nobody has
tried), `docs/THREAT-MODEL.md` (what it protects, what it does not, known weaknesses).

**Read `docs/VERIFICATION.md` and `docs/THREAT-MODEL.md` before anything else.** They are the
project's own account of where it is weak.

---

## 2. The test machine

One Mac only: Apple M4 Max, macOS 27.3, FileVault on, Touch ID. One YubiKey 5Ci, firmware
5.2.6, paired with the owner's account, smart card NOT enforced. The guard is
installed and has been observed to lock on key removal several times (see VERIFICATION.md
section 3). There is no second PIV-capable key. There is no Apple Developer account, so the
guard is ad-hoc signed, not notarized, and not an app bundle.

---

## 3. What has already been found and fixed (do not re-report these; do check the fixes)

Each of these was found on real hardware or by a previous review. For each, the useful
question is: **is the fix complete, and is there a sibling bug of the same kind?**

1. Pairing failed with OSStatus -67808 because macOS kept the key's old certificates after a
   re-provision. Fix: `make_macos_reread_key` in `provision-key.sh`.
2. Token insertion and removal handlers ran off the main thread (runtime "data race detected"
   warnings). Fix: handlers marked `@Sendable` in `GuardController.swift`.
3. Pairing success was judged by counting pairings, not by this key's identity. Fix:
   `install_and_pair` takes the expected identity hash; `account_has_pairing`.
4. `uninstall.sh` advised an unpair command that removes every pairing. Fix: per-hash command.
5. A certificate named "... macOS Login" made a PIN prompt read like a password prompt. Fix:
   certificates are named `<user> YubiKey <serial>`.
6. The script said "Paired" and "Try it now" while the guard was still unarmed (it re-checks
   pairing only every 30 s). Fix: `wait_for_guard_armed`, a guard restart after pairing, and a
   closing card that reports the guard's real state.
7. The recovery code was on the command line of `security` and `op`. Fix: standard input for
   both. **Not fixed, and documented:** `ykman piv access change-puk` still takes it as an
   argument.
8. After a wipe the owner answered "yes, filed" because an entry existed, without pasting the
   new code. Fix: wording, and the question now asks whether the code was pasted.
9. `--status` printed `startup_switch: on` while the guard was switched off in Login Items.
   Fix: the field is `launchd_disabled`, and `launchd_loaded` was added.

---

## 4. The most recent defect. Check the fix hardest here.

**Observed on the test machine on 17 Dec 2026 (details in VERIFICATION.md section 3):**

1. The owner switched `ithelp-smartcard-guard` OFF in System Settings > General > Login Items
   & Extensions. macOS stopped the guard at once.
2. With the switch still OFF he ran `./scripts/install.sh`. It started the guard and printed
   `DONE. The guard is running and ARMED`. System Settings then showed the switch OFF with
   "Running in background" beneath it. So `launchctl bootstrap` gets round that switch for the
   current login session. The README promised the project would never do that.
3. A first attempt at a fix read the switch with `sfltool dumpbtm`. Two things were wrong
   with it. First, it assumed "off" is printed as `[disabled, ...]`; this Mac prints
   `Disposition: [enabled, disallowed, notified] (0x9)`, so the check read "on" and the
   installer overrode the switch a second time. Second, `sfltool dumpbtm` puts up
   "Allow administrator access for sfltool?" every time it is run, so the installer and
   `--status` were asking the user for administrator rights, three times per install.

**Current design (check `git log` for the commit after `c1d5a92`):**

- Nothing in the product runs `sfltool`. CI and `scripts/test-install-flow.sh` fail if it
  returns.
- `install.sh` does not try to read the switch. The guard's launchd job has `KeepAlive`, so
  while the user is logged in at the console launchd always has it loaded. If the start-up
  file exists and `launchctl print gui/<uid>/<label>` fails, the guard was stopped by macOS or
  by the person. The installer then starts nothing, says the usual cause is the Login Items
  switch, waits up to two minutes for the job to come back, and otherwise stops with nothing
  changed.
- `--status` reports `launchd_loaded` (yes / no / unknown) and `launchd_disabled`.

**What to attack:**

- **Is the inference sound?** Find a state in which the start-up file exists, launchd does
  not have the job loaded, and the cause is NOT a deliberate off switch, so that the installer
  wrongly refuses. Candidates: an SSH session with no GUI domain, fast user switching, a guard
  that crashed and is being throttled, a first login after a macOS update, Safe Mode.
- **Is there a state the check misses?** One is known and documented: the guard running
  although the switch is off (the state the two buggy runs left behind). Are there others?
- **Does anything else in the product start the guard?** `provision-key.sh` calls
  `launchctl kickstart -k` after pairing. With the switch off, does kickstart also get round
  it? Read the code path: can it be reached when the installer refused?
- **Does anything still ask for administrator rights?** Search for `sudo`, `osascript`,
  `security authorizationdb`, `sfltool`, and any `Process` launch in the Swift sources. The
  only intended `sudo` is `killall ctkd` in `make_macos_reread_key`, which is explained to the
  user first.
- **Read-only evidence from the test machine** (the owner may need to approve an
  administrator prompt for the first command; do not approve it yourself):
  `sfltool dumpbtm | grep -B3 -A12 smartcard-guard`,
  `launchctl print gui/$(id -u)/tech.it-help.smartcard-guard | head -40`,
  `log show --last 3h --predicate 'subsystem == "com.apple.backgroundtaskmanagement"' --style compact | grep -i smartcard-guard | tail -40`.

### 4a. Context the owner wants the reviewer to have

- **No Apple Developer account, by necessity.** The owner cannot justify the cost and
  paperwork. So the guard is built from source on the user's Mac and ad-hoc signed. It has no
  Developer ID, no notarization and no app bundle, and macOS shows it in Login Items as a raw
  file name with a generic icon. The project's answer to "why should I trust this" is the open
  source, the build-from-source install, and the verification record, not a signature. Judge
  whether the documents say that plainly, and whether anything in the product pretends
  otherwise.
- **The ethical line the owner wants held:** the user owns their machine. Never get round a
  user's setting, never ask for rights the task does not need, never hide what the tool
  cannot see. The model he has in mind is the Objective-See Foundation's tools (LuLu,
  BlockBlock, Do Not Disturb): free, open source, on the user's side, and candid about
  macOS's own weaknesses. Patrick Wardle's DEF CON 31 talk "Demystifying (& Bypassing) macOS's
  Background Task Management" covers the mechanism behind the Login Items switch. Reading it
  is worthwhile background for section 4. **Report any place where this project falls short
  of that line**, even if nothing is technically broken.
- **Where the Login Items entry is.** In System Settings > General > Login Items &
  Extensions, the guard is NOT in the short "Open at Login" list at the top. It is in the long
  list of background items further down. First-time users look in the top list and conclude
  it is missing. Check that every message that sends a user to that page says so.
- **Two things raised for later, not built yet.** (1) KVM switches: a YubiKey plugged into a
  KVM disappears from the Mac when the user switches to another computer, which the guard
  reads as "key pulled" and locks. Is that right, wrong, or something to make a choice?
  (2) Agents and MCP: `--status --json` exists. A read-only status tool for an agent is
  reasonable. Anything that lets an agent lock, unlock, or reach a secret is not. If you see a
  risk in either idea, say so now.

## 5. Where else to attack, in priority order

### 5.1 `scripts/provision-key.sh` (most new code, least real-hardware time)

Changed heavily after the last real set-up run. One clean run happened at `98cabdf`; everything
after that is tested against stand-ins only. Look hardest at:

- **The guided start** (run with no options): key discovery through `ykman list --serials`,
  the keep / erase / stop question, and what happens on a blank answer, end of input, or an
  unexpected answer. The rule is: anything other than a clear "1" or "2" changes nothing.
  Try to find an input that erases without the serial being typed.
- **`set -e` and functions.** An `ERR` trap is not inherited by functions without `set -E`.
  One bug of this kind was already found (a failed keychain save skipped the "STOPPED while"
  report). Look for others: any function called in the key-writing steps whose failure would
  exit silently, or would NOT exit when it should.
- **Hidden output.** `ykman` commands in steps 1 to 4 now have standard output sent to
  `/dev/null`. Confirm that a failing `ykman` still reports its error (it should, on standard
  error) and still stops the script. Check whether any `ykman` prompt goes to standard output
  and is now invisible.
- **`closing_card`**: can it say "YOU ARE SET UP" in any state where pulling the key would not
  lock? Trace `PAIR_RESULT` through every branch of `install_and_pair`.
- **`wait_for_guard_armed`** and the `launchctl kickstart` after pairing. On a real Mac does
  the kickstart do what the comment says? Is the label right? What if the guard was installed
  with `--no-menubar`?
- **`copy_secret`**: the background clipboard-clear timer. Can it clear something the person
  copied afterwards? Can it be left running after the script exits in a way that matters?
- **`existing_identity_hash`** for a key whose slot 9a holds an ECC key, not RSA.

### 5.2 `scripts/install.sh`

- The "installed but not loaded" check at the top (section 4).
- The `bootout` / wait / `enable` / `bootstrap` / fall back to `load -w` sequence. It replaced
  a plain `launchctl load -w` that had worked on this Mac five times. It has now run once on
  real hardware. Look for a state in which the new sequence leaves the guard not running where
  the old one would have started it.
- The fall-back `launchctl load -w` clears launchd's disabled override. It is reached only
  when `bootstrap` fails three times. Can it be reached in a state where the user had
  deliberately disabled the job?
- Exit codes: `provision-key.sh` runs it with `WALKAWAY_NESTED=1` and carries on if it fails.
  Is every failure path one where carrying on to pairing is safe?

### 5.3 The macOS shell (`Sources/SmartCardGuard`)

- Anything else that can run off the main thread: timers (`Task.sleep`), the
  `DistributedNotificationCenter` and `NSWorkspace` observers, the lock call, `Process` runs.
- `guardIsLoadedInLaunchd` and `guardStartupSwitch` each run `/bin/launchctl` with no time
  limit. Can either hang `--status`?
- `--copy-secret`: reads standard input, writes the pasteboard with
  `prepareForNewContents(with: .currentHostOnly)` and the `org.nspasteboard.ConcealedType`
  marker. Any way this leaves the secret somewhere it should not be?
- `main.swift`: unknown options exit 64. Is there any argument combination that still starts a
  second guard?
- The three undocumented interfaces listed in the README (`SACLockScreenImmediate`,
  `CGSSessionScreenIsLocked`, the `com.apple.screenIsLocked/Unlocked` notifications): is the
  "refuse to arm if the lock function is missing" rule honoured everywhere?

### 5.4 The Lean model against the Swift core

`lean/WalkAwayCore.lean` mirrors `GuardCore.handle`. CI replays about 122,000 real Swift calls
through it. Proven: S1, S2, L1a to L1c, L2a to L2d (table in VERIFICATION.md section 1).

- Find a behaviour of `GuardCore.swift` that the Lean `step` function does not model and that
  the replay would not catch. The replay compares: lock emitted, generation counter, each
  key's phase, each key's pending removal, whether a wake is settling. Anything outside those
  five is unchecked.
- The trace generator uses two keys. Is there a three-key behaviour that matters?
- Read the theorem statements, not just their names. Does each one say what the table in
  VERIFICATION.md says it says? A theorem with a hypothesis that can never hold proves nothing.

### 5.5 The documents

Check every factual sentence in `README.md` (especially "After a restart" and "Which password
is it asking for?"), `docs/VERIFICATION.md`, `docs/THREAT-MODEL.md` and `SECURITY.md` against
the code and against what section 6's commands print. Known soft spots:

- README "After a restart" says a plugged-in key gets a PIN box and that the PIN was accepted
  after every restart. That is the owner's report from this one Mac. Nobody has tested the
  key-out case, or a Mac where a different card was used last.
- README links to an Apple support article, an Apple Platform Deployment page and a Yubico
  article. Nobody has clicked them since they were added. Open each and confirm it says what
  the README says it says.
- VERIFICATION.md gives counts (tests, checks, states). Re-run and compare.

---

## 6. Commands that are safe to run

All of these only read, build in the repository, or run tests against stand-ins.

```
git fetch origin && git checkout claude/testable-core-guided-ux && git pull --ff-only
git log --oneline -15
swift build -c release -Xswiftc -warnings-as-errors
swift test
./scripts/test-provision-flow.sh
./scripts/test-install-flow.sh
bash -n scripts/*.sh

~/.local/libexec/ithelp-smartcard-guard --version
~/.local/libexec/ithelp-smartcard-guard --status
~/.local/libexec/ithelp-smartcard-guard --status --json
tail -60 ~/Library/Logs/ithelp-smartcard-guard.log

sc_auth identities
sc_auth list -u "$(whoami)"
launchctl print "gui/$(id -u)/tech.it-help.smartcard-guard" | head -40
launchctl print-disabled "gui/$(id -u)" | grep -i smartcard
plutil -p ~/Library/LaunchAgents/tech.it-help.smartcard-guard.plist
ykman list
ykman --device <SERIAL> info        (take <SERIAL> from `ykman list`)
ykman --device <SERIAL> piv info
```

Lean (optional; needs `elan`): from the `lean/` directory, `lean WalkAwayCore.lean` must print
nothing. CI does this and audits the axioms of 17 theorems.

If `sudo` or any command shows `Enter PIN for 'Certificate For PIV Authentication (...)':` or
`Password:`, stop. Do not answer it.

---

## 7. What a good report looks like

For each finding:

```
ID:        F1
Where:     scripts/install.sh, lines 30-60 (the "installed but not loaded" check)
What:      one or two sentences
Evidence:  the exact command you ran and the exact output, or the exact lines of code
Severity:  could unlock or fail to lock / could change a key or a setting wrongly /
           could mislead the user / documentation is wrong / cosmetic
Checked by: ran it / read the code / relayed from <document>
Suggested fix: optional
```

End with three lists:

1. **Verified good**: things you re-ran yourself and that held.
2. **Not checked**: everything in sections 4 and 5 you did not get to, and why.
3. **Disagreements**: anything in this brief or the project's documents you believe is wrong,
   with your evidence.

Zero findings is an acceptable result only if list 1 is long and list 2 is short.
