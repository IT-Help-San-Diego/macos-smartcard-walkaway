# macos-smartcard-walkaway

> *"Security is not secure when the user can't use."* — Carey James Balboa (2014)

Zero-lockout **PIV SmartCard walk-away dark lock** for macOS (YubiKey 5 Series & NIST SP 800-73 PIV tokens).

Pull your paired YubiKey out of USB when stepping away: **all displays lock and go dark in ~400ms while every application, server, SSH session, build, and local model keeps running untouched.** Plug the key back into dark displays on return: **monitors wake straight onto the PIN / Touch ID prompt** and automatically re-arm for the next walk-away. Lose or forget the YubiKey: **unlock normally with Touch ID or your macOS password — zero lockout cliff.**

---

## 1. The Soldier vs. Civilian Threat Model

Military and federal workstations deploy DoD CAC / PIV tokens with `enforceSmartCard = true` because a **recovery institution** sits down the hall: if a soldier loses or damages a CAC at lunch, a commander and a DEERS/RAPIDS office reissue credentials and recover FileVault escrow keys.

Importing `enforceSmartCard = true` onto an individual, founder, executive, or small-business Mac **without** a DEERS office creates catastrophic self-lockout:

- Per Yubico's [*macOS Login: Advanced Topics*](https://support.yubico.com/hc/en-us/articles/19506639966236-YubiKey-for-macOS-login-Advanced-topics), enabling `enforceSmartCard = true` on **Apple Silicon** binds FileVault pre-boot decryption exclusively to the ** single last-used smart card** at shutdown — rendering even a second paired backup YubiKey incapable of unlocking the disk on startup.
- On macOS 26.4+, cold-booting via PIV rather than password can also leave the user's Login Keychain locked across apps ([Yubico KB 360016649059](https://support.yubico.com/hc/en-us/articles/360016649059-YubiKey-for-macOS-login)).

Civilians need **the physical walk-away dead-man switch and fast 6-digit PIN unlock** of a CAC *while preserving* **Touch ID and password fallback** (`enforceSmartCard = false`).

---

## 2. Why Stock macOS `tokenRemovalAction = 1` Silently Fails

Apple documents `tokenRemovalAction = 1` in the `com.apple.security.smartcard` configuration profile payload (*"enables the screen saver when the user removes the smart card"*). In practice, users who boot or sign in with Touch ID or their password discover that unplugging their paired YubiKey does nothing (`Token removal action returning: 0` in `loginwindow` logs).

Disassembly of `/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow` (`-[TokenRemoval readTokenRemovalActionPref:]`) shows two gates:

1. `loginwindow` checks an internal `_registeredTokens` map populated by `-[TokenRemoval registerToken:forUser:]` — which only executes when the session was initiated from the **cold macOS Login Window using the SmartCard**. Unlocking `Ctrl+Cmd+Q` inside a password-started session leaves `_registeredTokens` empty (`cbz x20` early-return `0`).
2. When `_registeredTokens` is populated, `loginwindow` reads `tokenRemovalAction` from the `com.apple.screensaver` preference domain in addition to `com.apple.security.smartcard`.

`macos-smartcard-walkaway` bridges that gap cleanly inside the user session without requiring log-outs, reboots, or `enforceSmartCard`.

---

## 3. Architecture & Safety Guarantees

`src/SmartCardGuard.swift` compiles to a single ~50 KB native `arm64`/`x86_64` binary (~8.6 MB RSS, **0.0% idle CPU**) supervised by a user `LaunchAgent` (`tech.it-help.smartcard-guard`):

1. **Zero Lockout (`enforceSmartCard = false`):** Local OpenDirectory (`AuthenticationAuthority`) retains `;ShadowHash;` (password), `;SecureToken;` (FileVault + Touch ID), and `;tokenidentity;<SHA1>` (PIV YubiKey) side-by-side. Startup logs an explicit warning if `enforceSmartCard = true` is ever detected.
2. **Zero Hardcoded Serials or Hashes:** Dynamically queries local OpenDirectory (`ODQuery`) for the logged-in user's `;tokenidentity;<SHA1>` hashes and intersects them in-process against inserted PIV certificates (`SecItemCopyMatching`). Unplugging an unpaired YubiKey (e.g., a FIDO-only backup key or a client key being provisioned) never false-locks the workstation.
3. **400ms Hub/Dock Glitch Debounce:** Thunderbolt and USB hubs occasionally drop and re-enumerate ports in <200ms. On removal, the guard waits `400ms` and re-checks `TKTokenWatcher.tokenIDs` before locking.
4. **Locked-Screen Re-Plug & Auto-Wake:** When a paired key is re-inserted into sleeping/locked displays, macOS Keychain returns `errSecInteractionNotAllowed` (`-25308`) until unlock. The guard caches verified session token IDs, wakes dark displays directly onto the PIN / Touch ID prompt via `IOKit` (`IOPMAssertionDeclareUserActivity`), and re-verifies on `com.apple.screenIsUnlocked`.
5. **Coexists with Yubico Authenticator:** Because `TKTokenWatcher` observes hardware CCID slot presence via `usbsmartcardreaderd` (`ctkd`) while browsers use `FIDO HID`, walk-away lock fires reliably even if Yubico Authenticator is left open.
6. **API Surface Disclosure:** Token observation (`CryptoTokenKit`), identity matching (`OpenDirectory`, `Security`), session state (`CoreGraphics`), and display wake (`IOKit.pwr_mgt`) use public Apple SDK frameworks. Display-dark immediate lock invokes `SACLockScreenImmediate` in `login.framework` (the routine behind `Ctrl+Cmd+Q`) via runtime `dlsym` — avoiding link-time fragility — with an automatic fallback to `/System/Library/CoreServices/ScreenSaverEngine.app`.

---

## 4. Hardware Selection Guide

macOS local SmartCard login requires the **PIV (NIST SP 800-73)** applet over USB CCID. FIDO-only keys cannot be used for macOS login.

| Model | PIV / Walk-Away Compatible? | Notes & Recommendation |
|---|---|---|
| **YubiKey 5C NFC (`v5.8`)** | **Yes — Recommended** | IP68 crush-resistant fiberglass body, flat lanyard/keychain loop, contactless NFC for mobile, supports 6-digit PIV PINs, legacy U2F, modern curves (`Ed25519`/`X25519`), and CTAP 2.3. |
| **YubiKey 5Ci / 5C / 5C Nano / 5 NFC** | **Yes** | Full PIV + FIDO2 multi-protocol support. (`5Ci` includes a legacy Lightning tail.) |
| **YubiKey 5C NFC FIPS 140-3 (`v5.7.4`)** | **Yes (Regulated Only)** | Same crypto hardware with NIST CMVP validation, **at the cost of 5 hardware-enforced UX restrictions**: mandatory 8-character complex PINs, `alwaysUV` permanently forced on every website tap, legacy FIDO U2F disabled, `X25519`/`secp256k1` blocked, and ships uninitialized until CLI-configured. Use only when legally mandated by DoD/CMMC/federal contract. |
| **YubiKey C Bio – FIDO Edition / Security Key Series** | **No** | FIDO2/U2F only — no PIV smart-card applet. *(Note: even on YubiKey Bio Multi-protocol Edition, macOS lacks Yubico's Windows-only biometric minidriver and still uses a PIN for PIV.)* |

---

## 5. Quick Start (One Command)

### Prerequisites
- macOS 14+ (Apple Silicon or Intel) with Xcode Command Line Tools (`xcode-select --install`)
- `ykman` (`brew install ykman`) for initial PIV certificate provisioning (not required after setup)
- A PIV-capable YubiKey 5 Series plugged into USB

### Option A: Provision a Fresh YubiKey + Pair + Install Guard

```bash
chmod +x scripts/*.sh
./scripts/provision-key.sh
```

`provision-key.sh` resets **only** the PIV applet (leaving FIDO2 passkeys, OATH, and OTP untouched), stores a random PIN-protected management key (`AES192` on firmware 5.4+, `TDES` on 5.2–5.3), saves an 8-digit backup PUK (`chmod 600`) in `~/Documents/`, generates 10-year RSA-2048 certificates in slots `9a` (Authentication) and `9d` (Key Management), prompts you to pick your 6–8 digit unlock PIN, opens the macOS SmartCard **Pair** dialog, and installs the `LaunchAgent`.

### Option B: Install Guard Only (Already-Paired YubiKey / CAC)

```bash
./scripts/install.sh
```

### Uninstall

```bash
./scripts/uninstall.sh
```

Logs are written to `~/Library/Logs/ithelp-smartcard-guard.log`.

---

## License

Apache License 2.0 — see [`LICENSE`](LICENSE) and [`NOTICE`](NOTICE).
Published by Carey James Balboa / [IT Help San Diego Inc.](https://www.it-help.tech)
