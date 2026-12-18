# macos-smartcard-walkaway

> *"Security is not secure when the user can't use."* — Carey James Balboa (2014)

Fail-open **PIV SmartCard walk-away dark lock** + **6-digit PIN unlock** for macOS (YubiKey 5 Series & NIST SP 800-73 PIV tokens), with a menu-bar **Armed / Unarmed** state indicator.

> **Status (`0.4.1`, a developer release):** Run on one Mac so far: Apple Silicon (`M4 Max`, `macOS 27.3`) with a YubiKey 5Ci (`fw 5.2.6`). Fine for your own workstation if you can read a Terminal; not yet ready to hand to a client. What has been proven, what has only been seen once, and what nobody has tried is spelled out in [`docs/VERIFICATION.md`](docs/VERIFICATION.md). What it does and does not protect against is in [`docs/THREAT-MODEL.md`](docs/THREAT-MODEL.md). Fleet roll-out notes are in [`docs/MDM-AND-CLIENT-ROADMAP.md`](docs/MDM-AND-CLIENT-ROADMAP.md).

Pull your paired YubiKey out of USB when stepping away: **displays lock and go dark while every application, server, SSH session, build, and local model keeps running.** Plug the key back into dark displays on return: **monitors wake onto the PIN / Touch ID prompt** and re-arm for the next walk-away. Lose or forget the YubiKey: **unlock normally with Touch ID or your macOS password (`enforceSmartCard = false`).**

---

## Who this is for

- You work on a Mac and you get up from it a lot: coffee, the printer, the front door, the bathroom.
- You own a YubiKey 5, or are willing to buy one.
- You want the habit the military has with its ID cards: **take the card with you and the screen locks; put it back and type a short PIN.**
- You do **not** have an IT department down the hall to rescue you if a smart card locks you out. So Touch ID and your password must keep working, always.

That is most solo founders, executives, small offices, consultants, and developers with long jobs running that must not be interrupted by a logout.

**It is not for you if:**

- Your key is FIDO-only (Security Key series, YubiKey Bio FIDO Edition). Use [MacLatch](https://github.com/nel0x/MacLatch).
- Your organization must *require* a smart card to log in. That is an MDM policy with a help desk behind it, and it is the opposite trade from this one.
- You never want to open Terminal. Set-up is a guided script today, not an installer.

## Why you might need it

macOS has a built-in setting for this: *lock the screen when the login token is removed*. On the Mac this was built on, with a correctly paired key, it did nothing on **5 of 5** pulls when the session had been started with a password or Touch ID (details in section 2). If you always sign in with the smart card from a cold start, try Apple's setting first. If you sign in the way most people do, it may never fire, and nothing on screen tells you.

The usual alternative is turning on "require smart card", which is how people lock themselves out of their own Mac.

## What is different about it

- **The key is both things.** It is what you unlock with (a 6 to 8 digit PIN at the lock screen) and what locks the Mac when you pull it. Lock-on-removal tools generally do only the second.
- **It cannot lock you out.** It never turns on "require smart card". Lose the key and you unlock with Touch ID or your Mac login password as you do today.
- **It tells you when it is not protecting you.** The menu bar always shows a word beside the icon: a shield in a green ring and `Armed` when it is protecting you, and something else in every other state. **Check Setup…** says what is wrong in plain language.
- **It only arms for *your* key.** The key is matched by its cryptographic identity against what macOS paired with your account, not by a USB serial number.
- **It says which password it wants.** macOS says "Password" and "PIN" without saying whose. This project names all three secrets the same way everywhere and tells you which one each dialog is asking for.
- **It touches one compartment of the key.** Passkeys, website logins, authenticator codes and OpenPGP on the same YubiKey are never read or changed.
- **The part that decides when to lock is proven, not just tested.** It is a small state machine with a machine-checked Lean 4 model, and CI replays the real Swift code against that model. The limits of that claim are written down next to it.
- **You build it from source.** No account, no installer download, nothing phoning home.

## An example

Dana runs a four-person accounting office. Client tax files are open on her Mac all day.

- **Morning.** She sits down, plugs in her YubiKey, and the lock screen shows a `PIN` field. She types six digits. A shield appears in the menu bar.
- **10:40.** The front-door buzzer goes. She pulls the key as she stands. The screens go dark and locked in under half a second. Her tax software, her downloads and a long export all keep running.
- **10:44.** She plugs the key back in. The screens wake on the PIN prompt. Six digits, or a finger on Touch ID, and she is back where she was.
- **Thursday.** She leaves the key at home. Nothing breaks: she unlocks with Touch ID or her Mac login password all day. The menu bar shows an open lock instead of a shield, so she knows pulling nothing will lock nothing, and she uses Control-Command-Q.
- **Some day.** She mistypes the PIN three times and it blocks. Her Mac login password still works. The recovery code she saved in her password manager during set-up un-blocks the PIN.

*(Dana is an illustration, not a customer. The timing is from three timed pulls on one Mac; see [`docs/VERIFICATION.md`](docs/VERIFICATION.md).)*

---

## 1. The Soldier vs. Civilian Threat Model

Military and federal workstations deploy DoD CAC / PIV tokens with `enforceSmartCard = true` because a **recovery institution** sits down the hall: if a soldier loses or damages a CAC at lunch, a commander and a DEERS/RAPIDS office reissue credentials and recover FileVault escrow keys.

Importing `enforceSmartCard = true` onto an individual, founder, executive, or small-business Mac **without** a DEERS office creates severe self-lockout hazards:

- **Apple Silicon FileVault single-card caveat (reported by Yubico):** Yubico's [*macOS Login: Advanced Topics*](https://support.yubico.com/hc/en-us/articles/19506639966236-YubiKey-for-macOS-login-Advanced-topics) states that requiring smart cards for login on Apple Silicon also requires smart cards to unlock FileVault, and that macOS uses **only the most recently used smart card** at shutdown — leaving backup cards unable to unlock the disk at startup without booting `recoveryOS` (`security filevault skip-sc-enforcement`). *(Apple's deployment guide documents `skip-sc-enforcement` but does not document the single-card behavior directly.)*
- **macOS 26.4 Login Keychain regression:** Yubico's [*YubiKey for macOS login*](https://support.yubico.com/hc/en-us/articles/360016649059-YubiKey-for-macOS-login) notes a macOS 26.4 issue where non-password login methods (including smart cards) can fail to unlock the Login Keychain for some users (fix status across 26.5+ / 27.x unconfirmed).

Civilians benefit from **both** halves of a CAC workflow — **6-digit PIV PIN unlock** at the desk and **physical pull-to-lock** when walking away — while keeping **Touch ID and password fallback** (`enforceSmartCard = false`) active at all times.

### Boundary Conditions on "No Lockout"
`macos-smartcard-walkaway` itself never enables `enforceSmartCard` and fails open if unloaded. Three external cases still apply:
1. If an organization's MDM or STIG baseline separately pushes `enforceSmartCard = true`, macOS disables password login and applies the Apple Silicon FileVault behavior above.
2. Under the macOS 26.4 Keychain regression, smart-card login may still prompt for the user's password to unlock the Login Keychain.
3. Blocking both the 3-attempt PIV PIN and 3-attempt PIV PUK when using a PIN-protected management key requires resetting the YubiKey's PIV applet and re-pairing (macOS password and Touch ID login remain unaffected).

---

## 2. Observed Stock macOS `tokenRemovalAction` Behavior & Prior Art

Apple documents `tokenRemovalAction = 1` in `com.apple.security.smartcard` (*"enables the screen saver when the user removes the smart card"*) and provides a System Settings toggle (*Privacy & Security → Advanced → "Turn on screen saver when login token is removed"*).

In testing on `macOS 27.3` inside a password-started user session — with a paired PIV YubiKey (`sc_auth list` verified), `sysadminctl -screenLock status` confirmed `immediate`, `tokenRemovalAction = 1` set in both `com.apple.security.smartcard` and user `com.apple.screensaver`, and after two lock-screen PIV PIN unlocks — `loginwindow` logged:

```text
loginwindow: -[TokenRemoval readTokenRemovalActionPref:] | Token removal action returning: 0
```

across **5 of 5 physical removals**, leaving the screen unlocked. This matches long-standing field reports (Yubico forums, certgate) observing that stock macOS removal-lock only arms for the card that initiated the session at the Login Window. *(Note: a cold Login-Window PIV-PIN sign-in positive control and manual toggling of the System Settings GUI switch on 27.3 remain open verification items — try the built-in System Settings toggle first if your workflow always signs in from the cold Login Window with a smart card.)*

### Relationship to Prior Art (`MacLatch` and Others)

Lock-on-removal utilities for macOS have rich prior art — most notably [**MacLatch**](https://github.com/nel0x/MacLatch) (`MIT`, Swift 6 menu-bar app), alongside [`yubilock`](https://github.com/felix-kaestner/yubilock), [`yklock`](https://github.com/dbcm/yklock), [`ukey`](https://github.com/dkarter/ukey), and [`lockscreen`](https://github.com/felixhammerl/lockscreen).

`macos-smartcard-walkaway` builds on the same fail-open philosophy while targeting **paired PIV / CAC users**:

| Capability | Stock macOS (`tokenRemovalAction`) | [**MacLatch**](https://github.com/nel0x/MacLatch) | **macos-smartcard-walkaway (`v0.2.0`)** |
|---|---|---|---|
| **Key Type** | PIV SmartCard only | Any YubiKey (`FIDO HID` serial) | PIV SmartCard (YubiKey 5 Series / CAC) |
| **6-Digit YubiKey PIN Unlock at Lock Screen** | Yes | **No** (lock-only; key is not a login factor) | **Yes** (native `sc_auth` PIV pairing) |
| **Fires in Password / Touch ID Started Sessions** | Observed `returning: 0` on 27.3 (5/5 trials) | **Yes** | **Yes** |
| **Identity Binding** | Paired PIV token | USB vendor/serial (`CTAPHID`) | Cryptographic `;tokenidentity;` public-key hash (`CryptoTokenKit` + `OpenDirectory`) |
| **Auto-Wake Dark Displays on Re-Insert** | Varies | Optional caffeinate | **Yes** (`IOKit` user-activity wake to PIN / Touch ID prompt) |
| **Menu-Bar Armed / Unarmed Indicator** | None | **Yes** | **Yes** (SF Symbols + `--status --json` CLI probe) |

*(If you own a FIDO-only key such as a **YubiKey C Bio – FIDO Edition** or **Security Key C NFC** and do not want PIV PIN login, use [**MacLatch**](https://github.com/nel0x/MacLatch).)*

---

## 3. Architecture, Visible State & API Disclosure

The guard is two pieces, split so that the part that decides when to lock can be tested without a Mac:

- **`Sources/WalkAwayCore`: the decisions.** A small state machine with no AppKit, no CryptoTokenKit and no clock. Events go in (key inserted, key removed, slept, woke, unlocked, a timer fired), effects come out (check this key, lock, wake the display). It is covered by unit tests, a bounded exhaustive check, and a Lean 4 model with proofs that is replayed against the Swift code in CI; see [`docs/VERIFICATION.md`](docs/VERIFICATION.md) for what that does and does not establish.
- **`Sources/SmartCardGuard`: the macOS shell.** A menu-bar accessory (no Dock icon) that watches tokens with `TKTokenWatcher`, feeds the core, carries out its effects, and keeps the menu bar and a state file in step with it. It makes no lock decisions of its own.

What it does:

1. **Arms only for a key paired with this account.** It reads the account's `;tokenidentity;<SHA1>` public-key hashes from `OpenDirectory` and compares them with the certificates on the inserted token (`SecItemCopyMatching`). Unpaired keys never cause a lock, and the menu says so when one is plugged in.
2. **Says when it is not protecting you.** The menu-bar icon sits in a ring whose colour tells the state: green around a shield when armed, plain around an open lock when no paired key is in, amber when a key is in but the guard is not armed or a lock is under way, and red when the lock itself cannot be relied on. Colour is never the only cue: the shape changes too, and a word is always shown beside the icon (`Armed`, `No key`, `Checking`, `Locking`, `Unarmed`, `Lock off`, `Check lock`). **Check Setup…** in the menu lists what is and is not in order, in plain language. A one-time welcome explains the icon on first run.
3. **Keeps trying to arm.** Certificate reads are retried over about 30 s (`0.25 s → 15 s`) while macOS is still publishing them at login, pairing is polled for 2 minutes after an insertion, and after that a plugged-in, unarmed key is rechecked every 30 s for as long as it stays in. An armed key is looked at again every 30 s too, so that a key un-paired while it is plugged in stops being shown as `Armed`: after two looks in a row that read the key and find it not paired (about 2 s apart), the guard disarms it and says so; that takes up to about 35 s from the un-pair. One such answer, a key that cannot be read (the lock screen), or a key that is absent never disarms, and this look can never cancel or delay a lock. These 30 s looks are the only recurring timers; none runs while no key is in.
4. **Stays armed through sleep.** A key pulled just before sleep locks at once. A key that was armed before sleep and is absent 5 s after wake locks, even if macOS never reported the removal. Removals reported in those first 5 s are judged at the end of them, so slow dock re-enumeration does not lock a Mac whose key never left. Outside that window a removal must last `400 ms` to count.
5. **Checks that the lock happened.** After asking macOS to lock, the guard looks at the lock state 1 s, 3 s and 7 s later and listens for the system's lock notification. If the screen never reports locked (and you did not unlock in between), the menu bar shows `Check lock` and a dialog tells you when it happened. *(On the one test system so far — Apple M4 Max, macOS 27.3, YubiKey 5Ci fw 5.2.6 — pull-to-lock took about 0.43–0.45 s in three timed trials and idle CPU read `0.0%`.)*
6. **Reports its real state to scripts.** `ithelp-smartcard-guard --status [--json]` reads what the *running* guard last recorded, checks that the process is alive, and says `AGENT_NOT_RUNNING` when it is not. Run as root (as MDM agents do) it reports on the user at the console. Exit codes: `0` armed, `1` running but not armed, `2` error state, `3` guard not running.

**API surface, in full:**

- **Public Apple frameworks:** `CryptoTokenKit` (`TKTokenWatcher`), `OpenDirectory` (`ODQuery`), `Security` (`SecItemCopyMatching`), `AppKit` (`NSStatusBar`, `NSWorkspace`, `NSAlert`), `CoreGraphics` (`CGSessionCopyCurrentDictionary`), `IOKit.pwr_mgt` (`IOPMAssertionDeclareUserActivity`), `SystemConfiguration` (`SCDynamicStoreCopyConsoleUser`), `libproc` (`proc_pidpath`).
- **Three undocumented macOS interfaces:**
  1. `SACLockScreenImmediate` in `/System/Library/PrivateFrameworks/login.framework` (resolved with `dlopen`/`dlsym`). If it cannot be resolved the guard **does not arm** and shows `Lock off`, rather than falling back to a screen saver that may not ask for a password.
  2. The `CGSSessionScreenIsLocked` key in the dictionary returned by the public `CGSessionCopyCurrentDictionary()`.
  3. The `com.apple.screenIsUnlocked` / `com.apple.screenIsLocked` distributed notifications. "Unlocked" is used only as a prompt to recheck keys; "locked" only to confirm a lock the guard itself just requested. Any process can post them. If "unlocked" stops arriving, the 30 s recheck covers for it.

---

## 4. Hardware Selection Guide

macOS local SmartCard login requires the **PIV (NIST SP 800-73)** applet over USB CCID. FIDO-only keys cannot be used for macOS login.

| Model | PIV / Walk-Away Compatible? | Notes & Recommendation |
|---|---|---|
| **YubiKey 5C NFC (`fw 5.8`, $58 USD)** | **Yes — Recommended** | Multi-protocol PIV + FIDO2/U2F + NFC, supports 6-digit PIV PINs, `AES192` PIV management key, modern curves (`Ed25519`/`X25519`), and CTAP 2.3 ([Yubico 5.8 release notes](https://www.yubico.com/product/yubikey-5c-nfc/)). *(Firmware is non-upgradable; check `ykman info` on older retail stock.)* |
| **YubiKey 5Ci / 5C / 5C Nano / 5 NFC** | **Yes** | Full PIV + FIDO2 multi-protocol support. (`5Ci` includes a Lightning connector.) |
| **YubiKey 5C NFC FIPS 140-3 (`fw 5.7.4`, CMVP #5291)** | **Regulated Environments Only** | Same crypto hardware validated to FIPS 140-3, with hardware-enforced restrictions documented in Yubico's [*YubiKey 5 FIPS (140-3) Technical Manual*](https://docs.yubico.com/hardware/yubikey/yk-tech-manual/yk5-fips-140-3.html): 8-character minimum complex PINs/PUKs, `AES`-only management key (`TDES` blocked), `X25519`/`RSA1024` blocked in PIV (`secp256k1` blocked in OpenPGP), `alwaysUV` permanently forced on FIDO2, legacy `FIDO U2F` disabled, and ships with **FIPS Approved Mode OFF** until initialized. *(Note: `scripts/provision-key.sh` targets standard non-FIPS keys; 8-character FIPS PIN login on macOS is untested here.)* |
| **YubiKey C Bio – FIDO Edition / Security Key Series** | **No (Use `MacLatch` for lock-only)** | FIDO2/U2F only — no PIV smart-card applet. *(Even on YubiKey Bio Multi-protocol Edition, PIV fingerprint use requires middleware unavailable for macOS login; treat PIV as PIN-only on macOS.)* |

---

## 5. Quick Start

### Prerequisites
- macOS 14+ with Swift 6 toolchain (`xcode-select --install`)
- Immediate screen-lock password enabled (*System Settings → Lock Screen → Require password after screen saver begins or display is turned off → Immediately*, or [`profiles/ITHelp-ScreenSaver-ImmediateLock.mobileconfig`](profiles/ITHelp-ScreenSaver-ImmediateLock.mobileconfig) via MDM)
- `ykman` (`brew install ykman`) if provisioning a fresh YubiKey's PIV certificates

### Option A: Install Guard Only (Already-Paired PIV YubiKey / CAC)

```bash
./scripts/install.sh          # builds, installs, then tells you whether the guard is armed
# or: ./scripts/install.sh --no-menubar
```

### Option B: Get a YubiKey Ready, Pair It, and Install

```bash
./scripts/provision-key.sh
```

Plug in one YubiKey and run that. It finds the key, tells you in plain words what is already on its smart-card side, and, if anything is, asks whether to keep it, erase it, or stop. Nothing is changed until you answer.

If you already know what you want, or have more than one key plugged in, say so up front:

A YubiKey has several separate compartments. This script only ever touches the smart-card (PIV) one. Website passkeys and their PIN, authenticator codes, OpenPGP and OTP are never read, changed or erased.

| Your key | What to run | What happens |
|---|---|---|
| PIV compartment is empty | `--serial <SERIAL>` | Sets it up: certificates, your PIN, a recovery code |
| Already has PIV certificates you use | `--serial <SERIAL> --use-existing-piv` | Keeps everything. Nothing is erased. Pairs and installs |
| Has PIV certificates you want replaced | `--serial <SERIAL> --wipe-existing-piv` | Erases PIV only, then sets it up |

Without one of the two flags, a key that already holds PIV certificates is left alone.

What the script does for you:
- Shows the key and its PIV contents before changing anything, and asks you to type the serial before erasing.
- Throws away anything already typed or pasted before each question, so stray text can never become an answer.
- Explains the PIN before asking for it: the factory PIN is `123456`, it is separate from the website/passkey PIN, three wrong tries block it, and forgetting it never locks you out of the Mac.
- Saves the 8-digit recovery code (PUK) in the **macOS Login Keychain** and reads it back *before* setting it on the key, then gets it filed where you keep passwords:
  - **1Password** (with its `op` command-line tool signed in): creates the entry for you and reads it back to check it.
  - **Apple Passwords** and **Chrome / Google Password Manager**: neither gives a script a way in, so it opens the app, puts the code on the clipboard, and tells you exactly what to type in each field. The clipboard copy is marked private and is cleared when you answer, or after three minutes.
- Numbers its 8 steps, and if it stops part-way it says what state the key is in.
- Ends by saying plainly whether the key is paired and the guard is armed.

### Which password is it asking for?

macOS and `ykman` both say "Password" and "PIN" without saying which one. During set-up and afterwards there are exactly three secrets, and this project always calls them by the same names:

| Name used here | What it is | Where you type it |
|---|---|---|
| **Mac login password** | What you type to log in to this Mac | The Touch ID / "Use Password…" dialog; the "login keychain" dialog; Terminal's bare `Password:` prompt; the lock screen when the key is out |
| **YubiKey PIN** | The 6 to 8 digits on the key's smart-card side, chosen during set-up | The "Enter PIN" dialog during pairing; the lock screen's `PIN` field when the key is in; Terminal's `Enter PIN for 'Certificate For PIV Authentication (…)':` prompt, which is what `sudo` shows once a paired key is plugged in |
| **Recovery code (PUK)** | 8 digits that un-block the YubiKey PIN after three wrong tries | Nowhere day to day. Saved once in your password manager |

Never asked for by any of this: your Apple Account (Apple ID) password, or the separate PIN the same YubiKey uses for websites and passkeys.

**A side effect worth knowing before you pair:** once a key is paired and plugged in, `sudo` in Terminal asks for the YubiKey PIN instead of your Mac login password. The text in quotes in that prompt is the certificate's name, not a hint about which secret to type. A wrong entry uses one of the PIN's three tries. Unplug the key and `sudo` goes back to `Password:` (your Mac login password).

Pairing shows up to four macOS dialogs in a row (titles as seen on macOS 27.3):

| # | Dialog says | What to do |
|---|---|---|
| 1 | "Do you want to connect the inserted SmartCard with the current user?" | Click **Pair**. Nothing to type |
| 2 | "SmartCard Pairing is trying to pair the current user with the SmartCard identity." | Touch ID, or **Use Password…** and your **Mac login password** |
| 3 | "SmartCard Pairing is trying to sign data. Enter PIN to continue with SmartCard Pairing." | Your **YubiKey PIN** |
| 4 | "SmartCard Pairing wants to use the "login" keychain. Please enter the keychain password." | Your **Mac login password** again |

`provision-key.sh` prints this walkthrough immediately before opening the first dialog.

If pairing fails with **"RSA signature verification failed, no match" (OSStatus -67808)**, macOS is still reading the certificates the key held *before* it was set up. The script has you unplug and replug the key and checks that macOS sees the new certificate before it opens the pairing dialog. If macOS is still behind, it restarts the smart-card service (`sudo killall ctkd`, which asks for your Mac login password) and checks again.

### After a restart

1. **Key plugged in: the login box says PIN.** That is your YubiKey PIN. On the Mac this was built on (Apple silicon, macOS 27.3, FileVault on) the PIN was accepted at the first login after every restart. A Mac password typed into a PIN box uses one of the PIN's three tries. Yubico notes that which card is accepted at that first screen can depend on which was used last ([*macOS login: Advanced topics*](https://support.yubico.com/hc/en-us/articles/19506639966236-YubiKey-for-macOS-login-Advanced-topics)); if the PIN is ever refused there, unplug the key and use your password.
2. **Key not plugged in: the box says Password.** That is your Mac login password. Touch ID does not work for the first login after a restart; that is Apple's rule ([If Touch ID isn't working on Mac](https://support.apple.com/102356)), not this guard's.
3. **The guard starts by itself** a few seconds after your desktop appears. It is registered to start at every login and to be restarted if it ever crashes or is killed. If you quit it yourself it stays quit (next point). It does not run at the login window; there is no session to protect yet.
4. **You can quit it.** The menu has **Quit Walk-Away Guard…**. It asks first, because while it is quit pulling the key does not lock the Mac. It starts again by itself at the next login.
5. **No shield in the menu bar?** Run `~/.local/libexec/ithelp-smartcard-guard --status`. It says whether the guard is installed, running, or has been switched off.

**The one way it silently stops:** macOS lists the guard in *System Settings > General > Login Items & Extensions* as `ithelp-smartcard-guard`, with a generic icon. It is **not** in the short "Open at Login" list at the top of that page; scroll down to the long list of background items. It has that plain name and icon because it is built on your Mac and not signed with an Apple developer certificate. If that switch is turned off, macOS stops the guard on the spot, stops starting it at login, and pulling the key stops locking the Mac. The shield disappears from the menu bar and nothing else tells you. Switch it back on and the guard starts again at once. Only you can turn it back on; this project deliberately does not, because Apple's position is that the switch belongs to the person at the keyboard. If the guard is installed but macOS is not running it, the installer starts nothing: it tells you to switch it on and waits. (Earlier versions started a switched-off guard without saying so. That was found on a real Mac and is recorded in [`docs/VERIFICATION.md`](docs/VERIFICATION.md).)

**This tool cannot read that switch, on purpose.** On the one Mac this was tried on (macOS 27.3), `launchctl` still listed a switched-off guard as enabled. The one command that does show the switch, `sfltool dumpbtm`, puts up "Allow administrator access for sfltool?" every time it runs. A lock tool that trains you to approve administrator prompts is worse than one that admits what it cannot see, so nothing here runs it. `--status` and the installer go by what needs no special rights: the guard is always kept running, so "installed but macOS is not running it" means it was stopped, and they tell you to check the switch first.

If you want to look yourself: `sfltool dumpbtm | grep -A6 "Name: ithelp-smartcard-guard"`. Expect that administrator prompt. On macOS 27.3 the line to read is `Disposition:`; `allowed` means on, `disallowed` means off.

**For IT administrators:** a device-management profile with the `com.apple.servicemanagement` payload and a `Label` rule for `tech.it-help.smartcard-guard` approves the item and stops users switching it off ([Apple Platform Deployment](https://support.apple.com/guide/deployment/dep07b92494/web)). Apple documents the rule types; that a `Label` rule covers a locally built, ad-hoc-signed tool is reported by administrators, not stated by Apple, and has not been tested here.

### Check Health / Uninstall

```bash
~/.local/libexec/ithelp-smartcard-guard --status          # exit 0 armed, 1 not armed, 2 error, 3 not running
~/.local/libexec/ithelp-smartcard-guard --status --json
swift test                                                # unit tests + bounded exhaustive check of the lock logic
./scripts/test-provision-flow.sh                          # provisioning decisions, against stand-in tools
./scripts/test-install-flow.sh                            # installer decisions, against stand-in tools
./scripts/uninstall.sh
```

Found a security problem? See [`SECURITY.md`](SECURITY.md).

Logs are written to `~/Library/Logs/ithelp-smartcard-guard.log`.

---

## License

Apache License 2.0 — see [`LICENSE`](LICENSE) and [`NOTICE`](NOTICE).
Published by Carey James Balboa / [IT Help San Diego Inc.](https://www.it-help.tech)
