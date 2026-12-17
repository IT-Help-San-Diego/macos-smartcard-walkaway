# MDM & Managed Client Deployment Guide

`v0.2.0` is packaged for developer / single-Mac dogfooding (`~/.local/libexec/ithelp-smartcard-guard` + `~/Library/LaunchAgents/`). Before rolling out to managed client fleets, observe the following controls and remaining build gates.

---

## 1. Deliver Screen-Lock Policy via MDM (Not `defaults write`)

Since macOS 10.13.4, user-level `defaults write com.apple.screensaver askForPassword` is ignored by `loginwindow`. Always enforce immediate lock via MDM (`ManageEngine Endpoint Central`, `Jamf`, `Kandji`) using [`profiles/ITHelp-ScreenSaver-ImmediateLock.mobileconfig`](../profiles/ITHelp-ScreenSaver-ImmediateLock.mobileconfig):

- `PayloadType`: `com.apple.screensaver`
- `askForPassword`: `true`
- `askForPasswordDelay`: `0` (integer)

Verify on the target Mac with:

```bash
sysadminctl -screenLock status
# Expected: screenLock delay is immediate
```

---

## 2. Avoid Standalone `com.apple.security.smartcard` Profile Collisions

Apple's `com.apple.security.smartcard` payload specifies **`Duplicates allowed: False`** — only one SmartCard payload may exist on a Mac. Moreover, macOS already defaults to `allowSmartCard = true`, `UserPairing = true`, and `enforceSmartCard = false` out of the box.

- **Do not** manually install an unsigned `com.apple.security.smartcard` `.mobileconfig` on an MDM-enrolled client Mac.
- If your MDM already pushes a `com.apple.security.smartcard` payload, keep **`enforceSmartCard = false`** inside that single MDM payload so Touch ID and password recovery remain active on Apple Silicon.

---

## 3. Health Monitoring via MDM (`--status --json`)

`ithelp-smartcard-guard` includes a built-in synchronous health probe suitable for MDM custom scripts or monitoring checks:

```bash
~/.local/libexec/ithelp-smartcard-guard --status --json
```

Exit codes:
- `0` — `ARMED_READY` (paired PIV token currently inserted and lock symbol resolved)
- `1` — `UNARMED_NO_TOKEN` or `UNARMED_UNPAIRED_TOKEN_PRESENT`
- `2` — `ERROR_SYMBOL_UNAVAILABLE` (`SACLockScreenImmediate` could not be resolved on this macOS build)

---

## 4. Remaining Gates Before Client Production Rollout (`v1.0`)

1. **Signed & Notarized `.pkg` under Root-Owned Paths:** Package the binary at `/Library/Application Support/ITHelp/ithelp-smartcard-guard` (`root:wheel`, `0755`) with `/Library/LaunchAgents/tech.it-help.smartcard-guard.plist`, signed with an Apple Developer ID Application / Installer certificate and notarized (`xcrun notarytool`).
2. **Managed Login Items Payload (`com.apple.servicemanagement`):** Push a Managed Login Items MDM payload matching the Developer ID `TeamIdentifier` so macOS 13+ suppresses background-item banners on client machines.
3. **End-to-End Hardware Validation on `YubiKey 5C NFC (fw 5.8)`:** Exercise `scripts/provision-key.sh` (including the `AES192` management-key branch) end-to-end on physical `v5.8` stock, plus a 50-cycle sleep/wake/hub soak test.
4. **PIV PUK Custody:** Copy every provisioned key's 8-digit PIV PUK from the Login Keychain into the client's password manager (`1Password`) at provisioning time so PUK recovery does not depend solely on the local Mac.
5. **Cold Login-Window Control Arm:** With the guard unloaded, test cold Login-Window sign-in via PIV PIN + System Settings *"Turn on screen saver when login token is removed"* on macOS 27.3 to separate login-method gating from general OS behavior.
