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
trap '[[ -n "${KEEP_WORK:-}" ]] && echo "kept $WORK" || rm -rf "$WORK"' EXIT
FAILED=0

mkdir -p "$WORK/bin" "$WORK/scripts" "$WORK/home/.local/libexec"
cp "$REPO/scripts/provision-key.sh" "$WORK/scripts/"
printf '#!/usr/bin/env bash\necho "[stub] install.sh ran" >> "$STUB/log"\n' > "$WORK/scripts/install.sh"
cat > "$WORK/home/.local/libexec/ithelp-smartcard-guard" <<'STUB'
#!/usr/bin/env bash
echo "guard $*" >> "$STUB/log"
case "${1:-}" in
    --version) echo "ithelp-smartcard-guard stub"; [[ "${STUB_OLD_GUARD:-0}" == "1" ]] || echo "features: copy-secret" ;;
    --copy-secret) cat > "$STUB/clipboard"; cat "$STUB/clipboard" >> "$STUB/clipboard-history"; echo "" >> "$STUB/clipboard-history" ;;
    *) if [[ "${STUB_GUARD_UNARMED:-0}" == "1" ]]; then echo "state: UNARMED_KEY_NOT_PAIRED"; echo "Not armed. This key is not paired with your account."; exit 1; fi
       echo "state: ARMED"; echo "Armed. Pull your key to lock." ;;
esac
STUB

cat > "$WORK/bin/ykman" <<'STUB'
#!/usr/bin/env bash
echo "ykman $*" >> "$STUB/log"
case "$*" in
    *"keys generate"*) for last in "$@"; do :; done; cp "$STUB_PUBKEY" "$last" ;;
    *"certificates export"*) [[ "${STUB_NO_CERT:-0}" == "1" ]] && exit 1; for last in "$@"; do :; done; cp "$STUB_CERT" "$last" ;;
    *"piv info"*) cat "$STUB/piv-info" ;;
    *" info"*) echo "Device type: YubiKey 5C NFC"; echo "Firmware version: ${STUB_FW:-5.7.1}" ;;
    "list --serials") for n in ${STUB_SERIALS-11111111}; do echo "$n"; done ;;
    list*) echo "YubiKey 5C NFC (5.7.1) [OTP+FIDO+CCID] Serial: 11111111" ;;
esac
exit 0
STUB
cat > "$WORK/bin/sc_auth" <<'STUB'
#!/usr/bin/env bash
case "$1" in
    identities) echo "SmartCard: com.apple.pivtoken:STUB"; echo "Unpaired identities:"; cat "$STUB/identities" 2>/dev/null ;;
    list) cat "$STUB/pairings" 2>/dev/null ;;
    pairing_ui) echo "sc_auth pairing_ui" >> "$STUB/log"; [[ "${STUB_PAIR_OK:-1}" == "1" ]] && echo "Hash: ${STUB_PAIR_HASH:-$STUB_NEW_ID}" >> "$STUB/pairings" ;;
esac
exit 0
STUB
cat > "$WORK/bin/security" <<'STUB'
#!/usr/bin/env bash
# Every argument is logged, as `ps` would show it. Standard input is not.
echo "security $*" >> "$STUB/log"
if [[ "$1" == "-i" ]]; then
    [[ "${STUB_KEYCHAIN_FAILS:-0}" == "1" || "${STUB_NO_INTERACTIVE:-0}" == "1" ]] && exit 1
    read -r -a words
    [[ "${words[0]}" == "add-generic-password" ]] || exit 1
    for ((i = 0; i < ${#words[@]}; i++)); do [[ "${words[i]}" == "-w" ]] && printf '%s' "${words[i+1]}" > "$STUB/keychain"; done
elif [[ "$1" == "add-generic-password" ]]; then
    [[ "${STUB_KEYCHAIN_FAILS:-0}" == "1" ]] && exit 1
    while [[ $# -gt 0 ]]; do [[ "$1" == "-w" ]] && printf '%s' "$2" > "$STUB/keychain"; shift; done
elif [[ "$1" == "find-generic-password" ]]; then
    cat "$STUB/keychain" 2>/dev/null || exit 44
fi
STUB
cat > "$WORK/bin/op" <<'STUB'
#!/usr/bin/env bash
# Stand-in for 1Password's command-line tool. Arguments are logged; standard input is not.
[[ "${STUB_OP:-0}" == "1" ]] || exit 1
echo "op $*" >> "$STUB/log"
case "$*" in
    whoami) exit 0 ;;
    "item template get Password"*) echo '{"title":"","category":"PASSWORD","fields":[{"id":"password","type":"CONCEALED","purpose":"PASSWORD","label":"password","value":""},{"id":"notesPlain","type":"STRING","purpose":"NOTES","label":"notesPlain","value":""}]}' ;;
    "item create"*) for last in "$@"; do :; done; [[ "$last" == "-" ]] || exit 1
        cat > "$STUB/op-item"; echo '{"id":"stubitemid"}' ;;
    "item get stubitemid"*) [[ "${STUB_OP_READBACK:-good}" == "good" ]] || { echo "00000000"; exit 0; }
        python3 -c 'import json,sys; print(next(f["value"] for f in json.load(open(sys.argv[1]))["fields"] if f["id"]=="password"))' "$STUB/op-item" ;;
esac
STUB
cat > "$WORK/bin/sudo" <<'STUB'
#!/usr/bin/env bash
echo "sudo $*" >> "$STUB/log"
# Restarting the smart-card service is what makes macOS show the key's current certificates.
[[ "${STUB_FLUSH_WORKS:-1}" == "1" ]] && cp "$STUB_FRESH_IDENTITIES" "$STUB/identities"
exit 0
STUB
for tool in open sleep; do printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/bin/$tool"; done
cat > "$WORK/bin/osascript" <<'STUB'
#!/usr/bin/env bash
echo "osascript $*" >> "$STUB/log"
case "$*" in *"is running"*) [[ "${STUB_AUTH_OPEN:-0}" == "1" ]] && echo true || echo false ;; esac
exit 0
STUB
chmod +x "$WORK/bin/osascript"
printf '#!/usr/bin/env bash\necho "launchctl $*" >> "$STUB/log"\n[[ "$1" == "print" && "${STUB_GUARD_NOT_LOADED:-0}" == "1" ]] && exit 113\nexit 0\n' > "$WORK/bin/launchctl"
printf '#!/usr/bin/env bash\necho 501\n' > "$WORK/bin/id-stub"
printf '#!/usr/bin/env bash\necho "pbcopy" >> "$STUB/log"\ncat > "$STUB/clipboard"\ncat "$STUB/clipboard" >> "$STUB/clipboard-history"\necho "" >> "$STUB/clipboard-history"\n' > "$WORK/bin/pbcopy"
printf '#!/usr/bin/env bash\ncat "$STUB/clipboard" 2>/dev/null\n' > "$WORK/bin/pbpaste"
chmod +x "$WORK/bin/"* "$WORK/scripts/"* "$WORK/home/.local/libexec/ithelp-smartcard-guard"

# A real key pair, so the script's "what will macOS call this key" calculation is exercised.
export STUB_PUBKEY="$WORK/key.pub"
openssl genrsa 2048 2>/dev/null | openssl rsa -pubout 2>/dev/null > "$STUB_PUBKEY"
NEW_ID="$(openssl rsa -pubin -in "$STUB_PUBKEY" -RSAPublicKey_out -outform DER 2>/dev/null | openssl dgst -sha1 | awk '{print toupper($NF)}')"
# A certificate for the same key, as `ykman piv certificates export` would write it.
export STUB_CERT="$WORK/key.crt"
openssl genrsa 2048 2>/dev/null > "$WORK/key.priv"
openssl rsa -in "$WORK/key.priv" -pubout 2>/dev/null > "$STUB_PUBKEY"
openssl req -new -x509 -key "$WORK/key.priv" -subj "/CN=Someone YubiKey 11111111" -days 2 2>/dev/null > "$STUB_CERT"
NEW_ID="$(openssl rsa -pubin -in "$STUB_PUBKEY" -RSAPublicKey_out -outform DER 2>/dev/null | openssl dgst -sha1 | awk '{print toupper($NF)}')"
export STUB_NEW_ID="$NEW_ID"
OTHER_ID="0123456789ABCDEF0123456789ABCDEF01234567"
export STUB_FRESH_IDENTITIES="$WORK/identities-fresh"
printf '%s\tCertificate For PIV Authentication (Someone YubiKey 11111111)\n' "$NEW_ID" > "$STUB_FRESH_IDENTITIES"
STALE_IDENTITIES=$'49EC746AF8181F22BD9CEB7BBEA646E94E098A80\tCertificate For PIV Authentication (old)'

PIV_EMPTY=$'PIV version: 5.7.1\nPIN tries remaining: 3/3\nCHUID: No data available'
PIV_BOTH=$'PIV version: 5.7.1\nPIN tries remaining: 3/3\nSlot 9A (AUTHENTICATION):\n  Subject DN: CN=Someone\nSlot 9D (KEY_MANAGEMENT):\n  Subject DN: CN=Someone'
PIV_DATED=$'PIV version: 5.2.6\nSlot 9A (AUTHENTICATION):\n  Subject DN:       CN=Someone YubiKey 11111111\n  Issuer DN:        CN=Someone YubiKey 11111111\n  Not before:       2026-12-17T22:21:34+00:00\n  Not after:        2036-12-14T22:21:34+00:00\n\nSlot 9D (KEY_MANAGEMENT):\n  Subject DN:       CN=Someone YubiKey 11111111 key management\n  Not before:       2026-12-17T22:21:38+00:00'
PIV_ONLY_9D=$'PIV version: 5.7.1\nSlot 9D (KEY_MANAGEMENT):\n  Subject DN: CN=Someone'
PIV_DEFAULT_PIN=$'PIV version: 5.7.1\nWARNING: Using default PIN!\nSlot 9A (AUTHENTICATION):\n  Subject DN: CN=Someone\nSlot 9D (KEY_MANAGEMENT):\n  Subject DN: CN=Someone'

# run <name> <piv-info> <stdin> <args...>   (extra environment comes from the caller)
run() {
    local name="$1" piv="$2" input="$3"; shift 3
    export STUB="$WORK/run-$name"
    mkdir -p "$STUB"; : > "$STUB/log"; : > "$STUB/pairings"
    [[ -n "${STUB_SEED_PAIRINGS:-}" ]] && printf 'Hash: %s\n' "$STUB_SEED_PAIRINGS" > "$STUB/pairings"
    if [[ "${STUB_STALE:-0}" == "1" ]]; then printf '%s\n' "$STALE_IDENTITIES" > "$STUB/identities"; else cp "$STUB_FRESH_IDENTITIES" "$STUB/identities"; fi
    [[ -n "${STUB_SEED_KEYCHAIN:-}" ]] && printf '%s' "$STUB_SEED_KEYCHAIN" > "$STUB/keychain"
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
run keep "$PIV_BOTH" $'n\n\n' --serial 11111111 --use-existing-piv
check "succeeds" exits 0
check "never resets PIV" not_logged "piv reset"
check "never changes the recovery code" not_logged "change-puk"
check "never generates keys" not_logged "keys generate"
check "does not change the PIN when told it is not the factory one" not_logged "change-pin"
check "installs the guard and pairs" logged "sc_auth pairing_ui"
check "reports paired" says "Paired."
check "warns that it does not know the recovery code" says "does not know it"
check "names the Mac login password for the dialogs that want it" says "MAC LOGIN PASSWORD"
check "says which PIN the PIN dialog wants" says "the smart-card PIN already set on this key"
check "says the Apple Account password is never asked for" says "Apple Account"

echo "4. Keeping a key that is still on the factory PIN makes the person change it"
run keepdefault "$PIV_DEFAULT_PIN" $'\n' --serial 11111111 --use-existing-piv
check "succeeds" exits 0
check "changes the PIN" logged "piv access change-pin"
check "explains the factory PIN" says "123456"
check "never resets PIV" not_logged "piv reset"

echo "5. Nothing to keep on a key with no login certificate"
run nokeep "$PIV_ONLY_9D" "" --serial 11111111 --use-existing-piv
check "exits with an error" nonzero
check "never touches the key" not_logged "piv access"

echo "6. Fresh set-up: full run"
run fresh "$PIV_EMPTY" $'11111111\n\n\n\n4\n' --serial 11111111
check "succeeds" exits 0
check "resets PIV only" logged "piv reset --force"
check "never touches FIDO, OATH, OpenPGP or OTP" not_logged " fido \| oath \| openpgp \| otp "
check "saves the recovery code before setting it on the key" before "security -i" "change-puk"
check "the recovery code never appears on the keychain tool's command line" bash -c "! grep '^security' '$LOG' | grep -q \"\$(cat '$STUB/keychain')\""
check "the code set on the key is the code that was saved" grep -q -- "change-puk -p 12345678 -n $(cat "$STUB/keychain")" "$LOG"
check "the saved code is 8 digits" grep -qE '^[0-9]{8}$' "$STUB/keychain"
check "uses AES192 on firmware 5.7" logged "change-management-key --protect -a AES192"
check "certificate names say which key, and never 'login' or 'password'" bash -c "grep 'certificates generate' '$LOG' | grep -q 'YubiKey 11111111' && ! grep 'certificates generate' '$LOG' | grep -qi 'login\|password'"
check "warns that sudo will ask for the YubiKey PIN from now on" says "Enter PIN for 'Certificate For PIV Authentication"
check "explains the PIN before asking for it" says "Three wrong tries block the PIN"
check "asks the person to choose a PIN" logged "piv access change-pin -P 123456"
check "has the person unplug and replug before pairing" before "change-pin" "sc_auth pairing_ui"
check "confirms macOS sees the new certificate" says "OK: macOS sees the new certificate"
check "does not ask for administrator rights when macOS is up to date" not_logged "sudo"
check "walks through all four macOS dialogs" says "wants to use the \"login\" keychain"
check "tells the person which PIN dialog 3 wants" says "the 6 to 8 digits you chose a moment ago"
check "explains the lock screen's PIN and Password fields" says "then asks for 'PIN': that is your YUBIKEY PIN"
check "reports paired" says "Paired."
check "says the recovery code is not filed when the person defers" says "NOT FILED YET"
check "says how to file it later" says "--file-recovery-code"

echo "7. Older firmware uses the older management-key type"
STUB_FW=5.2.6 run oldfw "$PIV_EMPTY" $'11111111\n\n\n\n4\n' --serial 11111111
check "uses TDES on firmware 5.2.6" logged "change-management-key --protect -a TDES"

echo "8. If the recovery code cannot be saved, it is never set on the key"
STUB_KEYCHAIN_FAILS=1 run nokeychain "$PIV_EMPTY" $'11111111\n' --serial 11111111
check "exits with an error" nonzero
check "says where it stopped" says "STOPPED while: saving the new recovery code"
check "says the key is at factory settings" says "factory settings"
check "never sets a recovery code on the key" not_logged "change-puk"
check "never changes the PIN" not_logged "change-pin"

echo "9. Filing the recovery code by hand: private clipboard, cleared afterwards"
run filed "$PIV_EMPTY" $'11111111\n\n\n\n2\ny\n' --serial 11111111
check "succeeds" exits 0
check "confirms it is filed" says "The recovery code is filed"
check "the code was put on the clipboard" grep -qx -- "$(cat "$STUB/keychain")" "$STUB/clipboard-history"
check "it went through the guard's private-clipboard option" logged "guard --copy-secret"
check "tells the person it is marked private" says "marked private"
check "tells the person to leave the website empty" says "leave it empty"
check "warns that an existing entry may hold a dead code" says "paste over the old code"
# (A prompt is only printed to a real terminal, so this one is checked in the script itself.)
check "asks whether the code was pasted, not just whether an entry exists" grep -q "Did you PASTE the code" "$REPO/scripts/provision-key.sh"
check "gives the serial as the user name" says "User name:       11111111"
check "leaves the clipboard empty" test ! -s "$STUB/clipboard"
STUB_OLD_GUARD=1 run filed-oldguard "$PIV_EMPTY" $'11111111\n\n\n\n2\ny\n' --serial 11111111
check "an older guard is never asked for an option it lacks" not_logged "guard --copy-secret"
check "falls back to the ordinary clipboard" grep -qx -- "$(cat "$STUB/keychain")" "$STUB/clipboard-history"
check "does not claim the clipboard is private" bash -c "! grep -q 'marked private' '$OUT'"
check "leaves the clipboard empty" test ! -s "$STUB/clipboard"

echo "10. Pairing that never happens is reported, not assumed"
STUB_PAIR_OK=0 run nopair "$PIV_EMPTY" $'11111111\n\n\n\n4\n' --serial 11111111
check "says it is not paired" says "NOT PAIRED YET"
check "does not claim it is paired" bash -c "! grep -q '^Paired\.' '$OUT'"

echo "11. macOS still showing the key's old certificates (the failure seen on a real Mac)"
STUB_STALE=1 run stale "$PIV_BOTH" $'11111111\n\n\n\n\n\n4\n' --serial 11111111 --wipe-existing-piv
check "succeeds" exits 0
check "restarts the smart-card service" logged "sudo killall ctkd"
check "says the Terminal password prompt wants the Mac login password" says "That is your MAC LOGIN PASSWORD"
check "says it is not the YubiKey PIN" says "It is not the YubiKey PIN"
check "only opens pairing after the restart" before "sudo killall ctkd" "sc_auth pairing_ui"
check "reports paired" says "Paired."

echo "12. If macOS never catches up, pairing is not attempted"
STUB_STALE=1 STUB_FLUSH_WORKS=0 run stuck "$PIV_BOTH" $'11111111\n\n\n\n\n' --serial 11111111 --wipe-existing-piv
check "exits with an error" nonzero
check "says it stopped before pairing" says "STOPPED before pairing"
check "says the key itself is fine" says "The key itself is set up"
check "never opens the pairing dialog" not_logged "sc_auth pairing_ui"

echo "13. Filing the recovery code later, without touching the key"
STUB_SEED_KEYCHAIN=12345670 run fileonly "$PIV_BOTH" $'3\ny\n' --serial 11111111 --file-recovery-code
check "succeeds" exits 0
check "never talks to the key" not_logged "ykman"
check "confirms it is filed" says "The recovery code is filed"
check "leaves the clipboard empty" test ! -s "$STUB/clipboard"
run fileonly-none "$PIV_BOTH" "" --serial 11111111 --file-recovery-code
check "says so when this Mac holds no recovery code for the key" says "No recovery code for YubiKey"
check "exits with an error" nonzero

echo "14. 1Password through its command-line tool: code on standard input, then read back"
STUB_OP=1 STUB_SEED_KEYCHAIN=12345670 run op "$PIV_BOTH" $'1\n' --serial 11111111 --file-recovery-code
check "succeeds" exits 0
check "creates the item from standard input" logged "op item create --format json -"
check "the recovery code never appears on 1Password's command line" bash -c "! grep '^op' '$LOG' | grep -q 12345670"
check "the item holds the code" grep -q '"value": "12345670"' "$STUB/op-item"
check "the item has the title" grep -q 'YubiKey 11111111 PIV recovery code' "$STUB/op-item"
check "reads the item back" logged "op item get stubitemid"
check "says it was read back and matches" says "Read back from 1Password and checked"
check "never uses the clipboard" not_logged "pbcopy"

echo "15. 1Password read-back that does not match is not reported as filed"
STUB_OP=1 STUB_OP_READBACK=bad STUB_SEED_KEYCHAIN=12345670 run opbad "$PIV_BOTH" $'1\nn\n' --serial 11111111 --file-recovery-code
check "does not claim it was checked" bash -c "! grep -q 'Read back from 1Password and checked' '$OUT'"
check "tells the person to look in 1Password" says "could not be read back"
check "ends as not filed when the person says no" says "NOT FILED YET"

echo "16. A macOS that refuses the quiet keychain save still gets the code saved, and says so"
STUB_NO_INTERACTIVE=1 run noquiet "$PIV_EMPTY" $'11111111\n\n\n\n4\n' --serial 11111111
check "succeeds" exits 0
check "tells the person the code was briefly visible" says "visible to other programs"
check "the saved code is 8 digits" grep -qE '^[0-9]{8}$' "$STUB/keychain"
check "still saves before setting it on the key" before "security add-generic-password" "change-puk"

echo "17. Another key is already paired and this one fails to pair: not reported as done"
STUB_SEED_PAIRINGS="$OTHER_ID" STUB_PAIR_OK=0 run otherpaired-fail "$PIV_EMPTY" $'11111111\n\n\n\n4\n' --serial 11111111
check "says it is not paired" says "NOT PAIRED YET"
check "never says you are done" bash -c "! grep -qi 'you are done' '$OUT'"
check "does not claim it is paired" bash -c "! grep -q '^Paired\.' '$OUT'"
check "says the existing pairing is another key" says "None of them is this key"

echo "18. macOS records a pairing for a different card: not counted as this key"
STUB_PAIR_HASH="$OTHER_ID" run wrongcard "$PIV_EMPTY" $'11111111\n\n\n\n4\n' --serial 11111111
check "says it is not paired" says "NOT PAIRED YET"
check "says the new pairing is for a different card" says "for a different smart card"
check "does not claim it is paired" bash -c "! grep -q '^Paired\.' '$OUT'"

echo "19. Another key is already paired and this one pairs: judged by this key's identity"
STUB_SEED_PAIRINGS="$OTHER_ID" run otherpaired-ok "$PIV_EMPTY" $'11111111\n\n\n\n4\n' --serial 11111111
check "reports paired" says "Paired."
check "this key's identity is in the account's pairings" grep -q "$NEW_ID" "$STUB/pairings"

echo "20. This key is already paired: says so and opens no dialogs"
STUB_SEED_PAIRINGS="$NEW_ID" run already "$PIV_BOTH" $'n\n' --serial 11111111 --use-existing-piv
check "succeeds" exits 0
check "says this key is already paired" says "This key is already paired with your account"
check "shows the identity it matched" says "$NEW_ID"
check "never opens the pairing dialog" not_logged "sc_auth pairing_ui"

echo "21. Identity cannot be worked out: a new pairing is reported as unconfirmed, not as success"
STUB_NO_CERT=1 run unknownid "$PIV_BOTH" $'n\n\n' --serial 11111111 --use-existing-piv
check "says it cannot confirm the pairing is for this key" says "CANNOT CONFIRM"
check "does not claim it is paired" bash -c "! grep -q '^Paired\.' '$OUT'"

echo "23. Paired but the guard has not armed: never told to rely on pulling the key (seen on a real Mac)"
STUB_GUARD_UNARMED=1 run paired-unarmed "$PIV_EMPTY" $'11111111\n\n\n\n4\n' --serial 11111111
check "reports the pairing" says "^Paired\."
check "says the guard has not armed" says "has NOT ARMED yet"
check "does not say try it now" bash -c "! grep -q 'Try it now' '$OUT'"
check "does not say pulling the key locks" bash -c "! grep -q 'pull the key and the screen locks' '$OUT'"
run paired-armed "$PIV_EMPTY" $'11111111\n\n\n\n4\n' --serial 11111111
check "when the guard is armed, says try it now" says "Try it now"
check "shows the armed state next to it" says "Guard:          ARMED"

echo "24. Guided start: no options at all, key found and described in plain words"
run guided-empty "$PIV_EMPTY" $'11111111\n\n\n\n4\n'
check "succeeds" exits 0
check "finds the key without being told its serial" says "serial 11111111"
check "says the smart card was never set up" says "never set up"
check "does not call an empty key's set-up an erase" bash -c "! grep -q 'This will ERASE' '$OUT'"
check "does not dump the key's internals" bash -c "! grep -q 'PIV version' '$OUT'"
check "offers the detail on request" says "--verbose"
check "reaches the closing card" says "YOU ARE SET UP"

echo "25. Guided start: a key already in use gets the keep-or-erase question before anything changes"
run guided-keep "$PIV_BOTH" $'1\nn\n\n'
check "succeeds" exits 0
check "says the smart card is already in use" says "ALREADY IN USE"
check "asks the question in plain words" says "Which of these is true"
check "names what the smart card holds" says "                CN=Someone"
check "keeping erases nothing" not_logged "piv reset"
check "keeping pairs the key" logged "sc_auth pairing_ui"
check "says this script does not hold the recovery code" says "not set by this script"
run guided-erase "$PIV_BOTH" $'2\n11111111\n\n\n\n4\n'
check "choosing erase still needs the serial typed" logged "piv reset --force"
check "says it will erase" says "This will ERASE"
run guided-erase-wrongserial "$PIV_BOTH" $'2\n99999999\n'
check "erase with the wrong serial typed changes nothing" not_logged "piv reset"
run guided-stop "$PIV_BOTH" $'3\n'
check "choosing stop changes nothing" not_logged "piv access\|piv reset\|pairing_ui"
check "choosing stop explains how to tell" says "Not sure which applies"
run guided-blank "$PIV_BOTH" ""
check "no answer changes nothing" not_logged "piv access\|piv reset\|pairing_ui"

run guided-dated "$PIV_DATED" $'3\n'
check "shows each certificate with the day it was made" says "CN=Someone YubiKey 11111111  (made 2026-12-17)"
check "shows the second certificate too" says "key management  (made 2026-12-17)"

echo "26. Guided start with no key, or more than one"
STUB_SERIALS="" run guided-none "$PIV_EMPTY" ""
check "no key: says to plug one in" says "No YubiKey found"
check "no key: exits with an error" nonzero
STUB_SERIALS="11111111 22222222" run guided-two "$PIV_EMPTY" ""
check "two keys: never guesses" says "More than one YubiKey"
check "two keys: touches neither" not_logged "piv"

echo "27. The run reads cleanly: no tool chatter, one closing card"
run tidy "$PIV_EMPTY" $'11111111\n\n\n\n4\n' --serial 11111111
check "restarts the guard after pairing so it arms at once" before "sc_auth pairing_ui" "launchctl kickstart"
STUB_GUARD_NOT_LOADED=1 STUB_GUARD_UNARMED=1 run tidy-stopped "$PIV_EMPTY" $'11111111\n\n\n\n4\n' --serial 11111111
check "a guard macOS is not running is never restarted behind the person's back" not_logged "launchctl kickstart"
check "and the card says it is not armed" says "PAIRED, BUT NOT ARMED YET"
run tidy "$PIV_EMPTY" $'11111111\n\n\n\n4\n' --serial 11111111
check "says the dialogs may not come in order" says "GO BY EACH DIALOG'S TITLE"
check "names the recovery code and says PUK once in the step" says "Yubico calls it the PUK"
check "try-it-now comes after the recovery code step" bash -c "[ \$(grep -n 'ONE THING LEFT' '$OUT' | cut -d: -f1) -lt \$(grep -n 'Try it now' '$OUT' | cut -d: -f1) ]"
check "closing card says the code is not filed when it is not" says "Recovery code:  NOT FILED YET"
check "closing card shows the guard's own state" says "Guard:          ARMED"
check "closing card shows the status command with a short path" says "Check it any time:   ~/.local/libexec/ithelp-smartcard-guard --status"
check "closing card says how to check and remove" says "Remove it:"
check "closing card says a plugged-in key means a PIN box after a restart" says "Key plugged in: the login box says PIN"
check "closing card says no key means the password box" says "Key not plugged in: the box says Password"
check "closing card warns about typing the Mac password into a PIN box" says "uses one of the PIN's three tries"
check "closing card says the guard starts by itself after a restart" says "the guard starts by itself"
run tidy-1p "$PIV_EMPTY" $'11111111\n\n\n\n1\ny\n' --serial 11111111
check "says when 1Password's command-line tool is missing" says "is not installed or not signed in"
check "closing card says filed when it is" says "Recovery code:  filed"
STUB_PAIR_OK=0 run tidy-notpaired "$PIV_EMPTY" $'11111111\n\n\n\n4\n' --serial 11111111
check "closing card never says set up when not paired" bash -c "! grep -q 'YOU ARE SET UP' '$OUT'"
check "closing card says not finished" says "NOT FINISHED: NOT PAIRED"
check "nested installer never says DONE" bash -c "sed -n '/WALKAWAY_NESTED:-0}\" == \"1\" \]\]; then/,/^fi/p' '$REPO/scripts/install.sh' > '$WORK/nested.txt'; test -s '$WORK/nested.txt' && ! grep -q 'DONE' '$WORK/nested.txt'"

echo "28. Yubico Authenticator: closed only if open, and never without saying so"
STUB_AUTH_OPEN=1 run auth-open "$PIV_EMPTY" $'11111111\n\n\n\n4\n'
check "succeeds" exits 0
check "says it is closing the app" says "Closing the Yubico Authenticator app"
check "closes it" logged "to quit"
check "says so before looking at the key" bash -c "[[ \$(grep -n 'Closing the Yubico' '$OUT' | head -1 | cut -d: -f1) -lt \$(grep -n 'Looking at your YubiKey' '$OUT' | head -1 | cut -d: -f1) ]]"
run auth-closed "$PIV_EMPTY" $'11111111\n\n\n\n4\n'
check "app not open: nothing is closed" not_logged "to quit"
check "app not open: nothing is said about it" bash -c "! grep -q 'Yubico Authenticator' '$OUT'"

echo "22. Uninstall guidance removes one key's pairing, not all of them"
check "shows how to unpair by hash" grep -q -- '-h <HASH>' "$REPO/scripts/uninstall.sh"
check "says which secret sudo wants with the key in and out" bash -c "grep -q 'YUBIKEY PIN' '$REPO/scripts/uninstall.sh' && grep -q 'MAC LOGIN PASSWORD' '$REPO/scripts/uninstall.sh'"
check "warns that unpair without a hash removes every pairing" grep -q 'removes EVERY smart card' "$REPO/scripts/uninstall.sh"
check "never offers the unscoped command" bash -c "! grep -E 'sc_auth unpair -u [^ ]+\\\"\$' '$REPO/scripts/uninstall.sh' | grep -v -- '-h'"

echo ""
if [[ "$FAILED" -eq 0 ]]; then echo "provision-key.sh: all flow checks passed."; else echo "provision-key.sh: FLOW CHECKS FAILED."; exit 1; fi
