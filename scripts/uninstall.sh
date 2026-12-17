#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Carey James Balboa / IT Help San Diego Inc.
set -euo pipefail

LABEL="tech.it-help.smartcard-guard"
PLIST_PATH="$HOME/Library/LaunchAgents/${LABEL}.plist"
BIN_PATH="$HOME/.local/libexec/ithelp-smartcard-guard"

launchctl unload "$PLIST_PATH" 2>/dev/null || true
rm -f "$PLIST_PATH" "$BIN_PATH"
echo "Uninstalled ${LABEL}. (SmartCard pairing itself is untouched; run 'sudo sc_auth unpair -u \$(whoami)' if you also want to unpair the token.)"
