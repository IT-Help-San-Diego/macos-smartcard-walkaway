#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Carey James Balboa / IT Help San Diego Inc.
set -uo pipefail

# Runs provision-key.sh against stand-in versions of ykman, sc_auth, security and the guard, and
# checks the decisions it makes: when it refuses, when it erases, what it never touches, and the
# order of the recovery-code steps. No YubiKey and no Mac are involved, so this checks the
# script's logic only. It says nothing about whether the real tools accept these commands.

REPO="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
FAILED=0

mkdir -p "$WORK/bin" "$WORK/scripts" "$WORK/home/.local/libexec"
cp "$REPO/scripts/provision-key.sh" "$WORK/scripts/"
printf '#!/usr/bin/env bash\necho "[stub] install.sh ran" >> "$STUB/log"\n' > "$WORK/scripts/install.sh"
printf '#!/usr/bin/env bash\necho "state: ARMED"\necho "Armed. Pull your key to lock."\n' > "$WORK/home/.local/libexec/ithelp-smartcard-guard"

cat > "$WORK/bin/ykman" <<'STUB'
#!/usr/bin/env bash
echo "ykman $*" >> "$STUB/log"
case "$*" in
    *"piv info"*) cat "$STUB/piv-info" ;;
    *" info"*) echo "Device type: YubiKey 5C NFC"; echo "Firmware version: ${STUB_FW:-5.7.1}" ;;
    list*) echo "YubiKey 5C NFC (5.7.1) [OTP+FIDO+CCID] Serial: 11111111" ;;
esac
exit 0
STUB
cat > "$WORK/bin/sc_auth" <<'STUB'
#!/usr/bin/env bash
case "$1" in
    list) cat "$STUB/pairings" 2>/dev/null ;;
    pairing_ui) echo "sc_auth pairing_ui" >> "$STUB/log"; [[ "${STUB_PAIR_OK:-1}" == "1" ]] && echo "Hash: NEWPAIRING" >> "$STUB/pairings" ;;
esac
exit 0
STUB
cat > "$WORK/bin/security" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "add-generic-password" ]]; then
    [[ "${STUB_KEYCHAIN_FAILS:-0}" == "1" ]] && exit 1
    echo "security add-generic-password" >> "$STUB/log"
    while [[ $# -gt 0 ]]; do [[ "$1" == "-w" ]] && printf '%s' "$2" > "$STUB/keychain"; shift; done
elif [[ "$1" == "find-generic-password" ]]; then
    cat "$STUB/keychain" 2>/dev/null || exit 44
fi
STUB
for tool in osascript open sleep; do printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/bin/$tool"; done
printf '#!/usr/bin/env bash\ncat > "$STUB/clipboard"\n' > "$WORK/bin/pbcopy"
chmod +x "$WORK/bin/"* "$WORK/scripts/"* "$WORK/home/.local/libexec/ithelp-smartcard-guard"

PIV_EMPTY=$'PIV version: 5.7.1\nPIN tries remaining: 3/3\nCHUID: No data available'
PIV_BOTH=$'PIV version: 5.7.1\nPIN tries remaining: 3/3\nSlot 9A (AUTHENTICATION):\n  Subject DN: CN=Someone\nSlot 9D (KEY_MANAGEMENT):\n  Subject DN: CN=Someone'
PIV_ONLY_9D=$'PIV version: 5.7.1\nSlot 9D (KEY_MANAGEMENT):\n  Subject DN: CN=Someone'
PIV_DEFAULT_PIN=$'PIV version: 5.7.1\nWARNING: Using default PIN!\nSlot 9A (AUTHENTICATION):\n  Subject DN: CN=Someone\nSlot 9D (KEY_MANAGEMENT):\n  Subject DN: CN=Someone'

# run <name> <piv-info> <stdin> <args...>   (extra environment comes from the caller)
run() {
    local name="$1" piv="$2" input="$3"; shift 3
    export STUB="$WORK/run-$name"
    mkdir -p "$STUB"; : > "$STUB/log"; : > "$STUB/pairings"
    printf '%s\n' "$piv" > "$STUB/piv-info"
    OUT="$STUB/out"
    printf '%s' "$input" | env HOME="$WORK/home" PATH="$WORK/bin:$PATH" YKMAN="$WORK/bin/ykman" \
        bash "$WORK/scripts/provision-key.sh" "$@" > "$OUT" 2>&1
    CODE=$?
    LOG="$STUB/log"
}
check() { # check <description> <command...>
    local what="$1"; shift
    if "$@" >/dev/null 2>&1; then echo "  ok    $what"; else echo "  FAIL  $what"; FAILED=1; fi
}
exits() { [[ "$CODE" -eq "$1" ]]; }
nonzero() { [[ "$CODE" -ne 0 ]]; }
logged() { grep -q -- "$1" "$LOG"; }
not_logged() { ! grep -q -- "$1" "$LOG"; }
says() { grep -q -- "$1" "$OUT"; }
before() { [[ "$(grep -n -- "$1" "$LOG" | head -1 | cut -d: -f1)" -lt "$(grep -n -- "$2" "$LOG" | head -1 | cut -d: -f1)" ]]; }

echo "1. A key that already has certificates is left alone unless told otherwise"
run leave "$PIV_BOTH" "" --serial 11111111
check "exits with an error" nonzero
check "says the key was left alone" says "LEFT ALONE"
check "offers the keep-it option" says "--use-existing-piv"
check "never resets PIV" not_logged "piv reset"
check "never changes a PIN or recovery code" not_logged "piv access"

echo "2. Erasing needs the serial typed correctly"
run wrongserial "$PIV_BOTH" $'99999999\n' --serial 11111111 --wipe-existing-piv
check "exits with an error" nonzero
check "never resets PIV" not_logged "piv reset"

echo "3. Keeping what is on the key erases nothing"
run keep "$PIV_BOTH" $'n\n' --serial 11111111 --use-existing-piv
check "succeeds" exits 0
check "never resets PIV" not_logged "piv reset"
check "never changes the recovery code" not_logged "change-puk"
check "never generates keys" not_logged "keys generate"
check "does not change the PIN when told it is not the factory one" not_logged "change-pin"
check "installs the guard and pairs" logged "sc_auth pairing_ui"
check "reports paired" says "Paired."
check "warns that it does not know the recovery code" says "does not know it"

echo "4. Keeping a key that is still on the factory PIN makes the person change it"
run keepdefault "$PIV_DEFAULT_PIN" "" --serial 11111111 --use-existing-piv
check "succeeds" exits 0
check "changes the PIN" logged "piv access change-pin"
check "explains the factory PIN" says "123456"
check "never resets PIV" not_logged "piv reset"

echo "5. Nothing to keep on a key with no login certificate"
run nokeep "$PIV_ONLY_9D" "" --serial 11111111 --use-existing-piv
check "exits with an error" nonzero
check "never touches the key" not_logged "piv access"

echo "6. Fresh set-up: full run"
run fresh "$PIV_EMPTY" $'11111111\n4\n' --serial 11111111
check "succeeds" exits 0
check "resets PIV only" logged "piv reset --force"
check "never touches FIDO, OATH, OpenPGP or OTP" not_logged " fido \| oath \| openpgp \| otp "
check "saves the recovery code before setting it on the key" before "security add-generic-password" "change-puk"
check "the code set on the key is the code that was saved" grep -q -- "change-puk -p 12345678 -n $(cat "$STUB/keychain")" "$LOG"
check "the saved code is 8 digits" grep -qE '^[0-9]{8}$' "$STUB/keychain"
check "uses AES192 on firmware 5.7" logged "change-management-key --protect -a AES192"
check "explains the PIN before asking for it" says "Three wrong tries block the PIN"
check "asks the person to choose a PIN" logged "piv access change-pin -P 123456"
check "reports paired" says "Paired."
check "says the recovery code is not filed when the person defers" says "NOT FILED YET"

echo "7. Older firmware uses the older management-key type"
STUB_FW=5.2.6 run oldfw "$PIV_EMPTY" $'11111111\n4\n' --serial 11111111
check "uses TDES on firmware 5.2.6" logged "change-management-key --protect -a TDES"

echo "8. If the recovery code cannot be saved, it is never set on the key"
STUB_KEYCHAIN_FAILS=1 run nokeychain "$PIV_EMPTY" $'11111111\n' --serial 11111111
check "exits with an error" nonzero
check "says where it stopped" says "STOPPED while: saving the new recovery code"
check "says the key is at factory settings" says "factory settings"
check "never sets a recovery code on the key" not_logged "change-puk"
check "never changes the PIN" not_logged "change-pin"

echo "9. Filing the recovery code by hand clears the clipboard afterwards"
run filed "$PIV_EMPTY" $'11111111\n2\n\nSAVED\n' --serial 11111111
check "succeeds" exits 0
check "confirms it is filed" says "The recovery code is filed"
check "leaves the clipboard empty" test ! -s "$STUB/clipboard"

echo "10. Pairing that never happens is reported, not assumed"
STUB_PAIR_OK=0 run nopair "$PIV_EMPTY" $'11111111\n4\n' --serial 11111111
check "says it is not paired" says "NOT PAIRED YET"
check "does not claim it is paired" bash -c "! grep -q '^Paired\.' '$OUT'"

echo ""
if [[ "$FAILED" -eq 0 ]]; then echo "provision-key.sh: all flow checks passed."; else echo "provision-key.sh: FLOW CHECKS FAILED."; exit 1; fi
