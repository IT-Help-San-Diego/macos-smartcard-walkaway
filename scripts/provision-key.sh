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

usage() {
    cat <<EOF
Usage: $(basename "$0") --serial <SERIAL> [--use-existing-piv | --wipe-existing-piv]

  --use-existing-piv    Keep the PIV certificates and PIN already on the key. Nothing is erased.
  --wipe-existing-piv   Erase the PIV compartment only and set it up fresh.
                        (Passkeys, authenticator codes and other compartments are untouched.)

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
while [[ $# -gt 0 ]]; do
    case "$1" in
        --serial)
            SERIAL="${2:-}"
            shift
            [[ $# -gt 0 ]] && shift
            ;;
        --wipe-existing-piv) ALLOW_WIPE=1; shift ;;
        --use-existing-piv) USE_EXISTING=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1"; usage; exit 1 ;;
    esac
done

if [[ ! -x "$YKMAN" ]]; then
    echo "ERROR: the ykman tool was not found. Install it with: brew install ykman"
    exit 1
fi
if [[ -z "$SERIAL" ]]; then
    echo "ERROR: --serial <SERIAL> is required, so the wrong YubiKey is never touched."
    echo ""
    usage
    exit 1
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

explain_pin() {
    cat <<'EOF'
      About this PIN:
      - Every YubiKey leaves the factory with the smart-card PIN 123456. Anyone who picks up
        the key knows that, so it is replaced now.
      - It is a different PIN from the one you may use for websites and passkeys. Changing one
        does not change the other.
      - Use 6 to 8 digits you will remember and that are not your birthday or 123456.
      - Three wrong tries block the PIN. A recovery code (the PUK) un-blocks it.
      - Forgetting the PIN never locks you out of this Mac. Touch ID and your password always
        work. You only lose the PIN shortcut until the key is set up again.
EOF
}

# Installs the guard, runs the macOS pairing dialog, and reports plainly whether it worked.
install_and_pair() {
    local step_install="$1" step_pair="$2" total="$3"

    printf '\n[%s/%s] Installing the walk-away guard...\n' "$step_install" "$total"
    "$SCRIPT_DIR/install.sh" || echo "The guard did not install cleanly (see above). Pairing continues; re-run scripts/install.sh afterwards."

    printf '\n[%s/%s] Pairing the key with your Mac account.\n' "$step_pair" "$total"
    local paired_before now paired=0
    paired_before="$(sc_auth list -u "$USER_NAME" 2>/dev/null | grep -c "Hash:" || true)"
    echo "      A macOS dialog asks to pair the smart card. Click 'Pair', then enter your Mac"
    echo "      password and the key's PIN."
    sc_auth pairing_ui -f || echo "      If no dialog appeared (Focus mode hides it), unplug the key and plug it back in."

    echo "      Waiting up to 3 minutes for you to finish pairing..."
    for _ in $(seq 1 90); do
        now="$(sc_auth list -u "$USER_NAME" 2>/dev/null | grep -c "Hash:" || true)"
        if [[ "$now" -gt "$paired_before" ]]; then
            paired=1
            break
        fi
        sleep 2
    done

    echo ""
    if [[ "$paired" -eq 1 ]]; then
        echo "Paired. The guard notices within a couple of seconds and arms itself."
        sleep 4
        "$GUARD_BIN" --status 2>/dev/null | sed -n '1,2p' || true
        echo ""
        echo "Try it now: pull the key (screen locks), plug it back in, unlock with your PIN."
    elif [[ "$paired_before" -gt 0 ]]; then
        echo "No NEW pairing was recorded. If this key was already paired with your account, that"
        echo "is expected and you are done: check the menu-bar icon for a shield."
        "$GUARD_BIN" --status 2>/dev/null | sed -n '1,2p' || true
    else
        echo "NOT PAIRED YET. The key is ready, but macOS has not paired it with your account,"
        echo "so pulling it will not lock this Mac. Unplug the key, plug it back in, and click"
        echo "'Pair' in the macOS notification. The menu-bar icon turns into a shield once armed."
    fi
}

# Walks the person through putting the recovery code where they keep their passwords.
# The login keychain already holds a copy; this is the copy that survives losing the Mac.
file_recovery_code() {
    local puk title choice saved=0
    puk="$(security find-generic-password -a "$SERIAL" -s "$KEYCHAIN_SERVICE" -w)"
    title="YubiKey ${SERIAL} PIV recovery code (PUK)"

    echo ""
    echo "ONE THING LEFT, and it matters."
    echo "The recovery code (PUK) is the only way to un-block the key's PIN after three wrong"
    echo "tries. A copy is in this Mac's login keychain. It also needs to live wherever you keep"
    echo "your passwords, so it survives the loss of this Mac."
    echo ""
    echo "  1) 1Password"
    echo "  2) Apple Passwords (iCloud Keychain)"
    echo "  3) Chrome / Google Password Manager"
    echo "  4) Somewhere else, or later"
    read -r -p "Where do you keep passwords? [1-4]: " choice || choice=4

    if [[ "$choice" == "1" ]] && command -v op >/dev/null 2>&1 && op whoami >/dev/null 2>&1; then
        if op item create --category password --title "$title" "password=$puk" >/dev/null 2>&1; then
            echo "Saved to 1Password as: $title"
            return 0
        fi
        echo "Could not save through the 1Password command-line tool. Doing it by hand instead."
    fi

    case "$choice" in
        1|2|3)
            printf '%s' "$puk" | pbcopy
            case "$choice" in
                1) open -a "1Password" 2>/dev/null || true
                   echo "1Password is opening. Create a new Password item." ;;
                2) open -a "Passwords" 2>/dev/null || true
                   echo "Passwords is opening. Click + to add a new entry." ;;
                3) open "https://passwords.google.com/" 2>/dev/null || true
                   echo "Google Password Manager is opening in your browser. Choose Add." ;;
            esac
            echo "  Name it:      $title"
            echo "  Password:     paste with Command-V (the code is on your clipboard)"
            echo "  Website/user: if asked, use 'yubikey' and the serial ${SERIAL}"
            read -r -p "Press Return here once it is saved. The clipboard is then cleared. " _ || true
            printf '' | pbcopy
            read -r -p "Type SAVED to confirm the code is in your password manager: " choice || choice=""
            [[ "$choice" == "SAVED" || "$choice" == "saved" ]] && saved=1
            ;;
    esac

    if [[ "$saved" -eq 1 ]]; then
        echo "Good. The recovery code is filed."
    else
        echo "NOT FILED YET. Until it is, the only copy is on this Mac. To see it again:"
        echo "  security find-generic-password -a '${SERIAL}' -s '${KEYCHAIN_SERVICE}' -w"
    fi
}

# ---------------------------------------------------------------------------------------------
# Look at the key before touching anything
# ---------------------------------------------------------------------------------------------

osascript -e 'tell application "Yubico Authenticator" to quit' 2>/dev/null || true

echo "=== Looking at YubiKey ${SERIAL} (nothing is changed yet) ==="
DEVICE_INFO="$("$YKMAN" --device "$SERIAL" info)"
echo "$DEVICE_INFO"
echo ""
PIV_INFO="$("$YKMAN" --device "$SERIAL" piv info)"
echo "$PIV_INFO"
echo ""

HAS_CERT=0
echo "$PIV_INFO" | grep -q "Subject DN:" && HAS_CERT=1
HAS_9A=0
echo "$PIV_INFO" | grep -qiE "Slot 9A" && HAS_9A=1
HAS_9D=0
echo "$PIV_INFO" | grep -qiE "Slot 9D" && HAS_9D=1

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
        read -r -p "Is this key's smart-card PIN still the factory 123456? [y/N]: " ANSWER || ANSWER="n"
        if [[ "$ANSWER" == "y" || "$ANSWER" == "Y" ]]; then
            explain_pin
            "$YKMAN" --device "$SERIAL" piv access change-pin
        else
            echo "Good. You will need that PIN in the pairing dialog."
            echo "(It is the smart-card PIN, not the one you use for websites and passkeys.)"
        fi
    fi
    echo ""
    echo "This script did not set this key's recovery code (PUK) and does not know it. Make sure"
    echo "you have it, or know who issued the key, before you need it."

    install_and_pair 1 2 2
    exit 0
fi

# ---------------------------------------------------------------------------------------------
# Path B: set up the PIV compartment (fresh key, or --wipe-existing-piv)
# ---------------------------------------------------------------------------------------------

if [[ "$HAS_CERT" -eq 1 && "$ALLOW_WIPE" -ne 1 ]]; then
    cat <<EOF
LEFT ALONE: YubiKey ${SERIAL} already holds smart-card (PIV) certificates, shown above.

  If they are yours and you know the PIN, keep them. Nothing is erased:
      $(basename "$0") --serial ${SERIAL} --use-existing-piv

  If you want them replaced, erase the PIV compartment only:
      $(basename "$0") --serial ${SERIAL} --wipe-existing-piv
  That removes the PIV certificates, PIN and recovery code. It does not touch website
  passkeys, authenticator codes, OpenPGP or OTP.
EOF
    exit 1
fi

echo "This will ERASE the smart-card (PIV) compartment of YubiKey ${SERIAL} and set it up fresh."
echo "Website passkeys and their PIN, authenticator codes, OpenPGP and OTP are NOT touched."
read -r -p "Type the serial '${SERIAL}' to go ahead: " CONFIRMED_SERIAL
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
step() { STAGE="$2"; printf '\n[%s/7] %s\n' "$1" "$3"; }

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

step 1 "resetting the PIV compartment" "Resetting the PIV compartment on YubiKey ${SERIAL} (firmware ${FW_VER})..."
"$YKMAN" --device "$SERIAL" piv reset --force

# The recovery code is saved and read back BEFORE it is set on the key. If saving fails, the
# key still has the factory code and nothing is lost.
step 2 "saving the new recovery code" "Saving a new recovery code (PUK) in your login keychain..."
NEW_PUK="$(python3 -c "import secrets; print(''.join(secrets.choice('0123456789') for _ in range(8)))")"
security add-generic-password -U \
    -a "$SERIAL" \
    -s "$KEYCHAIN_SERVICE" \
    -l "YubiKey ${SERIAL} PIV PUK" \
    -w "$NEW_PUK" >/dev/null
SAVED_PUK="$(security find-generic-password -a "$SERIAL" -s "$KEYCHAIN_SERVICE" -w)"
if [[ "$SAVED_PUK" != "$NEW_PUK" ]]; then
    echo "The recovery code did not read back correctly from the keychain."
    false
fi
STAGE="setting the new recovery code on the key"
"$YKMAN" --device "$SERIAL" piv access change-puk -p 12345678 -n "$NEW_PUK"

step 3 "protecting the management key" "Locking the key's management key behind the PIN (${MGM_ALGO})..."
"$YKMAN" --device "$SERIAL" piv access change-management-key --protect -a "$MGM_ALGO" -P 123456 -m 010203040506070801020304050607080102030405060708 --force

step 4 "generating login certificates" "Creating the login and keychain certificates on the key..."
"$YKMAN" --device "$SERIAL" piv keys generate -P 123456 -a RSA2048 9a "$TMP_DIR/9a.pub"
"$YKMAN" --device "$SERIAL" piv certificates generate -P 123456 -s "CN=${USER_FULL} macOS Login" -d 3650 9a "$TMP_DIR/9a.pub"
"$YKMAN" --device "$SERIAL" piv keys generate -P 123456 -a RSA2048 9d "$TMP_DIR/9d.pub"
"$YKMAN" --device "$SERIAL" piv certificates generate -P 123456 -s "CN=${USER_FULL} macOS Keychain" -d 3650 9d "$TMP_DIR/9d.pub"
"$YKMAN" --device "$SERIAL" piv objects generate -P 123456 ccc

step 5 "choosing the PIN" "Choose the PIN you will type to unlock this Mac."
explain_pin
"$YKMAN" --device "$SERIAL" piv access change-pin -P 123456
trap - ERR   # the key itself is now fully set up

install_and_pair 6 7 7
file_recovery_code
