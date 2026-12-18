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
# People look in the wrong place: the short list at the top of that page is "Open at Login",
# and the guard is not in it.
login_items_hint() {
    echo "  Where to look: it is NOT in the short 'Open at Login' list at the top of that page."
    echo "  Scroll down to the long list of background items and find 'ithelp-smartcard-guard'."
}

# True if launchd currently has the guard loaded in this login session.
guard_is_loaded() { launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; }
# True if launchd has been told not to start the guard (one of two ways macOS can block it;
# the Login Items switch is the other, and no supported command reads that one).
#
# The list is collected first and searched afterwards. Piping it straight into 'grep -q' is a
# trap under 'set -o pipefail': grep stops reading at the first match, launchctl can then be
# killed while still writing, and the pipeline reports failure, which reads here as "not
# disabled". Seen once in CI as a test that failed one run in four.
guard_is_switched_off() {
    local listed
    listed="$(launchctl print-disabled "$DOMAIN" 2>/dev/null)" || return 1
    grep -Eq "\"$LABEL\" => (disabled|true)" <<<"$listed"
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

# Do not start a guard that has been switched off.
#
# launchd keeps this guard loaded for as long as you are logged in at the Mac, whether it is
# running or was quit from its menu. If its start-up file is installed and launchd does NOT have it loaded, then
# macOS, or you, stopped it. The usual way is the switch in Login Items. An earlier version of
# this installer started the guard anyway in that state and said DONE (found on a real Mac);
# asking launchd to start it gets round that switch for the current login only.
#
# macOS gives no way to read that switch without asking for administrator rights, so this
# does not read it. It notices the stopped guard, says so, and waits for you.
# A guard disabled with launchctl stays disabled. This is checked whether or not the guard is
# still running: 'launchctl disable' leaves a running copy alone until the next login, and
# reinstalling over it would otherwise end in the older start-up command, which used to be
# run with -w and so cleared the disable (found in review, by reading; not seen on a Mac).
stop_if_disabled_with_launchctl() {
    guard_is_switched_off || return 0
    echo ""
    if guard_is_loaded; then
        echo "The walk-away guard was disabled with launchctl. It is still running for now, but"
        echo "macOS will not start it the next time you log in."
    elif [[ -e "$PLIST_PATH" ]]; then
        echo "The walk-away guard is installed, but macOS is not running it."
        echo "It was disabled with launchctl."
    else
        # Not installed, yet launchd still holds a "disabled" entry: one left by an earlier
        # install, since uninstalling does not clear it. (Wording fault found in review.)
        echo "The walk-away guard is not installed, but launchd still has it marked as disabled"
        echo "from an earlier install. While that entry is there, macOS will not start it."
    fi
    echo "This installer will not undo that. If you want it back, run this, then install.sh again:"
    echo "  launchctl enable $DOMAIN/$LABEL"
    echo "Nothing was changed."
    exit 1
}
stop_if_disabled_with_launchctl

if [[ -e "$PLIST_PATH" ]] && ! guard_is_loaded; then
    echo ""
    echo "The walk-away guard is installed, but macOS is not running it."
    echo "The usual reason: 'ithelp-smartcard-guard' is switched OFF in"
    echo "  $LOGIN_ITEMS"
    login_items_hint
    echo "This installer will not get round that switch. It is yours."
    echo ""
    echo "If you want the guard: switch it ON there now. It starts within a few seconds and"
    echo "this installer carries on by itself. Waiting up to 2 minutes..."
    BACK=0
    for _ in $(seq 1 60); do
        if guard_is_loaded; then BACK=1; break; fi
        sleep 2
    done
    if [[ "$BACK" -ne 1 ]]; then
        echo ""
        echo "STOPPED: the guard is still not running, so nothing was changed."
        echo "Pulling your key will NOT lock this Mac. Switch it on and run install.sh again."
        echo "(If you are connected from another computer, run this at the Mac itself.)"
        exit 1
    fi
    echo "It is running again. Carrying on."
fi

# Installing starts the guard. If the person quit it from its menu, say so, so that it does
# not come back without a word. (Found in review: a quit guard is still loaded in launchd, so
# nothing above stops, and it used to be restarted silently.)
if [[ -x "$BIN_PATH" ]]; then
    EARLIER_STATUS="$("$BIN_PATH" --status 2>/dev/null || true)"
    if grep -q "quit from its menu" <<<"$EARLIER_STATUS"; then
        echo ""
        echo "The walk-away guard was quit from its menu earlier. Installing starts it again."
    fi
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
# bootout returns before the old copy has fully gone, and starting the new one too soon fails,
# so wait until launchd no longer lists it.
launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do
    guard_is_loaded || break
    sleep 0.5
done
# If the earlier copy is still there, stop. Installing over it would leave the OLD program
# running, and the last step would then read its status and report the NEW one as working
# (found in review, by reading; not seen on a Mac).
if guard_is_loaded; then
    # No "nothing was changed" here: the request to stop it has already been sent.
    note "STOPPED: the earlier copy of the guard did not stop, so the new one was not installed."
    note "The earlier copy is still running."
    note "Run install.sh again. If it stops here again, log out, log back in, and run it once more."
    exit 1
fi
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
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>StandardOutPath</key>
    <string>${LOG_PATH}</string>
    <key>StandardErrorPath</key>
    <string>${LOG_PATH}</string>
</dict>
</plist>
EOF
# KeepAlive above: launchd restarts the guard if it crashes or is killed, but not after a clean
# exit. That is what lets "Quit Walk-Away Guard..." in its menu mean what it says. (launchd.plist
# man page: with SuccessfulExit false the job is restarted only when it did not exit with zero.)
plutil -lint "$PLIST_PATH" >/dev/null
STARTED=0
START_ERROR=""
for _ in 1 2 3; do
    if START_ERROR="$(launchctl bootstrap "$DOMAIN" "$PLIST_PATH" 2>&1)"; then STARTED=1; break; fi
    guard_is_loaded && { STARTED=1; break; }
    sleep 1
done
if [[ "$STARTED" -ne 1 ]]; then
    note "macOS did not accept the start-up request the current way (${START_ERROR:-no reason given})."
    # A legacy path: on the macOS versions this package supports, bootstrap is the supported
    # command and this is not expected to run. Kept in case bootstrap is refused.
    # No -w here: -w marks the job enabled, which would undo a 'launchctl disable'.
    if guard_is_switched_off; then
        note "STOPPED: the guard is disabled with launchctl, and this installer will not undo that."
        note "If you want it back, run this, then install.sh again:"
        note "  launchctl enable $DOMAIN/$LABEL"
        exit 1
    fi
    note "Trying the older way."
    launchctl load "$PLIST_PATH" 2>/dev/null || true
fi
note "macOS may show a 'Background Items Added' notice. That is this guard: leave it on."
note "If you ever switch 'ithelp-smartcard-guard' off in $LOGIN_ITEMS,"
note "the guard stops at once, stops starting at login, and pulling your key stops locking this Mac."
note "(It is in the long list lower down that page, not in 'Open at Login' at the top.)"

step 5 "Asking the running guard how it is doing..."
STATE="AGENT_NOT_RUNNING"
for _ in 1 2 3 4 5 6 7 8 9 10; do
    STATE="$("$BIN_PATH" --status 2>/dev/null | awk -F': ' '/^state:/ {print $2}')" || true
    # Give a plugged-in key a few seconds to finish its check before reporting.
    [[ -n "$STATE" && "$STATE" != "AGENT_NOT_RUNNING" && "$STATE" != "UNARMED_CHECKING_KEY" ]] && break
    sleep 1
done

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
        login_items_hint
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
