# macos-smartcard-walkaway

> *"Security is not secure when the user can't use."* — Carey James Balboa (2014)

Fail-open **PIV SmartCard walk-away dark lock** + **6-digit PIN unlock** for macOS (YubiKey 5 Series & NIST SP 800-73 PIV tokens), with a menu-bar **Armed / Unarmed** state indicator.

> **Status (`v0.2.0` — Dogfood / Developer Release):** Validated on Apple Silicon (`M4 Max`, `macOS 27.3`) with a paired YubiKey 5Ci (`fw 5.2.6`). Suitable for personal and developer workstations today; see [`docs/MDM-AND-CLIENT-ROADMAP.md`](docs/MDM-AND-CLIENT-ROADMAP.md) for the notarized `.pkg`, MDM profile, and `fw 5.8` validation checklist before rolling out to managed client fleets.

Pull your paired YubiKey out of USB when stepping away: **displays lock and go dark while every application, server, SSH session, build, and local model keeps running.** Plug the key back into dark displays on return: **monitors wake onto the PIN / Touch ID prompt** and re-arm for the next walk-away. Lose or forget the YubiKey: **unlock normally with Touch ID or your macOS password (`enforceSmartCard = false`).**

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
2. **Says when it is not protecting you.** The menu-bar icon is a shield when armed and an open lock when no paired key is in. Whenever a key is plugged in but the guard is *not* armed, or something is wrong, words appear next to the icon (`Checking`, `Unarmed`, `Lock off`, `Check lock`). **Check Setup…** in the menu lists what is and is not in order, in plain language. A one-time welcome explains the icon on first run.
3. **Keeps trying to arm.** Certificate reads are retried over about 30 s (`0.25 s → 15 s`) while macOS is still publishing them at login, pairing is polled for 2 minutes after an insertion, and after that a plugged-in, unarmed key is rechecked every 30 s for as long as it stays in. That recheck is the only recurring timer; it does not run while the guard is armed or no key is in.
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
./scripts/provision-key.sh --serial <YOUR_YUBIKEY_SERIAL>
```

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
- Saves the 8-digit recovery code (PUK) in the **macOS Login Keychain** and reads it back *before* setting it on the key, then walks you through filing it where you keep passwords: 1Password, Apple Passwords, or Chrome/Google Password Manager.
- Numbers its 8 steps, and if it stops part-way it says what state the key is in.
- Ends by saying plainly whether the key is paired and the guard is armed.

### Which password is it asking for?

macOS and `ykman` both say "Password" and "PIN" without saying which one. During set-up and afterwards there are exactly three secrets, and this project always calls them by the same names:

| Name used here | What it is | Where you type it |
|---|---|---|
| **Mac login password** | What you type to log in to this Mac | The Touch ID / "Use Password…" dialog; the "login keychain" dialog; Terminal's bare `Password:` prompt; the lock screen when the key is out |
| **YubiKey PIN** | The 6 to 8 digits on the key's smart-card side, chosen during set-up | The "Enter PIN" dialog during pairing; the lock screen's `PIN` field when the key is in |
| **Recovery code (PUK)** | 8 digits that un-block the YubiKey PIN after three wrong tries | Nowhere day to day. Saved once in your password manager |

Never asked for by any of this: your Apple Account (Apple ID) password, or the separate PIN the same YubiKey uses for websites and passkeys.

Pairing shows up to four macOS dialogs in a row (titles as seen on macOS 27.3):

| # | Dialog says | What to do |
|---|---|---|
| 1 | "Do you want to connect the inserted SmartCard with the current user?" | Click **Pair**. Nothing to type |
| 2 | "SmartCard Pairing is trying to pair the current user with the SmartCard identity." | Touch ID, or **Use Password…** and your **Mac login password** |
| 3 | "SmartCard Pairing is trying to sign data. Enter PIN to continue with SmartCard Pairing." | Your **YubiKey PIN** |
| 4 | "SmartCard Pairing wants to use the "login" keychain. Please enter the keychain password." | Your **Mac login password** again |

`provision-key.sh` prints this walkthrough immediately before opening the first dialog.

If pairing fails with **"RSA signature verification failed, no match" (OSStatus -67808)**, macOS is still reading the certificates the key held *before* it was set up. The script has you unplug and replug the key and checks that macOS sees the new certificate before it opens the pairing dialog. If macOS is still behind, it restarts the smart-card service (`sudo killall ctkd`, which asks for your Mac login password) and checks again.

### Check Health / Uninstall

```bash
~/.local/libexec/ithelp-smartcard-guard --status          # exit 0 armed, 1 not armed, 2 error, 3 not running
~/.local/libexec/ithelp-smartcard-guard --status --json
swift test                                                # unit tests + bounded exhaustive check of the lock logic
./scripts/test-provision-flow.sh                          # provisioning decisions, against stand-in tools
./scripts/uninstall.sh
```

Logs are written to `~/Library/Logs/ithelp-smartcard-guard.log`.

---

## License

Apache License 2.0 — see [`LICENSE`](LICENSE) and [`NOTICE`](NOTICE).
Published by Carey James Balboa / [IT Help San Diego Inc.](https://www.it-help.tech)
