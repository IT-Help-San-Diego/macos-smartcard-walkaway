#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Carey James Balboa / IT Help San Diego Inc.
set -euo pipefail

# Builds the guard on this Mac and installs it as a per-user menu-bar agent.
# Changes nothing about how you log in: it never sets enforceSmartCard, and it does not
# touch pairing, FileVault, or your Mac login password.
#
# Usage: ./scripts/install.sh [--no-menubar]

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN_DIR="$HOME/.local/libexec"
BIN_PATH="$BIN_DIR/ithelp-smartcard-guard"
PLIST_DIR="$HOME/Library/LaunchAgents"
LABEL="tech.it-help.smartcard-guard"
PLIST_PATH="$PLIST_DIR/${LABEL}.plist"
LOG_PATH="$HOME/Library/Logs/ithelp-smartcard-guard.log"
DOMAIN="gui/$(id -u)"
LOGIN_ITEMS="System Settings > General > Login Items & Extensions"

# True if launchd currently has the guard loaded in this login session.
guard_is_loaded() { launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; }
# True if launchd has been told not to start the guard (one of two ways macOS can block it;
# the Login Items switch is the other, and no supported command reads that one).
guard_is_switched_off() {
    launchctl print-disabled "$DOMAIN" 2>/dev/null | grep -Eq "\"$LABEL\" => (disabled|true)"
}

# The switch in Login Items, as `sfltool dumpbtm` lists it: on, off, absent (never registered)
# or unknown. Seen on a real Mac: with this switch OFF, an earlier version of this installer
# started the guard anyway and said DONE. That overrode the person's own setting, so this is
# now read before anything is touched. sfltool gets 3 seconds: on one machine it never answered.
login_item_state() {
    local tmp pid waited=0
    tmp="$(mktemp)"
    ( sfltool dumpbtm > "$tmp" 2>/dev/null </dev/null ) &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if [[ "$waited" -ge 6 ]]; then kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; rm -f "$tmp"; echo unknown; return; fi
        sleep 0.5; waited=$((waited + 1))
    done
    if ! wait "$pid" || [[ ! -s "$tmp" ]]; then rm -f "$tmp"; echo unknown; return; fi
    awk -v want="$LABEL" '
        /^[[:space:]]*#/ { disp = "" }
        /Disposition:/   { disp = $0 }
        /Identifier:/    {
            id = $NF
            if (id == want || (length(id) > length(want) && substr(id, length(id) - length(want)) == "." want)) {
                found = 1
                if (disp ~ /\[enabled/) on++; else if (disp ~ /\[disabled/) off++; else odd++
            }
        }
        END { if (!found) print "absent"; else if (odd || (on && off)) print "unknown"; else if (off) print "off"; else print "on" }
    ' "$tmp"
    rm -f "$tmp"
}

MENUBAR_ARG=""
if [[ "${1:-}" == "--no-menubar" ]]; then
    MENUBAR_ARG=$'        <string>--no-menubar</string>\n'
fi

# Run as a step of provision-key.sh, the sub-steps are shown as bullets so they cannot be
# mistaken for that script's own numbered steps.
if [[ "${WALKAWAY_NESTED:-0}" == "1" ]]; then
    step() { printf '      - %s\n' "$2"; }
else
    step() { printf '\n[%s/5] %s\n' "$1" "$2"; }
fi
note() { printf '      %s\n' "$1"; }

if [[ "$(login_item_state)" == "off" ]]; then
    echo ""
    echo "STOPPED: 'ithelp-smartcard-guard' is switched OFF in"
    echo "  $LOGIN_ITEMS"
    echo "You, someone else, or macOS switched it off. This installer will not override that"
    echo "switch: it is yours. Nothing was changed."
    echo ""
    echo "If you want the guard: switch it ON there, then run this again."
    echo "Until then, pulling your key will NOT lock this Mac."
    exit 1
fi

step 1 "Building the guard on this Mac (about a minute the first time)..."
if ! command -v swift >/dev/null 2>&1; then
    note "The Swift compiler is missing. Run this, wait for it to finish, then run install.sh again:"
    note "  xcode-select --install"
    exit 1
fi
BUILD_LOG="$(mktemp)"
if ! (cd "$REPO_ROOT" && swift build -c release >"$BUILD_LOG" 2>&1); then
    note "The build failed. Nothing was installed or changed. Last lines of the build output:"
    tail -n 30 "$BUILD_LOG"
    exit 1
fi
rm -f "$BUILD_LOG"
BUILT="$(cd "$REPO_ROOT" && swift build -c release --show-bin-path)/ithelp-smartcard-guard"
mkdir -p "$BIN_DIR" "$PLIST_DIR" "$HOME/Library/Logs"

step 2 "Stopping any earlier copy and installing the new one..."
WAS_SWITCHED_OFF=0
guard_is_switched_off && WAS_SWITCHED_OFF=1
# bootout returns before the old copy has fully gone, and starting the new one too soon fails,
# so wait until launchd no longer lists it.
launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do
    guard_is_loaded || break
    sleep 0.5
done
cp -f "$BUILT" "$BIN_PATH"
chmod 755 "$BIN_PATH"
codesign --force --sign "${CODESIGN_IDENTITY:--}" "$BIN_PATH" 2>/dev/null || note "Could not re-sign the binary; continuing with the build's own signature."
note "Installed $("$BIN_PATH" --version | head -1) at $BIN_PATH"

step 3 "Checking the macOS screen-lock setting (nothing is changed)..."
SCREENLOCK_STATE="$(sysadminctl -screenLock status 2>&1 || true)"
if echo "$SCREENLOCK_STATE" | grep -qi "immediate"; then
    note "OK: macOS asks for your Mac login password (or YubiKey PIN, or Touch ID) immediately after sleep or screen saver."
else
    note "HEADS-UP: macOS is not set to ask for your Mac login password immediately."
    note "Pulling your key will still lock the screen. Closing the lid or the screen saver"
    note "on their own may not. To fix: System Settings > Lock Screen >"
    note "'Require password after screen saver begins or display is turned off' > Immediately."
fi

step 4 "Setting the guard to start whenever you log in..."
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
${MENUBAR_ARG}    </array>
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
if [[ "$WAS_SWITCHED_OFF" -eq 1 ]]; then
    note "This guard had been switched off. Installing it is you asking for it, so it is"
    note "switched back on now."
fi
launchctl enable "$DOMAIN/$LABEL" 2>/dev/null || true
STARTED=0
START_ERROR=""
for _ in 1 2 3; do
    if START_ERROR="$(launchctl bootstrap "$DOMAIN" "$PLIST_PATH" 2>&1)"; then STARTED=1; break; fi
    guard_is_loaded && { STARTED=1; break; }
    sleep 1
done
if [[ "$STARTED" -ne 1 ]]; then
    note "macOS did not accept the start-up request the current way (${START_ERROR:-no reason given})."
    note "Trying the older way."
    launchctl load -w "$PLIST_PATH" 2>/dev/null || true
fi
note "macOS may show a 'Background Items Added' notice. That is this guard: leave it on."
note "If you ever switch 'ithelp-smartcard-guard' off in $LOGIN_ITEMS,"
note "the guard stops at once, stops starting at login, and pulling your key stops locking this Mac."

step 5 "Asking the running guard how it is doing..."
STATE="AGENT_NOT_RUNNING"
for _ in 1 2 3 4 5 6 7 8 9 10; do
    STATE="$("$BIN_PATH" --status 2>/dev/null | awk -F': ' '/^state:/ {print $2}')" || true
    # Give a plugged-in key a few seconds to finish its check before reporting.
    [[ -n "$STATE" && "$STATE" != "AGENT_NOT_RUNNING" && "$STATE" != "UNARMED_CHECKING_KEY" ]] && break
    sleep 1
done

# The guard can be running now and still be barred from starting at the next login.
if [[ "$STATE" != "AGENT_NOT_RUNNING" && -n "$STATE" && "$(login_item_state)" == "off" ]]; then
    echo ""
    echo "WARNING: the guard is running now, but macOS lists 'ithelp-smartcard-guard' as switched"
    echo "OFF in $LOGIN_ITEMS."
    echo "It will NOT start the next time you log in or restart. Switch it on there to keep it."
    exit 1
fi

# As a step of provision-key.sh this is not the end, so it must not say DONE (a real
# first run showed "DONE." at step 7 of 8). One line, and the caller carries on.
if [[ "${WALKAWAY_NESTED:-0}" == "1" ]]; then
    case "$STATE" in
        AGENT_NOT_RUNNING|"")
            note "PROBLEM: the guard was installed but is not running. Pulling your key will NOT lock."
            note "Check that 'ithelp-smartcard-guard' is switched on in $LOGIN_ITEMS."
            note "It starts as soon as it is. The log may say more:  tail -n 20 '$LOG_PATH'"
            exit 1 ;;
        ARMED) note "The guard is running and already armed." ;;
        *)     note "The guard is running. It arms once the key is paired, which is the next step." ;;
    esac
    exit 0
fi

echo ""
case "$STATE" in
    ARMED)
        echo "DONE. The guard is running and ARMED: your paired key is plugged in."
        echo "Try it: pull the key (screen locks), plug it back in, then unlock with your"
        echo "YubiKey PIN (the lock screen's 'PIN' field) or Touch ID."
        ;;
    UNARMED_NO_KEY)
        echo "DONE. The guard is running. It is not armed because no paired key is plugged in."
        echo "Plug in your paired key and the menu-bar icon turns into a shield."
        ;;
    UNARMED_CHECKING_KEY|UNARMED_KEY_NOT_PAIRED)
        echo "DONE. The guard is running. It is not armed yet because this key is not paired"
        echo "with your Mac account (or is still being checked). The menu-bar icon turns into a"
        echo "shield once it is armed."
        ;;
    AGENT_NOT_RUNNING|"")
        echo "PROBLEM: the guard was installed but is not running. Pulling your key will NOT lock."
        echo "The usual reason: 'ithelp-smartcard-guard' is switched off in"
        echo "  $LOGIN_ITEMS"
        echo "Switch it on there and the guard starts at once. Only you can flip that switch; this"
        echo "script will not do it for you. The log may say more:  tail -n 20 '$LOG_PATH'"
        exit 1
        ;;
    *)
        echo "INSTALLED, but the guard is not armed (state: $STATE)."
        "$BIN_PATH" --status 2>/dev/null | sed -n '2p'
        echo "Click the menu-bar icon and choose 'Check Setup...' for what to do next."
        ;;
esac
echo "You can always unlock with Touch ID or your Mac login password, with or without the key."
