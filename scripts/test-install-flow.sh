#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Carey James Balboa / IT Help San Diego Inc.
set -uo pipefail

# Runs install.sh against stand-in versions of swift, launchctl, codesign, sysadminctl and the
# guard, and checks what it does and says when macOS accepts, delays or refuses the start-up
# request. No Mac is involved: this checks the script's decisions, not what launchd really does.

REPO="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
FAILED=0
mkdir -p "$WORK/bin" "$WORK/built"

cat > "$WORK/built/ithelp-smartcard-guard" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
    --version) echo "ithelp-smartcard-guard stub"; echo "features: copy-secret" ;;
    --status) if [[ -e "$STUB/running" ]]; then echo "state: ARMED"; echo "Armed. Pull your key to lock."; else echo "state: AGENT_NOT_RUNNING"; exit 3; fi ;;
esac
STUB
cat > "$WORK/bin/swift" <<'STUB'
#!/usr/bin/env bash
case "$*" in *--show-bin-path*) echo "$STUB_BUILT" ;; esac
exit 0
STUB
cat > "$WORK/bin/launchctl" <<'STUB'
#!/usr/bin/env bash
echo "launchctl $*" >> "$STUB/log"
case "$1" in
    print)
        # An old copy can take a moment to go: each look uses up one "still there" token.
        if [[ -s "$STUB/lingering" ]]; then tail -n +2 "$STUB/lingering" > "$STUB/lingering.next"; mv "$STUB/lingering.next" "$STUB/lingering"; exit 0; fi
        # The person switches it back on after a few looks.
        if [[ -e "$STUB/returns" ]]; then
            if [[ -s "$STUB/returns" ]]; then tail -n +2 "$STUB/returns" > "$STUB/returns.next"; mv "$STUB/returns.next" "$STUB/returns"; exit 1; fi
            rm -f "$STUB/returns"; : > "$STUB/loaded"; : > "$STUB/running"
        fi
        [[ -e "$STUB/loaded" ]] ;;
    print-disabled)
        echo "disabled services = {"
        [[ "${STUB_DISABLED:-0}" == "1" ]] && [[ ! -e "$STUB/enabled" ]] && echo "		\"tech.it-help.smartcard-guard\" => disabled"
        # A look that misses the disable the first time (the command failing once).
        if [[ "${STUB_DISABLED_AFTER:-0}" == "1" ]]; then
            if [[ -e "$STUB/looked" ]]; then echo "		\"tech.it-help.smartcard-guard\" => disabled"; else : > "$STUB/looked"; fi
        fi
        # A real list is long. Enough lines after the match that a reader which stops at the
        # match leaves this stand-in writing into a closed pipe, every time.
        for n in $(seq 1 4000); do echo "		\"com.example.filler.$n\" => enabled"; done
        echo "}" ;;
    enable) : > "$STUB/enabled" ;;
    bootout) rm -f "$STUB/loaded" "$STUB/running" ;;
    bootstrap)
        if [[ "${STUB_BOOTSTRAP_FAILS:-0}" == "1" ]]; then echo "Bootstrap failed: 5: Input/output error" >&2; exit 5; fi
        : > "$STUB/loaded"; [[ "${STUB_BLOCKED:-0}" == "1" ]] || : > "$STUB/running" ;;
    load) [[ "${STUB_BLOCKED:-0}" == "1" ]] || { : > "$STUB/loaded"; : > "$STUB/running"; } ;;
esac
STUB
printf '#!/usr/bin/env bash\necho "screenLock delay is immediate" >&2\n' > "$WORK/bin/sysadminctl"
# This project must never run sfltool: it asks for administrator rights each time (seen on a
# real Mac as "Allow administrator access for sfltool?"). The stand-in only records being called.
printf '#!/usr/bin/env bash\necho "sfltool $*" >> "$STUB/log"\n' > "$WORK/bin/sfltool"
for tool in codesign plutil; do printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/bin/$tool"; done
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/bin/sleep"
chmod +x "$WORK/bin/"* "$WORK/built/ithelp-smartcard-guard"
export STUB_BUILT="$WORK/built"

run() { # run <name>   (extra environment comes from the caller)
    export STUB="$WORK/run-$1"; mkdir -p "$STUB/home"; : > "$STUB/log"
    [[ -n "${STUB_LINGER:-}" ]] && { : > "$STUB/loaded"; seq 1 "$STUB_LINGER" > "$STUB/lingering"; }
    if [[ -n "${STUB_PREINSTALLED:-}" ]]; then
        mkdir -p "$STUB/home/Library/LaunchAgents" "$STUB/home/.local/libexec"
        echo "old plist" > "$STUB/home/Library/LaunchAgents/tech.it-help.smartcard-guard.plist"
        echo "old copy" > "$STUB/home/.local/libexec/ithelp-smartcard-guard"
        if [[ -n "${STUB_QUIT:-}" ]]; then
            printf '#!/usr/bin/env bash\necho "state: AGENT_NOT_RUNNING"; echo "The walk-away guard was quit from its menu (2026-12-18T07:58:16Z)."; exit 3\n' > "$STUB/home/.local/libexec/ithelp-smartcard-guard"
            chmod +x "$STUB/home/.local/libexec/ithelp-smartcard-guard"
        fi
        [[ -n "${STUB_PRELOADED:-}" ]] && { : > "$STUB/loaded"; : > "$STUB/running"; }
        [[ -n "${STUB_RETURNS_AFTER:-}" ]] && seq 1 "$STUB_RETURNS_AFTER" > "$STUB/returns"
    fi
    OUT="$STUB/out"; LOG="$STUB/log"
    env HOME="$STUB/home" PATH="$WORK/bin:$PATH" bash "$REPO/scripts/install.sh" > "$OUT" 2>&1
    CODE=$?
}
check() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then echo "  ok    $what"; else echo "  FAIL  $what"; FAILED=1; fi; }
says() { grep -q -- "$1" "$OUT"; }
logged() { grep -q -- "$1" "$LOG"; }
not_logged() { ! grep -q -- "$1" "$LOG"; }
before() { [[ "$(grep -n -- "$1" "$LOG" | head -1 | cut -d: -f1)" -lt "$(grep -n -- "$2" "$LOG" | head -1 | cut -d: -f1)" ]]; }

echo "1. Ordinary install"
run plain
check "succeeds" test "$CODE" -eq 0
check "stops the old copy before starting the new one" before "launchctl bootout" "launchctl bootstrap"
check "uses the current start-up command" logged "launchctl bootstrap gui/"
check "does not need the older command" not_logged "launchctl load"
check "ends armed" says "DONE. The guard is running and ARMED"
check "warns what switching it off in Login Items does" says "stops starting at login"
check "writes the start-up file" test -s "$STUB/home/Library/LaunchAgents/tech.it-help.smartcard-guard.plist"
check "restarts the guard after a failure, not after a clean quit" bash -c "grep -A3 '<key>KeepAlive</key>' '$STUB/home/Library/LaunchAgents/tech.it-help.smartcard-guard.plist' | tr -d ' \n' | grep -q '<dict><key>SuccessfulExit</key><false/>'"

echo "2. The old copy takes a moment to stop"
STUB_LINGER=3 run linger
check "waits, then starts the new one" logged "launchctl bootstrap gui/"
check "ends armed" says "DONE. The guard is running and ARMED"

echo "3. macOS refuses the current command but accepts the older one"
STUB_BOOTSTRAP_FAILS=1 run oldway
check "says why, in macOS's own words" says "Bootstrap failed: 5"
check "falls back to the older command" logged "launchctl load "
check "without -w, which would undo a launchctl disable" not_logged "load -w"
check "ends armed" says "DONE. The guard is running and ARMED"

echo "4. macOS will not start it at all (what a switched-off Login Item looks like)"
STUB_BOOTSTRAP_FAILS=1 STUB_BLOCKED=1 run blocked
check "exits with an error" test "$CODE" -ne 0
check "says pulling the key will not lock" says "Pulling your key will NOT lock"
check "points at Login Items" says "Login Items & Extensions"
check "says only the person can flip that switch" says "will not do it for you"
check "never claims it is done" bash -c "! grep -q '^DONE' '$OUT'"

echo "5. As a step of provision-key.sh it never says DONE"
WALKAWAY_NESTED=1 run nested
check "succeeds" test "$CODE" -eq 0
check "no DONE" bash -c "! grep -q 'DONE' '$OUT'"
check "says the guard is running" says "The guard is running"

echo "6. Installed before, but macOS is not running it (what a switched-off Login Item looks like)"
STUB_PREINSTALLED=1 run stopped
check "exits with an error" test "$CODE" -ne 0
check "says macOS is not running it" says "installed, but macOS is not running it"
check "points at Login Items" says "Login Items & Extensions"
check "says it will not get round the switch" says "will not get round that switch"
check "says where on the page to look" says "NOT in the short 'Open at Login' list"
check "never asks macOS to start the guard" not_logged "launchctl bootstrap\\|launchctl load\\|launchctl enable\\|launchctl kickstart"
check "does not replace the installed program" grep -q "old copy" "$STUB/home/.local/libexec/ithelp-smartcard-guard"
check "says nothing was changed" says "nothing was changed"
check "never claims it is done" bash -c "! grep -q '^DONE' '$OUT'"

echo "7. The person switches it back on while the installer waits"
STUB_PREINSTALLED=1 STUB_RETURNS_AFTER=4 run comesback
check "succeeds" test "$CODE" -eq 0
check "says it is running again" says "It is running again"
check "then installs the new copy" bash -c "! grep -q 'old copy' '$STUB/home/.local/libexec/ithelp-smartcard-guard'"
check "ends armed" says "DONE. The guard is running and ARMED"

echo "8. Installed and running: an ordinary update"
STUB_PREINSTALLED=1 STUB_PRELOADED=1 run update
check "succeeds without waiting" bash -c "! grep -q 'macOS is not running it' '$OUT'"
check "ends armed" says "DONE. The guard is running and ARMED"

echo "9. Disabled with launchctl: says how to undo it, and does not undo it"
STUB_PREINSTALLED=1 STUB_DISABLED=1 run launchdoff
check "exits with an error" test "$CODE" -ne 0
check "gives the command to enable it" says "launchctl enable gui/"
check "does not run that command itself" not_logged "launchctl enable"

echo "10. Disabled with launchctl while still running: still does not undo it"
STUB_PREINSTALLED=1 STUB_PRELOADED=1 STUB_DISABLED=1 run launchdoffrunning
check "exits with an error" test "$CODE" -ne 0
check "says it is still running for now" says "still running for now"
check "gives the command to enable it" says "launchctl enable gui/"
check "does not stop the running guard" not_logged "launchctl bootout"
check "never asks macOS to start or enable anything" not_logged "launchctl bootstrap\\|launchctl load\\|launchctl enable"
check "does not replace the installed program" grep -q "old copy" "$STUB/home/.local/libexec/ithelp-smartcard-guard"
check "says nothing was changed" says "Nothing was changed"

echo "11. Disabled with launchctl, and the first look missed it: the older command is not used"
STUB_BOOTSTRAP_FAILS=1 STUB_DISABLED_AFTER=1 run launchdofflate
check "exits with an error" test "$CODE" -ne 0
check "never runs the older command" not_logged "launchctl load"
check "gives the command to enable it" says "launchctl enable gui/"
check "never claims it is done" bash -c "! grep -q '^DONE' '$OUT'"

echo "12. The earlier copy will not stop"
STUB_PREINSTALLED=1 STUB_PRELOADED=1 STUB_LINGER=50 run wontstop
check "exits with an error" test "$CODE" -ne 0
check "says the earlier copy did not stop" says "earlier copy of the guard did not stop"
check "does not replace the installed program" grep -q "old copy" "$STUB/home/.local/libexec/ithelp-smartcard-guard"
check "never asks macOS to start the new one" not_logged "launchctl bootstrap\\|launchctl load"
check "never claims it is done" bash -c "! grep -q 'DONE' '$OUT'"

echo "13. Quit from its menu earlier: installing says it is starting it again"
STUB_PREINSTALLED=1 STUB_PRELOADED=1 STUB_QUIT=1 run afterquit
check "succeeds" test "$CODE" -eq 0
check "says it was quit and is being started" says "quit from its menu earlier. Installing starts it again"
check "ends armed" says "DONE. The guard is running and ARMED"
STUB_PREINSTALLED=1 STUB_PRELOADED=1 run notquit
check "an ordinary update says nothing about a quit" bash -c "! grep -q 'quit from its menu' '$OUT'"

echo "14. Never installed, but a 'disabled' entry is left over in launchd"
STUB_DISABLED=1 run staledisabled
check "exits with an error" test "$CODE" -ne 0
check "does not claim it is installed" bash -c "! grep -q 'is installed, but' '$OUT'"
check "says the entry is left over" says "from an earlier install"
check "gives the command to enable it" says "launchctl enable gui/"

echo "15. Nothing in any run asked for administrator rights"
check "sfltool was never run" bash -c "! grep -rq '^sfltool' '$WORK'/run-*/log"
check "the scripts and the guard do not mention running it" bash -c "! grep -rn 'sfltool' '$REPO/scripts/install.sh' '$REPO/scripts/provision-key.sh' '$REPO/scripts/uninstall.sh' '$REPO/Sources/SmartCardGuard' | grep -v '^.*//' "

echo ""
if [[ "$FAILED" -eq 0 ]]; then echo "install.sh: all flow checks passed."; else echo "install.sh: FLOW CHECKS FAILED."; exit 1; fi
