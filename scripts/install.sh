#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Carey James Balboa / IT Help San Diego Inc.
set -euo pipefail

# Compiles SmartCardGuard.swift locally for the host Mac architecture and installs
# a user-session LaunchAgent (LimitLoadToSessionType=Aqua, RunAtLoad + KeepAlive).
# Never sets enforceSmartCard.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN_DIR="$HOME/.local/libexec"
BIN_PATH="$BIN_DIR/ithelp-smartcard-guard"
PLIST_DIR="$HOME/Library/LaunchAgents"
LABEL="tech.it-help.smartcard-guard"
PLIST_PATH="$PLIST_DIR/${LABEL}.plist"
LOG_PATH="$HOME/Library/Logs/ithelp-smartcard-guard.log"

EXTRA_ARGS=()
if [[ "${1:-}" == "--no-menubar" ]]; then
    EXTRA_ARGS+=("<string>--no-menubar</string>")
fi

mkdir -p "$BIN_DIR" "$PLIST_DIR" "$HOME/Library/Logs"

echo "[1/4] Compiling SmartCardGuard (Swift 6 strict concurrency + -O -warnings-as-errors)..."
(cd "$REPO_ROOT" && swift build -c release >/dev/null)
swiftc -O -warnings-as-errors "$REPO_ROOT/src/SmartCardGuard.swift" -o "$BIN_PATH"
chmod 755 "$BIN_PATH"

if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
    codesign --force --sign "$CODESIGN_IDENTITY" "$BIN_PATH"
else
    codesign --force --sign - "$BIN_PATH"
fi

echo "[2/4] Checking macOS screen-lock configuration (enforceSmartCard left untouched)..."
defaults write com.apple.screensaver tokenRemovalAction -int 1
SCREENLOCK_STATE="$(sysadminctl -screenLock status 2>&1 || true)"
echo "      sysadminctl: ${SCREENLOCK_STATE}"
if ! echo "$SCREENLOCK_STATE" | grep -qi "immediate"; then
    echo "WARNING: Screen-lock password delay is NOT set to 'Immediate'."
    echo "         Open System Settings -> Lock Screen -> 'Require password after screen saver begins or display is turned off' -> Immediately"
    echo "         (or deploy profiles/ITHelp-ScreenSaver-ImmediateLock.mobileconfig via MDM)."
fi

echo "[3/4] Writing LaunchAgent ${PLIST_PATH}..."
EXTRA_XML=""
if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then
    EXTRA_XML="        ${EXTRA_ARGS[0]}"$'\n'
fi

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
${EXTRA_XML}    </array>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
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
sleep 0.3
launchctl load -w "$PLIST_PATH"
launchctl start "${LABEL}" || true

sleep 1
echo "Installed and running. Live health check:"
"$BIN_PATH" --status || true
