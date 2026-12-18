#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Carey James Balboa / IT Help San Diego Inc.
set -euo pipefail

LABEL="tech.it-help.smartcard-guard"
PLIST_PATH="$HOME/Library/LaunchAgents/${LABEL}.plist"
BIN_PATH="$HOME/.local/libexec/ithelp-smartcard-guard"
STATE_DIR="$HOME/Library/Application Support/${LABEL}"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || launchctl unload "$PLIST_PATH" 2>/dev/null || true
rm -f "$PLIST_PATH" "$BIN_PATH"
rm -rf "$STATE_DIR"
defaults delete "$LABEL" 2>/dev/null || true

echo "Removed the walk-away guard. Pulling your key no longer locks this Mac."
echo ""
echo "Left in place on purpose (remove them yourself if you want them gone):"
echo "  - Your key's pairing with this account. To remove ONLY one key's pairing:"
HASHES="$(sc_auth list -u "$(whoami)" 2>/dev/null | awk '/Hash:/ {print $2}' || true)"
if [[ -n "$HASHES" ]]; then
    echo "    Your account has these smart cards paired. Copy the line for the one to remove:"
    for HASH in $HASHES; do
        echo "        sudo sc_auth unpair -u \"\$(whoami)\" -h $HASH"
    done
    echo "    (More than one line? Plug the key in and run 'sc_auth identities' to see which"
    echo "     hash is this key's.)"
else
    echo "        sc_auth list -u \"\$(whoami)\"                       (shows each paired key's Hash)"
    echo "        sudo sc_auth unpair -u \"\$(whoami)\" -h <HASH>      (removes that one)"
fi
echo "    Without -h, unpair removes EVERY smart card paired with your account."
echo "    What sudo will ask for:"
echo "      Key plugged in:  Enter PIN for 'Certificate For PIV Authentication (...)':"
echo "                       That is your YUBIKEY PIN (the digits you chose for the key)."
echo "                       It is not your Mac login password, whatever the name in quotes says."
echo "      Key unplugged:   Password:"
echo "                       That is your MAC LOGIN PASSWORD. Unpairing works with the key out."
echo "  - Any PIV PUK saved in your login keychain (service tech.it-help.smartcard-walkaway.piv-puk)."
echo "    Copy it to your password manager before deleting it."
echo "  - The log:   ~/Library/Logs/ithelp-smartcard-guard.log"
