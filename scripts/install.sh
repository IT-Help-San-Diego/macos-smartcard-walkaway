#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Carey James Balboa / IT Help San Diego Inc.
set -euo pipefail

# Compiles SmartCardGuard.swift locally for the host Mac architecture and installs
# a user-session LaunchAgent (RunAtLoad + KeepAlive). Never sets enforceSmartCard.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN_DIR="$HOME/.local/libexec"
BIN_PATH="$BIN_DIR/ithelp-smartcard-guard"
PLIST_DIR="$HOME/Library/LaunchAgents"
LABEL="tech.it-help.smartcard-guard"
PLIST_PATH="$PLIST_DIR/${LABEL}.plist"
LOG_PATH="$HOME/Library/Logs/ithelp-smartcard-guard.log"

mkdir -p "$BIN_DIR" "$PLIST_DIR" "$HOME/Library/Logs"

echo "[1/4] Compiling src/SmartCardGuard.swift (-O -warnings-as-errors)..."
swiftc -O -warnings-as-errors "$REPO_ROOT/src/SmartCardGuard.swift" -o "$BIN_PATH"
chmod 755 "$BIN_PATH"

if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
    codesign --force --sign "$CODESIGN_IDENTITY" "$BIN_PATH"
else
    codesign --force --sign - "$BIN_PATH"
fi

echo "[2/4] Ensuring immediate screen-saver password prompt (enforceSmartCard untouched)..."
defaults write com.apple.screensaver askForPassword -int 1
defaults write com.apple.screensaver askForPasswordDelay -int 0
defaults -currentHost write com.apple.screensaver tokenRemovalAction -int 1

echo "[3/4] Writing LaunchAgent ${PLIST_PATH}..."
cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BIN_PATH}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>StandardOutPath</key>
    <string>${LOG_PATH}</string>
    <key>StandardErrorPath</key>
    <string>${LOG_PATH}</string>
</dict>
</plist>
EOF
plutil -lint "$PLIST_PATH" >/dev/null

echo "[4/4] Loading LaunchAgent ${LABEL}..."
launchctl unload "$PLIST_PATH" 2>/dev/null || true
launchctl load -w "$PLIST_PATH"
launchctl start "${LABEL}" || true

sleep 1
echo "Installed and running. Recent log lines:"
tail -n 8 "$LOG_PATH" || true
