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
        if [[ -s "$STUB/lingering" ]]; then sed -i '1d' "$STUB/lingering"; exit 0; fi
        [[ -e "$STUB/loaded" ]] ;;
    print-disabled)
        echo "disabled services = {"
        [[ "${STUB_DISABLED:-0}" == "1" ]] && [[ ! -e "$STUB/enabled" ]] && echo "		\"tech.it-help.smartcard-guard\" => disabled"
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
cat > "$WORK/bin/sfltool" <<'STUB'
#!/usr/bin/env bash
# Stand-in for `sfltool dumpbtm`, in the layout copied from a real Mac (macOS 27.3).
# STUB_BTM: on, off, absent, odd, hang, or "on-then-off" (on for the first look, off after).
echo "sfltool $*" >> "$STUB/log"
state="${STUB_BTM:-absent}"
if [[ "$state" == "on-then-off" ]]; then
    if [[ -e "$STUB/btm-looked" ]]; then state=off; else state=on; : > "$STUB/btm-looked"; fi
fi
[[ "$state" == "hang" ]] && exec /bin/sleep 30
record() { # <name> <disposition> <identifier>
    printf '\n #%s:\n                 UUID: 0000\n                 Name: %s\n          Disposition: %s\n           Identifier: %s\n      Executable Path: x\n' "$4" "$1" "$2" "$3"
}
record osascript "[disabled, allowed, notified] (0xa)" "8.ai.example.other" 5
case "$state" in
    on)  record ithelp-smartcard-guard "[enabled, allowed, not notified] (0x3)" "8.tech.it-help.smartcard-guard" 6 ;;
    off) record ithelp-smartcard-guard "[disabled, allowed, notified] (0xa)" "8.tech.it-help.smartcard-guard" 6 ;;
    odd) record ithelp-smartcard-guard "[paused] (0x9)" "8.tech.it-help.smartcard-guard" 6 ;;
esac
record osascript "[enabled, allowed, notified] (0xb)" "8.ai.example.another" 7
STUB
for tool in codesign plutil; do printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/bin/$tool"; done
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/bin/sleep"
chmod +x "$WORK/bin/"* "$WORK/built/ithelp-smartcard-guard"
export STUB_BUILT="$WORK/built"

run() { # run <name>   (extra environment comes from the caller)
    export STUB="$WORK/run-$1"; mkdir -p "$STUB/home"; : > "$STUB/log"
    [[ -n "${STUB_LINGER:-}" ]] && { : > "$STUB/loaded"; seq 1 "$STUB_LINGER" > "$STUB/lingering"; }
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

echo "2. The old copy takes a moment to stop"
STUB_LINGER=3 run linger
check "waits, then starts the new one" logged "launchctl bootstrap gui/"
check "ends armed" says "DONE. The guard is running and ARMED"

echo "3. macOS refuses the current command but accepts the older one"
STUB_BOOTSTRAP_FAILS=1 run oldway
check "says why, in macOS's own words" says "Bootstrap failed: 5"
check "falls back to the older command" logged "launchctl load -w"
check "ends armed" says "DONE. The guard is running and ARMED"

echo "4. macOS will not start it at all (what a switched-off Login Item looks like)"
STUB_BOOTSTRAP_FAILS=1 STUB_BLOCKED=1 run blocked
check "exits with an error" test "$CODE" -ne 0
check "says pulling the key will not lock" says "Pulling your key will NOT lock"
check "points at Login Items" says "Login Items & Extensions"
check "says only the person can flip that switch" says "will not do it for you"
check "never claims it is done" bash -c "! grep -q '^DONE' '$OUT'"

echo "5. It had been switched off, and the person runs the installer again"
STUB_DISABLED=1 run wasoff
check "says it had been switched off and is being switched back on" says "had been switched off"
check "enables it" logged "launchctl enable gui/"
check "ends armed" says "DONE. The guard is running and ARMED"
run neveroff
check "says nothing about switching back on when it never was off" bash -c "! grep -q 'had been switched off' '$OUT'"

echo "6. As a step of provision-key.sh it never says DONE"
WALKAWAY_NESTED=1 run nested
check "succeeds" test "$CODE" -eq 0
check "no DONE" bash -c "! grep -q 'DONE' '$OUT'"
check "says the guard is running" says "The guard is running"

echo "7. Switched OFF in Login Items: the installer does not override it (seen on a real Mac)"
STUB_BTM=off run switchedoff
check "exits with an error" test "$CODE" -ne 0
check "says it stopped and why" says "STOPPED: 'ithelp-smartcard-guard' is switched OFF"
check "says it will not override the switch" says "will not override that"
check "never asks macOS to start the guard" not_logged "launchctl bootstrap\|launchctl load\|launchctl enable"
check "never stops a running copy either" not_logged "launchctl bootout"
check "installs nothing" test ! -e "$STUB/home/.local/libexec/ithelp-smartcard-guard"
check "never claims it is done" bash -c "! grep -q '^DONE' '$OUT'"

echo "8. Listed as on, or not listed yet, or unreadable: the installer carries on"
STUB_BTM=on run listedon
check "listed as on: ends armed" says "DONE. The guard is running and ARMED"
STUB_BTM=odd run listedodd
check "a word it does not know is not read as off" says "DONE. The guard is running and ARMED"
STUB_BTM=hang run btmhang
check "a tool that never answers does not hang the installer" says "DONE. The guard is running and ARMED"

echo "9. Running now but listed as off afterwards: says it will not survive the next login"
STUB_BTM=on-then-off run offafter
check "exits with an error" test "$CODE" -ne 0
check "warns it will not start at the next login" says "will NOT start the next time you log in"
check "never claims it is done" bash -c "! grep -q '^DONE' '$OUT'"

echo ""
if [[ "$FAILED" -eq 0 ]]; then echo "install.sh: all flow checks passed."; else echo "install.sh: FLOW CHECKS FAILED."; exit 1; fi
