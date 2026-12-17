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

`src/SmartCardGuard.swift` compiles under Swift 6 strict concurrency (`Package.swift`) to a native menu-bar accessory (`LimitLoadToSessionType = Aqua`, no Dock icon):

1. **Menu-Bar Armed / Unarmed Indicator & CLI `--status`:** Displays `lock.shield.fill` (**Armed**), `lock.open` (**Unarmed**), `exclamationmark.lock` (**Unarmed — Unpaired SmartCard Inserted**), or `lock.rotation` (**Locking…**), plus `ithelp-smartcard-guard --status [--json]` for scripts and MDM health checks. Pass `--no-menubar` to `scripts/install.sh` for headless menu-bar operation.
2. **Cryptographic Pairing Match:** Queries local `OpenDirectory` (`ODQuery`) for the current user's `;tokenidentity;<SHA1>` public-key hashes and intersects them against inserted PIV certificates (`SecItemCopyMatching`). Unpaired YubiKeys are ignored and flagged as unpaired in the menu bar.
3. **30-Second Stepped Login Retry + Post-Pair Auto-Arm:** Retries certificate reads over a ~30s stepped backoff (`0.25s → 15s`) when `ctkd` is still publishing certificates at login, and polls `OpenDirectory` for up to 2 minutes when a fresh token is inserted during `sc_auth` pairing so the very first walk-away arms automatically.
4. **Sleep/Wake Disarm & 400ms Hub Debounce:** Disarms cleanly on `NSWorkspace.willSleepNotification`, re-validates physical presence on `didWakeNotification`, and waits `400ms` on removal before checking `TKTokenWatcher.tokenIDs` to filter transient USB/Thunderbolt hub resets. *(On a single test system — Apple M4 Max, macOS 27.3, YubiKey 5Ci fw 5.2.6 — idle CPU measured `0.0%` and yank-to-lock measured `~430–450ms` across 3 timed trials.)*
5. **Fail-Closed Symbol Check & Complete API Surface Disclosure:**
   - **Public Apple Frameworks:** `CryptoTokenKit` (`TKTokenWatcher`), `OpenDirectory` (`ODQuery`), `Security` (`SecItemCopyMatching`), `AppKit` (`NSStatusBar`, `NSWorkspace`), `CoreGraphics` (`CGSessionCopyCurrentDictionary`), and `IOKit.pwr_mgt` (`IOPMAssertionDeclareUserActivity`).
   - **Three Undocumented macOS Interfaces:**
     1. `SACLockScreenImmediate` in `/System/Library/PrivateFrameworks/login.framework` (resolved via `dlopen`/`dlsym`). If this symbol cannot be resolved at startup, the guard **refuses to arm** and displays `Disabled — Lock API Unavailable` rather than falling back to a screen saver that might lack an enforced password prompt.
     2. `CGSSessionScreenIsLocked` dictionary key inside public `CGSessionCopyCurrentDictionary()`.
     3. `com.apple.screenIsUnlocked` `DistributedNotificationCenter` event (used solely as a hint to re-scan `TKTokenWatcher.tokenIDs` after unlock).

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
./scripts/install.sh          # includes menu-bar Armed/Unarmed icon
# or: ./scripts/install.sh --no-menubar
```

### Option B: Provision PIV Certificates on a Specific YubiKey + Pair + Install

```bash
./scripts/provision-key.sh --serial <YOUR_YUBIKEY_SERIAL>
```

Safety gates in `provision-key.sh`:
- Requires explicit `--serial <SERIAL>` (run without arguments to list connected keys).
- Inspects `ykman piv info` and **refuses** if any PIV slot already holds a certificate unless `--wipe-existing-piv` is explicitly passed.
- Requires typing the exact serial string interactively before resetting the PIV applet (FIDO2 passkeys, OATH, OpenPGP, and OTP are untouched).
- Stores the random 8-digit backup PIV PUK inside the encrypted **macOS Login Keychain** (`service = tech.it-help.smartcard-walkaway.piv-puk`) — copy it into `1Password` immediately so recovery never depends on a single Mac.

### Check Health / Uninstall

```bash
~/.local/libexec/ithelp-smartcard-guard --status --json
./scripts/uninstall.sh
```

Logs are written to `~/Library/Logs/ithelp-smartcard-guard.log`.

---

## License

Apache License 2.0 — see [`LICENSE`](LICENSE) and [`NOTICE`](NOTICE).
Published by Carey James Balboa / [IT Help San Diego Inc.](https://www.it-help.tech)
