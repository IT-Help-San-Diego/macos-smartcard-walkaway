#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Carey James Balboa / IT Help San Diego Inc.
set -euo pipefail

# Gets a YubiKey 5 Series key ready to unlock this Mac with a PIN, pairs it with your account,
# and installs the walk-away guard.
#
# A YubiKey has several separate compartments. This script only ever touches the smart-card
# (PIV) one. Website passkeys and their PIN (FIDO2), authenticator codes (OATH), OpenPGP and
# the OTP slots are never read, changed or erased.
#
# Three situations, three behaviours:
#   * The PIV compartment is empty            -> set it up (default).
#   * It already holds certificates you use   -> keep them: --use-existing-piv
#   * It holds certificates you want replaced -> erase PIV only: --wipe-existing-piv
# Without one of those two flags, a key that already holds PIV certificates is left alone.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
YKMAN="${YKMAN:-$(command -v ykman || echo "$HOME/.local/bin/ykman")}"
KEYCHAIN_SERVICE="tech.it-help.smartcard-walkaway.piv-puk"
GUARD_BIN="$HOME/.local/libexec/ithelp-smartcard-guard"
CLIPBOARD_NOTE=""

usage() {
    cat <<EOF
Usage: $(basename "$0")                         Guided. Finds your key, tells you what is on
                                               it, and asks what you want to do.
       $(basename "$0") --serial <SERIAL> [--use-existing-piv | --wipe-existing-piv]
       $(basename "$0") --serial <SERIAL> --file-recovery-code

  --serial <SERIAL>     Which YubiKey. Needed only when more than one is plugged in, or with
                        --file-recovery-code.
  --use-existing-piv    Keep the PIV certificates and PIN already on the key. Nothing is erased.
  --wipe-existing-piv   Erase the PIV compartment only and set it up fresh.
                        (Passkeys, authenticator codes and other compartments are untouched.)
  --file-recovery-code  Only walk through filing this key's recovery code in your password
                        manager. Does not touch the key.
  --verbose             Show everything ykman reports about the key.

Connected YubiKeys:
EOF
    if [[ -x "$YKMAN" ]]; then
        "$YKMAN" list || true
    else
        echo "  (ykman not installed. Run: brew install ykman)"
    fi
}

SERIAL=""
ALLOW_WIPE=0
USE_EXISTING=0
FILE_ONLY=0
VERBOSE=0
PAIR_RESULT="not_paired"
FILED="no"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --serial)
            SERIAL="${2:-}"
            shift
            [[ $# -gt 0 ]] && shift
            ;;
        --wipe-existing-piv) ALLOW_WIPE=1; shift ;;
        --use-existing-piv) USE_EXISTING=1; shift ;;
        --file-recovery-code) FILE_ONLY=1; shift ;;
        --verbose) VERBOSE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1"; usage; exit 1 ;;
    esac
done

if [[ ! -x "$YKMAN" ]]; then
    echo "ERROR: the ykman tool was not found. Install it with: brew install ykman"
    exit 1
fi
if [[ -z "$SERIAL" && "$FILE_ONLY" -eq 1 ]]; then
    echo "ERROR: --file-recovery-code needs --serial <SERIAL>, to know which key's code to file."
    exit 1
fi
if [[ -z "$SERIAL" ]]; then
    # Guided start: find the key instead of making the person look up its serial.
    FOUND="$("$YKMAN" list --serials 2>/dev/null | grep -E '^[0-9]+$' || true)"
    COUNT="$(printf '%s\n' "$FOUND" | grep -c . || true)"
    if [[ "$COUNT" -eq 0 ]]; then
        echo "No YubiKey found. Plug your YubiKey in and run this again."
        echo "(Nothing was changed.)"
        exit 1
    elif [[ "$COUNT" -eq 1 ]]; then
        SERIAL="$FOUND"
    else
        echo "More than one YubiKey is plugged in:"
        "$YKMAN" list || true
        echo ""
        echo "Unplug the ones you do not want to set up and run this again, or name one:"
        echo "  $(basename "$0") --serial <SERIAL>"
        echo "(Nothing was changed.)"
        exit 1
    fi
fi
if [[ "$ALLOW_WIPE" -eq 1 && "$USE_EXISTING" -eq 1 ]]; then
    echo "ERROR: choose one of --use-existing-piv or --wipe-existing-piv, not both."
    exit 1
fi

USER_NAME="$(whoami)"
USER_FULL="$(id -F 2>/dev/null || echo "$USER_NAME")"

# ---------------------------------------------------------------------------------------------
# Shared pieces
# ---------------------------------------------------------------------------------------------

# Three secrets come up in this script. They are always called by these names:
#   MAC LOGIN PASSWORD  what you type to log in to this Mac. Not your Apple Account password.
#   YUBIKEY PIN         the 6 to 8 digits set on this key's smart-card side.
#   RECOVERY CODE       the 8-digit PUK that un-blocks the YubiKey PIN. Never typed day to day.

# Throws away anything already typed or pasted before a question is asked, so stray text
# (the tail of a pasted command, say) can never become the answer.
drain_input() {
    [[ -t 0 ]] || return 0
    python3 -c 'import os, select
while select.select([0], [], [], 0)[0]:
    if not os.read(0, 4096):
        break' 2>/dev/null || true
}

ask() { # ask <variable> <prompt>
    drain_input
    local _reply=""
    read -r -p "$2" _reply || _reply=""
    printf -v "$1" '%s' "$_reply"
}

explain_pin() {
    cat <<'EOF'
      About the YUBIKEY PIN you are about to choose:
      - Every YubiKey leaves the factory with the smart-card PIN 123456. Anyone who picks up
        the key knows that, so it is replaced now.
      - It is a different PIN from the one you may use for websites and passkeys. Changing one
        does not change the other.
      - It is not your Mac login password and not your Apple Account password.
      - Use 6 to 8 digits you will remember and that are not your birthday or 123456.
      - Three wrong tries block the PIN. The recovery code un-blocks it.
      - Forgetting the PIN never locks you out of this Mac. Touch ID and your Mac login
        password always work. You only lose the PIN shortcut until the key is set up again.
EOF
}

# macOS asks for two different secrets across four dialogs, and labels them loosely.
# The dialog titles below are as seen on macOS 27.3.
explain_pairing_dialogs() {
    local pin_words="$1"
    cat <<EOF
      macOS now shows up to four dialogs. They ask for two different things. They
      usually come in this order, but one can open on top of another or be skipped, so
      GO BY EACH DIALOG'S TITLE, not by counting. What goes in each:

      1. "Do you want to connect the inserted SmartCard with the current user?"
           Click Pair. Nothing to type.

      2. "SmartCard Pairing is trying to pair the current user with the SmartCard identity."
           Use Touch ID, or click "Use Password..." and type your MAC LOGIN PASSWORD
           (what you type to log in to this Mac).

      3. "SmartCard Pairing is trying to sign data. Enter PIN to continue."
           Type your YUBIKEY PIN: ${pin_words}.

      4. "SmartCard Pairing wants to use the "login" keychain. Please enter the keychain password."
           Type your MAC LOGIN PASSWORD again. "Keychain password" is macOS's name for it.

      Not asked for anywhere here: your Apple Account (Apple ID) password, the PIN you use
      for websites and passkeys, or the recovery code. If a dialog seems to want one of
      those, stop and read its title again.
      (The wording may differ a little on other macOS versions.)
EOF
}

# Prints the identity hash macOS will show for a public key file written by ykman.
# macOS identifies a card key by the SHA-1 of its RSA public key. Empty output if unknown.
identity_hash_of() {
    openssl rsa -pubin -in "$1" -RSAPublicKey_out -outform DER 2>/dev/null \
        | openssl dgst -sha1 2>/dev/null | awk '{print toupper($NF)}'
}

# In these three, the command's output is collected first and searched afterwards. Piping a
# command straight into 'grep -q' under 'set -o pipefail' can report "no match" on a match:
# grep stops reading early and the command is killed mid-write. (Found in install.sh via CI.)
macos_sees_identity() { local out; out="$(sc_auth identities 2>/dev/null || true)"; grep -qi -- "$1" <<<"$out"; }

# Is THIS key's identity among the smart cards paired with the account? Other keys' pairings
# do not count: a Mac can have several.
account_has_pairing() { [[ -n "$1" ]] || return 1; local out; out="$(sc_auth list -u "$USER_NAME" 2>/dev/null || true)"; grep -qi -- "$1" <<<"$out"; }

# The identity hash of the login certificate already on the key (for --use-existing-piv).
# Empty if it cannot be worked out, for example for a non-RSA key.
existing_identity_hash() {
    local dir hash=""
    dir="$(mktemp -d)" || return 0
    if "$YKMAN" --device "$SERIAL" piv certificates export 9a "$dir/9a.crt" >/dev/null 2>&1 \
        && openssl x509 -in "$dir/9a.crt" -pubkey -noout > "$dir/9a.pub" 2>/dev/null; then
        hash="$(identity_hash_of "$dir/9a.pub" || true)"
    fi
    rm -rf "$dir"
    printf '%s' "$hash"
}

# After new certificates are written, macOS must re-read the key. If it keeps its old view,
# pairing fails with "RSA signature verification failed, no match" (OSStatus -67808), because
# macOS checks the key's new signature against the old certificate it remembers.
make_macos_reread_key() {
    local expected="$1" discard
    echo "      macOS has to read the key again now that it holds new certificates."
    ask discard "      UNPLUG the YubiKey. When it is out, press Return: "
    ask discard "      PLUG it back in. When its light is on, press Return: "
    sleep 4

    if [[ -z "$expected" ]]; then
        echo "      (Could not work out the new identity to check for; continuing.)"
        return 0
    fi
    if macos_sees_identity "$expected"; then
        echo "      OK: macOS sees the new certificate."
        return 0
    fi

    echo ""
    echo "      macOS is still showing what was on this key before. Its smart-card service"
    echo "      has to be restarted, which needs administrator rights."
    echo "      Terminal will now show:   Password:"
    echo "      That is your MAC LOGIN PASSWORD. Nothing appears on screen as you type it."
    echo "      It is not the YubiKey PIN."
    ask discard "      UNPLUG the YubiKey first. When it is out, press Return: "
    sudo killall ctkd 2>/dev/null || true
    sleep 2
    ask discard "      PLUG it back in. When its light is on, press Return: "
    sleep 4
    if macos_sees_identity "$expected"; then
        echo "      OK: macOS sees the new certificate."
        return 0
    fi
    echo ""
    echo "STOPPED before pairing: macOS still does not see this key's new certificate, so"
    echo "pairing would fail with 'RSA signature verification failed'. The key itself is set up"
    echo "correctly and your PIN is set. Restart the Mac, plug the key in, and run:"
    echo "  $(basename "$0") --serial ${SERIAL} --use-existing-piv"
    return 1
}

# Installs the guard, runs the macOS pairing dialogs, and reports plainly whether it worked.
# Waits for the running guard to say ARMED. After a pairing the guard can take up to its
# 30-second recheck to notice, so "paired" and "armed" are reported separately.
wait_for_guard_armed() {
    local out
    for _ in $(seq 1 25); do
        out="$("$GUARD_BIN" --status 2>/dev/null || true)"
        if printf '%s\n' "$out" | grep -q "^state: ARMED"; then return 0; fi
        sleep 2
    done
    return 1
}

# Restarts the guard so it notices a new pairing at once, but ONLY if macOS already has it
# running. A guard that macOS is not running was stopped by the person or by macOS (usually the
# Login Items switch), and restarting it would get round that. It is left alone.
restart_guard_if_running() {
    local target
    target="gui/$(id -u)/tech.it-help.smartcard-guard"
    launchctl print "$target" >/dev/null 2>&1 || return 0
    launchctl kickstart -k "$target" >/dev/null 2>&1 || true
}

# Success means THIS key's identity (argument 5) shows up among the account's pairings.
# Counting pairings is not enough: an account can already have other keys paired.
install_and_pair() {
    local step_install="$1" step_pair="$2" total="$3" pin_words="$4" expected="${5:-}"

    printf '\n[%s/%s] Installing the walk-away guard...\n' "$step_install" "$total"
    WALKAWAY_NESTED=1 "$SCRIPT_DIR/install.sh" || echo "The guard did not install cleanly (see above). Pairing continues; re-run scripts/install.sh afterwards."

    printf '\n[%s/%s] Pairing the key with your Mac account.\n' "$step_pair" "$total"
    local paired_before now paired=0
    if account_has_pairing "$expected"; then
        echo "      This key is already paired with your account. macOS lists its identity:"
        echo "      $expected"
        echo "      Nothing to pair, so no dialogs will appear."
        if wait_for_guard_armed; then PAIR_RESULT="armed"; else PAIR_RESULT="paired_unarmed"; fi
        return 0
    fi
    paired_before="$(sc_auth list -u "$USER_NAME" 2>/dev/null | grep -c "Hash:" || true)"
    explain_pairing_dialogs "$pin_words"
    local discard
    ask discard "      Press Return to open the first dialog: "
    sc_auth pairing_ui -f || true
    echo "      (If no dialog shows up within a few seconds, Focus mode may be hiding it:"
    echo "       unplug the key and plug it back in.)"

    echo "      Waiting up to 3 minutes for you to finish the dialogs..."
    for _ in $(seq 1 90); do
        now="$(sc_auth list -u "$USER_NAME" 2>/dev/null | grep -c "Hash:" || true)"
        if [[ -n "$expected" ]]; then
            if account_has_pairing "$expected"; then paired=1; break; fi
        elif [[ "$now" -gt "$paired_before" ]]; then
            paired=2   # something was paired, but this script cannot tell whether it was this key
            break
        fi
        sleep 2
    done

    echo ""
    if [[ "$paired" -eq 1 ]]; then
        echo "Paired. macOS now lists this key under your account."
        # The guard re-checks pairing only every 30 s once its first two minutes are up.
        # Restarting it makes it look now. (Seen on a real Mac: 32 s from pairing to armed.)
        restart_guard_if_running
        echo "Waiting for the guard to arm..."
        if wait_for_guard_armed; then
            PAIR_RESULT="armed"
            echo "Armed."
        else
            PAIR_RESULT="paired_unarmed"
            echo "The guard has NOT ARMED yet. More on that at the end."
        fi
    elif [[ "$paired" -eq 2 ]]; then
        restart_guard_if_running
        echo "A new pairing was recorded, but this script could not work out this key's identity,"
        echo "so it CANNOT CONFIRM the pairing is for this key. The guard can: it only arms for"
        echo "a key that is paired with your account."
        if wait_for_guard_armed; then PAIR_RESULT="armed"; echo "The guard has armed, so it is."; else PAIR_RESULT="unconfirmed"; fi
    else
        PAIR_RESULT="not_paired"
        echo "NOT PAIRED YET. The key is ready, but macOS has not paired it with your account,"
        echo "so pulling it will not lock this Mac."
        if [[ -n "$expected" && "${now:-0}" -gt "$paired_before" ]]; then
            echo "macOS did record a pairing just now, but for a different smart card, not this key."
        elif [[ "$paired_before" -gt 0 ]]; then
            echo "Your account has ${paired_before} other smart-card pairing(s). None of them is this key."
        fi
        echo "If macOS said 'SmartCard pairing failed ... RSA signature verification failed', it"
        echo "is still reading an old copy of this key. Restart the Mac, then run:"
        echo "  $(basename "$0") --serial ${SERIAL} --use-existing-piv"
        echo "Otherwise unplug the key, plug it back in, and click 'Pair' when macOS offers."
    fi
}

# Saves the recovery code in the login keychain WITHOUT putting it on a command line.
# Anything on a command line can be read by other programs on this Mac for as long as the
# command runs. `security -i` reads its commands from standard input instead.
# If this macOS does not accept that, the ordinary way is used and the person is told.
save_recovery_code_in_keychain() { # <code>
    local back=""
    printf 'add-generic-password -U -a %s -s %s -l YubiKey-%s-PIV-PUK -w %s\n' \
        "$SERIAL" "$KEYCHAIN_SERVICE" "$SERIAL" "$1" | security -i >/dev/null 2>&1 || true
    back="$(security find-generic-password -a "$SERIAL" -s "$KEYCHAIN_SERVICE" -w 2>/dev/null || true)"
    [[ "$back" == "$1" ]] && return 0
    echo "      (The quieter way of saving did not work on this macOS. Using the standard one."
    echo "       For a moment the code is visible to other programs running on this Mac.)"
    security add-generic-password -U -a "$SERIAL" -s "$KEYCHAIN_SERVICE" \
        -l "YubiKey-${SERIAL}-PIV-PUK" -w "$1" >/dev/null || return 1
}

# Puts a secret on the clipboard. With the guard installed it is marked so that clipboard-history
# apps skip it and it is not offered to your other Apple devices. Otherwise plain pbcopy.
copy_secret() { # <secret>
    local features=""
    [[ -x "$GUARD_BIN" ]] && features="$("$GUARD_BIN" --version 2>/dev/null || true)"
    if grep -q "copy-secret" <<<"$features" \
        && printf '%s' "$1" | "$GUARD_BIN" --copy-secret 2>/dev/null; then
        CLIPBOARD_NOTE="It is marked private: clipboard-history apps and your other devices should not see it."
    else
        printf '%s' "$1" | pbcopy
        CLIPBOARD_NOTE=""
    fi
    # Safety net if the person walks away with the question unanswered.
    ( sleep "${WALKAWAY_CLIPBOARD_SECONDS:-180}"
      [[ "$(pbpaste 2>/dev/null)" == "$1" ]] && printf '' | pbcopy ) </dev/null >/dev/null 2>&1 &
    disown 2>/dev/null || true
}

# Creates the entry through 1Password's command-line tool and reads it back.
# The code travels on standard input, never on a command line (1Password's own advice).
# Returns 0 only when the code read back from 1Password matches.
file_in_1password() { # <title> <code>
    local template created id back
    template="$(op item template get Password --format json 2>/dev/null)" || return 1
    created="$( { printf '%s\n' "$2"; printf '%s' "$template"; } | ITEM_TITLE="$1" python3 -c '
import json, os, sys
code = sys.stdin.readline().rstrip("\n")
item = json.load(sys.stdin)
item["title"] = os.environ["ITEM_TITLE"]
fields = item.setdefault("fields", [])
target = next((f for f in fields if f.get("id") == "password"), None)
if target is None:
    target = {"id": "password", "type": "CONCEALED", "purpose": "PASSWORD", "label": "password"}
    fields.append(target)
target["value"] = code
for f in fields:
    if f.get("id") == "notesPlain":
        f["value"] = "Un-blocks the YubiKey smart-card PIN after three wrong tries. Not typed day to day."
json.dump(item, sys.stdout)
' | op item create --format json - 2>/dev/null)" || return 1
    id="$(printf '%s' "$created" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' 2>/dev/null)" || return 2
    [[ -n "$id" ]] || return 2
    back="$(op item get "$id" --fields label=password --reveal 2>/dev/null \
        || op item get "$id" --fields label=password 2>/dev/null || true)"
    [[ "$back" == "$2" ]] || return 2
    return 0
}

# Walks the person through putting the recovery code where they keep their passwords.
# The login keychain already holds a copy; this is the copy that survives losing the Mac.
file_recovery_code() {
    local puk title choice answer saved=0 op_result=0
    if ! puk="$(security find-generic-password -a "$SERIAL" -s "$KEYCHAIN_SERVICE" -w 2>/dev/null)"; then
        echo "No recovery code for YubiKey ${SERIAL} is stored in this Mac's login keychain."
        echo "This script only knows the code for keys it set up itself."
        return 1
    fi
    title="YubiKey ${SERIAL} PIV recovery code (PUK)"

    echo ""
    echo "ONE THING LEFT, and it matters."
    echo "The RECOVERY CODE (also called the PUK) is the only way to un-block the YubiKey PIN"
    echo "after three wrong tries. You never type it day to day. A copy is in this Mac's login"
    echo "keychain. It also needs to live wherever you keep your passwords, so it survives the"
    echo "loss of this Mac."
    echo ""
    echo "  1) 1Password"
    echo "  2) Apple Passwords (iCloud Keychain)"
    echo "  3) Chrome / Google Password Manager"
    echo "  4) Somewhere else, or later"
    ask choice "Where do you keep passwords? Type 1, 2, 3 or 4, then Return: "

    if [[ "$choice" == "1" ]] && ! { command -v op >/dev/null 2>&1 && op whoami >/dev/null 2>&1; }; then
        echo "(1Password's command-line tool 'op' is not installed or not signed in, so this is"
        echo " done by hand. With it, this script creates the entry and checks it for you.)"
    fi
    if [[ "$choice" == "1" ]] && command -v op >/dev/null 2>&1 && op whoami >/dev/null 2>&1; then
        file_in_1password "$title" "$puk" || op_result=$?
        if [[ "$op_result" -eq 0 ]]; then
            echo "Saved to 1Password as: $title"
            echo "Read back from 1Password and checked: it matches. The recovery code is filed."
            FILED="yes"
            return 0
        elif [[ "$op_result" -eq 2 ]]; then
            echo "1Password may have created an entry, but it could not be read back to check it."
            echo "Open 1Password and look for: $title"
            echo "If it is there and shows 8 digits, answer y below. If not, add it by hand now."
        else
            echo "Could not save through the 1Password command-line tool. Doing it by hand instead."
        fi
    fi

    case "$choice" in
        1|2|3)
            copy_secret "$puk"
            case "$choice" in
                1) open -a "1Password" 2>/dev/null || true
                   echo "1Password is opening. Open this key's entry if there is one, or create a"
                   echo "new Password item." ;;
                2) open -a "Passwords" 2>/dev/null || true
                   echo "The Passwords app is opening. It may ask for Touch ID or your MAC LOGIN"
                   echo "PASSWORD to unlock. Open this key's entry if there is one, or click + to"
                   echo "add a new one." ;;
                3) open "https://passwords.google.com/" 2>/dev/null || true
                   echo "Google Password Manager is opening in your browser. It may ask for your"
                   echo "GOOGLE account password. Then choose Add." ;;
            esac
            echo ""
            echo "  ALREADY HAVE AN ENTRY FOR THIS KEY? Open it and paste over the old code."
            echo "  Every fresh set-up of the key makes a NEW recovery code, and the old one stops"
            echo "  working. An entry you did not paste into today may hold a dead code."
            echo ""
            echo "  Title / name:    $title"
            echo "  User name:       ${SERIAL}   (the key's serial number, so you can find it later)"
            echo "  Password field:  paste with Command-V. The recovery code is on your clipboard."
            echo "                   (This is the one place the recovery code is ever pasted.)"
            echo "  Website:         leave it empty. This is not a website login."
            echo "                   If the app insists on one, type: yubikey"
            [[ -n "$CLIPBOARD_NOTE" ]] && echo "  $CLIPBOARD_NOTE"
            echo "  The clipboard is cleared when you answer below, or after 3 minutes."
            echo ""
            echo "Come back to this window when the entry is saved."
            ask answer "Did you PASTE the code into the entry and save it? Type y or n, then Return: "
            printf '' | pbcopy
            echo "(Clipboard cleared.)"
            [[ "$answer" == "y" || "$answer" == "Y" || "$answer" == "yes" ]] && saved=1
            ;;
    esac

    if [[ "$saved" -eq 1 ]]; then
        FILED="yes"
        echo "Good. The recovery code is filed."
    else
        echo "NOT FILED YET. Until it is, the only copy is on this Mac. To do this step again:"
        echo "  $(basename "$0") --serial ${SERIAL} --file-recovery-code"
    fi
}

# The last thing on screen: what the person has now, and the one thing to try.
# Arguments: what to say about the recovery code.
closing_card() {
    local recovery_line="$1"
    echo ""
    case "$PAIR_RESULT" in
        armed)          echo "================  YOU ARE SET UP  ================" ;;
        paired_unarmed) echo "==========  PAIRED, BUT NOT ARMED YET  ==========" ;;
        unconfirmed)    echo "========  NOT CONFIRMED: READ THE GUARD LINE  ========" ;;
        *)              echo "=============  NOT FINISHED: NOT PAIRED  =============" ;;
    esac
    echo "  Key:            YubiKey ${SERIAL}"
    echo "  Unlock with:    YUBIKEY PIN while the key is in. Touch ID or your MAC LOGIN"
    echo "                  PASSWORD always work, key or no key."
    echo "  Recovery code:  ${recovery_line}"
    local guard_state
    guard_state="$("$GUARD_BIN" --status 2>/dev/null | sed -n '1s/^state: //p' || true)"
    echo "  Guard:          ${guard_state:-not running}"
    echo ""
    case "$PAIR_RESULT" in
        armed)
            echo "Try it now: pull the key and the screen locks. Plug it back in. The lock screen"
            echo "then asks for 'PIN': that is your YUBIKEY PIN. With the key out it asks for"
            echo "'Password': that is your MAC LOGIN PASSWORD. Touch ID works either way."
            echo ""
            echo "One more place you will meet the PIN. While the key is plugged in, Terminal's"
            echo "'sudo' and some macOS dialogs stop asking for a password and ask:"
            echo "    Enter PIN for 'Certificate For PIV Authentication (...)':"
            echo "That is your YUBIKEY PIN. A wrong entry uses one of its three tries. With the"
            echo "key unplugged the same prompt says 'Password:' and wants your MAC LOGIN PASSWORD."
            echo ""
            echo "After a restart:"
            echo "  1. Key plugged in: the login box says PIN. That is your YUBIKEY PIN. A Mac"
            echo "     password typed into a PIN box uses one of the PIN's three tries."
            echo "  2. Key not plugged in: the box says Password. That is your MAC LOGIN PASSWORD."
            echo "     Not sure which box you are looking at? Unplug the key and it says Password."
            echo "  3. Touch ID does not work for the first login after a restart. That is Apple's"
            echo "     rule, not this guard's."
            echo "  4. A few seconds after your desktop appears, the guard starts by itself. Look"
            echo "     for the shield in the menu bar. No shield? Run the status command below."
            ;;
        paired_unarmed)
            echo "The key IS paired, but the guard has NOT ARMED yet, so pulling the key will not"
            echo "lock this Mac right now. Unplug the key, plug it back in, and wait for the"
            echo "menu-bar icon to become a shield. If it does not, choose Check Setup... from"
            echo "that menu: it says what is wrong."
            ;;
        unconfirmed)
            echo "If the Guard line above does not say ARMED with this key plugged in, the key is"
            echo "not paired. Unplug it, plug it back in, and click 'Pair' when macOS offers."
            ;;
        *)
            echo "Pulling the key will NOT lock this Mac. See NOT PAIRED YET above for what to do."
            ;;
    esac
    echo ""
    local tilde='~'
    echo "Check it any time:   ${GUARD_BIN/#$HOME/$tilde} --status"
    echo "Remove it:           ./scripts/uninstall.sh"
}

if [[ "$FILE_ONLY" -eq 1 ]]; then
    file_recovery_code
    exit $?
fi

# ---------------------------------------------------------------------------------------------
# Look at the key before touching anything
# ---------------------------------------------------------------------------------------------

# The Yubico Authenticator app holds the key while it is open, and ykman then fails. Close it,
# but only if it is open, and say so: quitting someone's app without a word is not acceptable.
# ("is running" asks without starting the app.)
if [[ "$(osascript -e 'application "Yubico Authenticator" is running' 2>/dev/null || true)" == "true" ]]; then
    echo "Closing the Yubico Authenticator app so it does not hold the key. Nothing in it is"
    echo "changed, and you can open it again as soon as this finishes."
    echo ""
    osascript -e 'tell application "Yubico Authenticator" to quit' 2>/dev/null || true
fi

echo "=== Looking at your YubiKey (nothing is changed yet) ==="
DEVICE_INFO="$("$YKMAN" --device "$SERIAL" info)"
PIV_INFO="$("$YKMAN" --device "$SERIAL" piv info)"
if [[ "$VERBOSE" -eq 1 ]]; then
    echo "$DEVICE_INFO"
    echo ""
    echo "$PIV_INFO"
    echo ""
fi
KEY_MODEL="$(echo "$DEVICE_INFO" | awk -F': ' '/Device type:/ {print $2}')"
KEY_FW="$(echo "$DEVICE_INFO" | awk -F': ' '/Firmware version:/ {print $2}' | tr -d '[:space:]')"
echo "  Key:        ${KEY_MODEL:-YubiKey}, serial ${SERIAL}, firmware ${KEY_FW:-unknown}"
if echo "$PIV_INFO" | grep -q "Subject DN:"; then
    echo "  Smart card: ALREADY IN USE. It holds:"
    echo "$PIV_INFO" | awk '
        function flush() { if (name != "") print "                " name; name = "" }
        /Subject DN:/ { flush(); sub(/^ *Subject DN: */, ""); name = $0 }
        /Not before:/ { sub(/^ *Not before: */, ""); if (name != "") name = name "  (made " substr($0, 1, 10) ")" }
        END { flush() }'
else
    echo "  Smart card: never set up (empty)."
fi
echo "  Everything else on the key (passkeys, website logins, authenticator codes) is not"
echo "  looked at and will not be changed."
[[ "$VERBOSE" -eq 1 ]] || echo "  (Run with --verbose to see everything ykman reports.)"
echo ""

HAS_CERT=0
echo "$PIV_INFO" | grep -q "Subject DN:" && HAS_CERT=1
HAS_9A=0
echo "$PIV_INFO" | grep -qiE "Slot 9A" && HAS_9A=1
HAS_9D=0
echo "$PIV_INFO" | grep -qiE "Slot 9D" && HAS_9D=1

# ---------------------------------------------------------------------------------------------
# The decision, asked up front: is there anything on this smart card worth keeping?
# ---------------------------------------------------------------------------------------------

if [[ "$HAS_CERT" -eq 1 && "$USE_EXISTING" -ne 1 && "$ALLOW_WIPE" -ne 1 ]]; then
    echo "Before anything is changed: this key's smart-card side already has certificates on it."
    echo "Take a moment. Which of these is true?"
    echo ""
    echo "  1) KEEP them. I already use this key as a smart card (I know its smart-card PIN),"
    echo "     or my employer or someone else issued it to me. Nothing will be erased."
    echo ""
    echo "  2) ERASE them and start fresh. I never set this up on purpose, I have forgotten"
    echo "     the smart-card PIN, or I simply want a clean start. Only the smart-card side is"
    echo "     erased; you will choose a new PIN and get a new recovery code."
    echo ""
    echo "  3) STOP. I am not sure. Nothing will be changed."
    echo ""
    ask DECISION "Type 1, 2 or 3, then Return: "
    case "$DECISION" in
        1) USE_EXISTING=1 ;;
        2) ALLOW_WIPE=1 ;;
    esac
    echo ""
fi

# ---------------------------------------------------------------------------------------------
# Path A: keep what is on the key
# ---------------------------------------------------------------------------------------------

if [[ "$USE_EXISTING" -eq 1 ]]; then
    if [[ "$HAS_9A" -ne 1 ]]; then
        echo "STOPPED: this key has no login certificate (PIV slot 9A), so there is nothing to keep."
        echo "Run again without --use-existing-piv to set the key up."
        exit 1
    fi
    echo "Keeping the certificates and PIN already on this key. Nothing will be erased."
    if [[ "$HAS_9D" -ne 1 ]]; then
        echo ""
        echo "HEADS-UP: this key has a login certificate but no keychain certificate (slot 9D)."
        echo "It will pair and unlock the screen, but macOS may keep asking for your keychain"
        echo "password after a PIN login. Whoever issued the key can add one."
    fi

    echo ""
    if echo "$PIV_INFO" | grep -qi "default PIN"; then
        echo "This key is still on the factory PIN 123456. Change it now."
        explain_pin
        "$YKMAN" --device "$SERIAL" piv access change-pin
    else
        ask ANSWER "Is this key's YUBIKEY PIN (the smart-card one) still the factory 123456? Type y or n, then Return: "
        if [[ "$ANSWER" == "y" || "$ANSWER" == "Y" ]]; then
            explain_pin
            "$YKMAN" --device "$SERIAL" piv access change-pin
        else
            echo "Good. You will need that YUBIKEY PIN in the third pairing dialog."
            echo "(It is the smart-card PIN, not the one you use for websites and passkeys.)"
        fi
    fi
    echo ""
    echo "This script did not set this key's recovery code (PUK) and does not know it. Make sure"
    echo "you have it, or know who issued the key, before you need it."

    install_and_pair 1 2 2 "the smart-card PIN already set on this key" "$(existing_identity_hash)"
    closing_card "not set by this script. Whoever set up the key has it."
    exit 0
fi

# ---------------------------------------------------------------------------------------------
# Path B: set up the PIV compartment (fresh key, or --wipe-existing-piv)
# ---------------------------------------------------------------------------------------------

if [[ "$HAS_CERT" -eq 1 && "$ALLOW_WIPE" -ne 1 ]]; then
    cat <<EOF
LEFT ALONE: YubiKey ${SERIAL} already holds smart-card (PIV) certificates, shown above.
Nothing was changed.

  Not sure which applies? If you have ever typed a PIN at this Mac's lock screen with this
  key in, or an employer gave you the key, keep them. If "smart card" means nothing to you
  and the key is yours, erasing is safe: it does not touch passkeys or website logins.

  If they are yours and you know the PIN, keep them. Nothing is erased:
      $(basename "$0") --serial ${SERIAL} --use-existing-piv

  If you want them replaced, erase the PIV compartment only:
      $(basename "$0") --serial ${SERIAL} --wipe-existing-piv
  That removes the PIV certificates, PIN and recovery code. It does not touch website
  passkeys, authenticator codes, OpenPGP or OTP.
EOF
    exit 1
fi

if [[ "$HAS_CERT" -eq 1 ]]; then
    echo "This will ERASE the smart-card (PIV) compartment of YubiKey ${SERIAL} and set it up fresh."
else
    echo "This will set up the smart-card (PIV) compartment of YubiKey ${SERIAL}. It is empty now."
fi
echo "Website passkeys and their PIN, authenticator codes, OpenPGP and OTP are NOT touched."
echo "You will choose a PIN at step 5. Until then the key is on its factory settings."
ask CONFIRMED_SERIAL "Type the serial '${SERIAL}' to go ahead: "
if [[ "$CONFIRMED_SERIAL" != "$SERIAL" ]]; then
    echo "That does not match ('${CONFIRMED_SERIAL}'). Nothing was changed."
    exit 1
fi

FW_VER="$(echo "$DEVICE_INFO" | awk -F': ' '/Firmware version:/ {print $2}' | tr -d '[:space:]')"
MGM_ALGO="TDES"
if python3 - "$FW_VER" <<'PY'
import sys
parts = [int(x) for x in (sys.argv[1].split(".") + ["0", "0"])[:2] if x.isdigit()]
sys.exit(0 if tuple(parts) >= (5, 4) else 1)
PY
then
    MGM_ALGO="AES192"
fi

STAGE="starting"
on_error() {
    echo ""
    echo "STOPPED while: ${STAGE}"
    case "$STAGE" in
        "saving the new recovery code"|"resetting the PIV compartment")
            echo "The key's PIV compartment is at factory settings (PIN 123456, PUK 12345678) or untouched."
            ;;
        *)
            echo "The key's PIV compartment was reset and is only partly set up. Its PIN may still be"
            echo "the factory 123456. Do not use it as it is."
            ;;
    esac
    echo "Nothing about how you log in to this Mac was changed. To start over, run:"
    echo "  $(basename "$0") --serial ${SERIAL} --wipe-existing-piv"
}
trap on_error ERR
step() { STAGE="$2"; printf '\n[%s/8] %s\n' "$1" "$3"; }

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

step 1 "resetting the PIV compartment" "Resetting the PIV compartment on YubiKey ${SERIAL} (firmware ${FW_VER})..."
"$YKMAN" --device "$SERIAL" piv reset --force >/dev/null
echo "      Done. The smart-card side is blank and on its factory PIN until you choose yours."

# The recovery code is saved and read back BEFORE it is set on the key. If saving fails, the
# key still has the factory code and nothing is lost.
step 2 "saving the new recovery code" "Making a RECOVERY CODE and saving it in your login keychain. (Yubico calls it the PUK.)"
NEW_PUK="$(python3 -c "import secrets; print(''.join(secrets.choice('0123456789') for _ in range(8)))")"
save_recovery_code_in_keychain "$NEW_PUK"
SAVED_PUK="$(security find-generic-password -a "$SERIAL" -s "$KEYCHAIN_SERVICE" -w)"
if [[ "$SAVED_PUK" != "$NEW_PUK" ]]; then
    echo "The recovery code did not read back correctly from the keychain."
    false
fi
STAGE="setting the new recovery code on the key"
# KNOWN LIMIT: ykman takes the new code on its command line, so for the fraction of a second
# this command runs, other programs on this Mac could read it. See docs/THREAT-MODEL.md.
"$YKMAN" --device "$SERIAL" piv access change-puk -p 12345678 -n "$NEW_PUK" >/dev/null
echo "      Done. Saved, read back, and set on the key. You will file it at the end."

step 3 "protecting the management key" "Locking the key's management key behind the PIN (${MGM_ALGO})..."
"$YKMAN" --device "$SERIAL" piv access change-management-key --protect -a "$MGM_ALGO" -P 123456 -m 010203040506070801020304050607080102030405060708 --force >/dev/null
echo "      Done."

step 4 "generating login certificates" "Creating two certificates on the key: one to log in, one for your keychain..."
"$YKMAN" --device "$SERIAL" piv keys generate -P 123456 -a RSA2048 9a "$TMP_DIR/9a.pub" >/dev/null
# The certificate names appear inside macOS prompts, e.g.
#   Enter PIN for 'Certificate For PIV Authentication (<name>)':
# so the name says which key this is and never contains the words "login" or "password".
# (An earlier name, "... macOS Login", made a PIN prompt read like a request for the login password.)
"$YKMAN" --device "$SERIAL" piv certificates generate -P 123456 -s "CN=${USER_FULL} YubiKey ${SERIAL}" -d 3650 9a "$TMP_DIR/9a.pub" >/dev/null
"$YKMAN" --device "$SERIAL" piv keys generate -P 123456 -a RSA2048 9d "$TMP_DIR/9d.pub" >/dev/null
"$YKMAN" --device "$SERIAL" piv certificates generate -P 123456 -s "CN=${USER_FULL} YubiKey ${SERIAL} key management" -d 3650 9d "$TMP_DIR/9d.pub" >/dev/null
"$YKMAN" --device "$SERIAL" piv objects generate -P 123456 ccc >/dev/null
echo "      Done."

EXPECTED_ID="$(identity_hash_of "$TMP_DIR/9a.pub" || true)"

step 5 "choosing the PIN" "Choose your YUBIKEY PIN: what you will type to unlock this Mac when the key is in."
explain_pin
echo "      ykman asks for it twice. Nothing appears on screen as you type."
drain_input
"$YKMAN" --device "$SERIAL" piv access change-pin -P 123456
trap - ERR   # the key itself is now fully set up

printf '\n[6/8] Making macOS read the key again.\n'
make_macos_reread_key "$EXPECTED_ID" || exit 1

install_and_pair 7 8 8 "the 6 to 8 digits you chose a moment ago" "$EXPECTED_ID"
file_recovery_code || true
if [[ "$FILED" == "yes" ]]; then
    closing_card "filed in your password manager, and in this Mac's login keychain."
else
    closing_card "NOT FILED YET. Run: $(basename "$0") --serial ${SERIAL} --file-recovery-code"
fi
