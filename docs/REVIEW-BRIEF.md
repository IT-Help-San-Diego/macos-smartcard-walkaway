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
   Fix: the field is `launchd_disabled`; a second field `login_item` is read from
   `sfltool dumpbtm`.

---

## 4. The open problem. This is the most valuable thing to work on.

**Observed on the test machine on 17 Dec 2026, at commit `e6918f7`:**

1. The owner switched `ithelp-smartcard-guard` OFF in System Settings > General > Login Items
   & Extensions. macOS stopped the guard at once (the Settings row said "Not running in
   background", the menu-bar shield disappeared).
2. With the switch still OFF, the owner ran `./scripts/install.sh`.
3. A Touch ID prompt appeared for about a second and went away by itself before he touched it.
4. The installer finished with `DONE. The guard is running and ARMED`. It printed nothing
   about the switch.

So the installer started a guard that the user had switched off, and said nothing. That is
the opposite of what the README promises ("Only you can turn it back on; this project
deliberately does not").

**What is not known:**

- Whether the Login Items switch is now ON (the installer's `launchctl enable` / `bootstrap`
  re-registered the item and macOS re-enabled it), or still OFF (the guard was started for
  this login session only and will not start at the next login). Another project's write-up
  says `launchctl bootstrap` "bypasses BTM for the running session" and that at the next boot
  the switch wins. That is a third party's observation, not Apple's documentation.
- What the Touch ID prompt was, which process asked for it, and why it went away.
- What `sfltool dumpbtm` prints for this item when the switch is OFF. The code assumes
  `Disposition: [disabled, ...]`, which comes from other people's reports. The only output
  captured on this Mac is the ON case:
  `Disposition: [enabled, allowed, not notified] (0x3)` under
  `Identifier: 8.tech.it-help.smartcard-guard`.

**What was changed in response (commit after `e6918f7`, check `git log`):** `install.sh` now
calls `login_item_state` (reads `sfltool dumpbtm`) before doing anything. If the item is listed
as off it stops, changes nothing, and tells the person to switch it on. After starting the
guard it reads the state again and warns if the guard is running but listed as off. This is
tested only against a stand-in `sfltool` in `scripts/test-install-flow.sh`.

**What the reviewer can do about it (read-only):**

- Run the commands in section 6 and report the exact output of `sfltool dumpbtm` for this
  item, and of `launchctl print gui/$(id -u)/tech.it-help.smartcard-guard`.
- Read `login_item_state` in `scripts/install.sh` and `loginItemSwitch(fromDumpBTM:...)` in
  `Sources/WalkAwayCore/StartupSwitch.swift`. They parse the same output two different ways
  (awk and Swift). **Find an input on which they disagree.** The Swift one honours per-user
  sections; the awk one does not.
- Check the macOS unified log for what happened at the time of the install, for example:
  `log show --last 2h --predicate 'subsystem == "com.apple.backgroundtaskmanagement"' --style compact | grep -i smartcard-guard | tail -40`
  and report what it says about the item's disposition and about any authorization request.
- Say whether stopping the installer when the item is off is the right behaviour, or whether
  there is a supported way to ASK the user (not override them) that the project is missing.

The owner will do the parts that need System Settings (switching the item off and on) and will
relay the outputs.

---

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

- The new `login_item_state` function (section 4).
- The `bootout` / wait / `enable` / `bootstrap` / fall back to `load -w` sequence. It replaced
  a plain `launchctl load -w` that had worked on this Mac five times. It has now run once on
  real hardware. Look for a state in which the new sequence leaves the guard not running where
  the old one would have started it.
- The `launchctl enable` call: it clears launchd's disabled override. The project's stated
  rule is that running the installer is the person asking for the guard, so this is allowed
  and announced. Is the announcement shown in every case where it applies?
- Exit codes: `provision-key.sh` runs it with `WALKAWAY_NESTED=1` and carries on if it fails.
  Is every failure path one where carrying on to pairing is safe?

### 5.3 The macOS shell (`Sources/SmartCardGuard`)

- Anything else that can run off the main thread: timers (`Task.sleep`), the
  `DistributedNotificationCenter` and `NSWorkspace` observers, the lock call, `Process` runs.
- `guardLoginItemSwitch`: it runs `/usr/bin/sfltool` with a 3 second watchdog. If the watchdog
  fires, `readDataToEndOfFile` should return because the pipe closes. Confirm. On a CI machine
  `sfltool` never answered.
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
sfltool dumpbtm | grep -B3 -A12 smartcard-guard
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
Where:     scripts/install.sh, lines 40-52 (function login_item_state)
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
