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
# - Waits for OpenDirectory SmartCard pairing to complete before verifying ARMED_READY.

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

USER_NAME="$(whoami)"
USER_FULL="$(id -F 2>/dev/null || echo "$USER_NAME")"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Resetting PIV applet on YubiKey ${SERIAL} (fw ${FW_VER}, mgmt=${MGM_ALGO})..."
"$YKMAN" --device "$SERIAL" piv reset --force

NEW_PUK="$(python3 -c "import secrets; print(''.join(secrets.choice('0123456789') for _ in range(8)))")"
"$YKMAN" --device "$SERIAL" piv access change-puk -p 12345678 -n "$NEW_PUK"
security add-generic-password -U \
    -a "$SERIAL" \
    -s "$KEYCHAIN_SERVICE" \
    -l "YubiKey ${SERIAL} PIV PUK" \
    -w "$NEW_PUK" >/dev/null

"$YKMAN" --device "$SERIAL" piv access change-management-key --protect -a "$MGM_ALGO" -P 123456 -m 010203040506070801020304050607080102030405060708 --force

"$YKMAN" --device "$SERIAL" piv keys generate -P 123456 -a RSA2048 9a "$TMP_DIR/9a.pub"
"$YKMAN" --device "$SERIAL" piv certificates generate -P 123456 -s "CN=${USER_FULL} macOS Login" -d 3650 9a "$TMP_DIR/9a.pub"

"$YKMAN" --device "$SERIAL" piv keys generate -P 123456 -a RSA2048 9d "$TMP_DIR/9d.pub"
"$YKMAN" --device "$SERIAL" piv certificates generate -P 123456 -s "CN=${USER_FULL} macOS Keychain" -d 3650 9d "$TMP_DIR/9d.pub"
"$YKMAN" --device "$SERIAL" piv objects generate -P 123456 ccc

echo ""
echo "Choose your 6-8 digit YubiKey macOS unlock PIN:"
"$YKMAN" --device "$SERIAL" piv access change-pin -P 123456

"$SCRIPT_DIR/install.sh"

echo ""
echo "Opening macOS SmartCard Pairing dialog (click 'Pair' and enter your password + PIN)..."
sc_auth pairing_ui -f || echo "If Focus mode hid the banner, unplug and re-insert the YubiKey once to click 'Pair'."

echo "Waiting up to 90s for macOS SmartCard pairing to complete for ${USER_NAME}..."
for _ in $(seq 1 45); do
    if sc_auth list -u "$USER_NAME" 2>/dev/null | grep -q "Hash:"; then
        echo "Pairing confirmed in OpenDirectory."
        break
    fi
    sleep 2
done

sleep 2
"$HOME/.local/libexec/ithelp-smartcard-guard" --status || true
echo ""
echo "PIV PUK stored encrypted in macOS Login Keychain (service='${KEYCHAIN_SERVICE}', account='${SERIAL}')."
echo "IMPORTANT: Copy the PUK into your password manager (1Password) now so it survives Mac loss:"
echo "  security find-generic-password -a '${SERIAL}' -s '${KEYCHAIN_SERVICE}' -w"
