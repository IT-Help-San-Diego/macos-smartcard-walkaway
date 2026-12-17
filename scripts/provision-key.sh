#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Carey James Balboa / IT Help San Diego Inc.
set -euo pipefail

# Confirmation-gated PIV SmartCard Provisioner for YubiKey 5 Series (5C NFC / 5Ci / 5C).
#
# Safety guarantees:
# - Requires explicit --serial <SERIAL> (never blindly wipes the first plugged-in key).
# - Inspects existing PIV slots first and refuses if any certificate is present unless
#   --wipe-existing-piv is passed AND the operator types the exact serial number.
# - Stores the backup 8-digit PIV PUK inside the encrypted macOS Login Keychain
#   (never writes plaintext PUK files into iCloud-synced ~/Documents).
# - Saves the PUK and reads it back before setting it on the key.
# - Says what it is doing at each step, and if it stops, says what state the key is in.
# - Waits for pairing to complete and tells you plainly if it did not.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
YKMAN="${YKMAN:-$(command -v ykman || echo "$HOME/.local/bin/ykman")}"
KEYCHAIN_SERVICE="tech.it-help.smartcard-walkaway.piv-puk"

usage() {
    cat <<EOF
Usage: $(basename "$0") --serial <SERIAL> [--wipe-existing-piv]

Connected YubiKeys:
EOF
    if [[ -x "$YKMAN" ]]; then
        "$YKMAN" list || true
    else
        echo "  (ykman not installed — run: brew install ykman)"
    fi
}

SERIAL=""
ALLOW_WIPE=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --serial)
            SERIAL="${2:-}"
            shift 2
            ;;
        --wipe-existing-piv)
            ALLOW_WIPE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1"
            usage
            exit 1
            ;;
    esac
done

if [[ ! -x "$YKMAN" ]]; then
    echo "ERROR: ykman CLI not found. Install via: brew install ykman"
    exit 1
fi

if [[ -z "$SERIAL" ]]; then
    echo "ERROR: --serial <SERIAL> is required so the wrong YubiKey is never wiped."
    echo ""
    usage
    exit 1
fi

osascript -e 'tell application "Yubico Authenticator" to quit' 2>/dev/null || true

echo "=== Inspecting YubiKey Serial ${SERIAL} ==="
DEVICE_INFO="$("$YKMAN" --device "$SERIAL" info)"
echo "$DEVICE_INFO"
echo ""
PIV_INFO="$("$YKMAN" --device "$SERIAL" piv info)"
echo "$PIV_INFO"
echo ""

if echo "$PIV_INFO" | grep -q "Subject DN:"; then
    if [[ "$ALLOW_WIPE" -ne 1 ]]; then
        echo "REFUSED: YubiKey ${SERIAL} already holds one or more PIV certificates (shown above)."
        echo "Re-run with --wipe-existing-piv ONLY if you intend to replace those PIV certificates."
        exit 1
    fi
fi

echo "WARNING: This will reset ONLY the PIV applet on YubiKey ${SERIAL}."
echo "         (FIDO2 passkeys, OATH TOTP, OpenPGP, and OTP slots are NOT touched.)"
read -r -p "Type the exact serial '${SERIAL}' to confirm PIV reset: " CONFIRMED_SERIAL
if [[ "$CONFIRMED_SERIAL" != "$SERIAL" ]]; then
    echo "Serial mismatch ('${CONFIRMED_SERIAL}' != '${SERIAL}'). Aborting untouched."
    exit 1
fi

FW_VER="$(echo "$DEVICE_INFO" | awk -F': ' '/Firmware version:/ {print $2}' | tr -d '[:space:]')"
MGM_ALGO="TDES"
if python3 - "$FW_VER" <<'PY'
import sys
parts = [int(x) for x in (sys.argv[1].split(".") + ["0", "0"])[:2] if x.isdigit()]
sys.exit(0 if tuple(parts) >= (5, 4) else 1)
PY
then
    MGM_ALGO="AES192"
fi

STAGE="starting"
on_error() {
    echo ""
    echo "STOPPED while: ${STAGE}"
    case "$STAGE" in
        "saving the new PUK"|"resetting the PIV applet")
            echo "The key's PIV applet is at factory settings (PIN 123456, PUK 12345678) or untouched."
            ;;
        *)
            echo "The key's PIV applet was reset and is only partly set up. Its PIN may still be the"
            echo "factory 123456. Do not use it as it is."
            ;;
    esac
    echo "Nothing on this Mac's login settings was changed. To start over, run:"
    echo "  $(basename "$0") --serial ${SERIAL} --wipe-existing-piv"
}
trap on_error ERR
step() { STAGE="$2"; printf '\n[%s/7] %s\n' "$1" "$3"; }

USER_NAME="$(whoami)"
USER_FULL="$(id -F 2>/dev/null || echo "$USER_NAME")"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

step 1 "resetting the PIV applet" "Resetting the PIV applet on YubiKey ${SERIAL} (firmware ${FW_VER})..."
"$YKMAN" --device "$SERIAL" piv reset --force

# The PUK is the only way to recover a blocked PIN, so it is saved and read back BEFORE it is
# set on the key. If saving fails, the key still has the factory PUK and nothing is lost.
step 2 "saving the new PUK" "Saving a new recovery code (PUK) in your login keychain..."
NEW_PUK="$(python3 -c "import secrets; print(''.join(secrets.choice('0123456789') for _ in range(8)))")"
security add-generic-password -U \
    -a "$SERIAL" \
    -s "$KEYCHAIN_SERVICE" \
    -l "YubiKey ${SERIAL} PIV PUK" \
    -w "$NEW_PUK" >/dev/null
SAVED_PUK="$(security find-generic-password -a "$SERIAL" -s "$KEYCHAIN_SERVICE" -w)"
if [[ "$SAVED_PUK" != "$NEW_PUK" ]]; then
    echo "The recovery code did not read back correctly from the keychain."
    false
fi
STAGE="setting the new PUK on the key"
"$YKMAN" --device "$SERIAL" piv access change-puk -p 12345678 -n "$NEW_PUK"

step 3 "protecting the management key" "Locking the key's management key behind the PIN (${MGM_ALGO})..."
"$YKMAN" --device "$SERIAL" piv access change-management-key --protect -a "$MGM_ALGO" -P 123456 -m 010203040506070801020304050607080102030405060708 --force

step 4 "generating login certificates" "Creating the login and keychain certificates on the key..."
"$YKMAN" --device "$SERIAL" piv keys generate -P 123456 -a RSA2048 9a "$TMP_DIR/9a.pub"
"$YKMAN" --device "$SERIAL" piv certificates generate -P 123456 -s "CN=${USER_FULL} macOS Login" -d 3650 9a "$TMP_DIR/9a.pub"

"$YKMAN" --device "$SERIAL" piv keys generate -P 123456 -a RSA2048 9d "$TMP_DIR/9d.pub"
"$YKMAN" --device "$SERIAL" piv certificates generate -P 123456 -s "CN=${USER_FULL} macOS Keychain" -d 3650 9d "$TMP_DIR/9d.pub"
"$YKMAN" --device "$SERIAL" piv objects generate -P 123456 ccc

step 5 "choosing the PIN" "Choose the PIN you will type to unlock this Mac (6 to 8 digits)."
echo "      You get 3 tries at the PIN before the key blocks it. Touch ID and your password"
echo "      keep working no matter what happens to the key."
"$YKMAN" --device "$SERIAL" piv access change-pin -P 123456
trap - ERR   # the key itself is now fully set up

step 6 "installing the guard" "Installing the walk-away guard..."
"$SCRIPT_DIR/install.sh" || echo "The guard did not install cleanly (see above). Pairing continues; re-run scripts/install.sh afterwards."

step 7 "pairing" "Pairing the key with your Mac account."
echo "      A macOS dialog asks to pair the smart card. Click 'Pair', then enter your Mac"
echo "      password and the PIN you just chose."
PAIRED_BEFORE="$(sc_auth list -u "$USER_NAME" 2>/dev/null | grep -c "Hash:" || true)"
sc_auth pairing_ui -f || echo "      If no dialog appeared (Focus mode hides it), unplug the key and plug it back in."

echo "      Waiting up to 3 minutes for you to finish pairing..."
PAIRED=0
for _ in $(seq 1 90); do
    NOW="$(sc_auth list -u "$USER_NAME" 2>/dev/null | grep -c "Hash:" || true)"
    if [[ "$NOW" -gt "$PAIRED_BEFORE" ]]; then
        PAIRED=1
        break
    fi
    sleep 2
done

echo ""
if [[ "$PAIRED" -eq 1 ]]; then
    echo "Paired. The guard notices within a couple of seconds and arms itself."
    sleep 4
    "$HOME/.local/libexec/ithelp-smartcard-guard" --status 2>/dev/null | sed -n '1,2p' || true
    echo ""
    echo "Try it now: pull the key (screen locks), plug it back in, unlock with your PIN."
else
    echo "NOT PAIRED YET. The key is ready, but macOS has not paired it with your account,"
    echo "so pulling it will not lock this Mac. Unplug the key, plug it back in, and click"
    echo "'Pair' in the macOS notification. The menu-bar icon turns into a shield once it is armed."
fi
echo ""
echo "ONE THING LEFT, and it matters: your recovery code (PUK) is in this Mac's login keychain."
echo "Copy it into your password manager now, so it survives the loss of this Mac:"
echo "  security find-generic-password -a '${SERIAL}' -s '${KEYCHAIN_SERVICE}' -w"
