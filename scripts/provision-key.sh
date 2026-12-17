#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Carey James Balboa / IT Help San Diego Inc.
set -euo pipefail

# One-Command PIV SmartCard Provisioner for YubiKey 5 Series (5C NFC / 5Ci / 5C)
# Resets ONLY the PIV applet (FIDO2 passkeys, OATH, and OTP are untouched),
# generates 10-year RSA-2048 certificates in slots 9a + 9d, stores a PIN-protected
# management key on-chip, prompts the user to choose their 6-8 digit unlock PIN,
# triggers macOS SmartCard Pairing, and installs the walk-away lock LaunchAgent.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
YKMAN="${YKMAN:-$(command -v ykman || echo "$HOME/.local/bin/ykman")}"

if [[ ! -x "$YKMAN" ]]; then
    echo "ERROR: ykman CLI not found. Install via: brew install ykman"
    exit 1
fi

osascript -e 'tell application "Yubico Authenticator" to quit' 2>/dev/null || true

SERIAL="$("$YKMAN" list --serials | head -n 1 | tr -d '[:space:]')"
if [[ -z "$SERIAL" ]]; then
    echo "ERROR: No PIV-capable YubiKey 5 Series detected on USB."
    exit 1
fi

FW_VER="$("$YKMAN" --device "$SERIAL" info | awk -F': ' '/Firmware version:/ {print $2}' | tr -d '[:space:]')"
MGM_ALGO="TDES"
if python3 - "$FW_VER" <<'PY'
import sys
parts = [int(x) for x in (sys.argv[1].split(".") + ["0", "0"])[:2] if x.isdigit()]
sys.exit(0 if tuple(parts) >= (5, 4) else 1)
PY
then
    MGM_ALGO="AES192"
fi

USER_FULL="$(id -F 2>/dev/null || whoami)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Provisioning PIV SmartCard on YubiKey Serial ${SERIAL} (fw ${FW_VER}, mgmt=${MGM_ALGO}) for ${USER_FULL}..."
echo "Note: Only the PIV applet is reset; FIDO2 passkeys, OATH, and OTP slots are untouched."
"$YKMAN" --device "$SERIAL" piv reset --force

NEW_PUK="$(python3 -c "import secrets; print(''.join(secrets.choice('0123456789') for _ in range(8)))")"
umask 077
PUK_FILE="$HOME/Documents/YubiKey-${SERIAL}-PIV-PUK.txt"
printf "YubiKey Serial %s PIV Unblock Code (PUK): %s\nGenerated: %s\n" \
    "$SERIAL" "$NEW_PUK" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$PUK_FILE"

"$YKMAN" --device "$SERIAL" piv access change-puk -p 12345678 -n "$NEW_PUK"
"$YKMAN" --device "$SERIAL" piv access change-management-key --protect -a "$MGM_ALGO" -P 123456 -m 010203040506070801020304050607080102030405060708 --force

"$YKMAN" --device "$SERIAL" piv keys generate -P 123456 -a RSA2048 9a "$TMP_DIR/9a.pub"
"$YKMAN" --device "$SERIAL" piv certificates generate -P 123456 -s "CN=${USER_FULL} macOS Login" -d 3650 9a "$TMP_DIR/9a.pub"

"$YKMAN" --device "$SERIAL" piv keys generate -P 123456 -a RSA2048 9d "$TMP_DIR/9d.pub"
"$YKMAN" --device "$SERIAL" piv certificates generate -P 123456 -s "CN=${USER_FULL} macOS Keychain" -d 3650 9d "$TMP_DIR/9d.pub"
"$YKMAN" --device "$SERIAL" piv objects generate -P 123456 ccc

echo ""
echo "Choose your 6-8 digit YubiKey macOS unlock PIN:"
"$YKMAN" --device "$SERIAL" piv access change-pin -P 123456

echo ""
echo "Opening macOS SmartCard Pairing dialog (click 'Pair' when prompted)..."
sc_auth pairing_ui -f || echo "If Focus mode hid the banner, unplug and re-insert the YubiKey once to click 'Pair'."

"$SCRIPT_DIR/install.sh"
echo "Backup PIV PUK saved (chmod 600) to: ${PUK_FILE}"
