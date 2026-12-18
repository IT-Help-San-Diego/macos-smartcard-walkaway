# Threat model

What this project is for, what it is not for, and the weaknesses we know about. Written to be
checked: if a line here is wrong, that is a bug (see [`SECURITY.md`](../SECURITY.md)).

How each claim was tested, and which were not, is in [`VERIFICATION.md`](VERIFICATION.md).

## What it is for

One situation: **you walk away from your Mac and leave it unlocked.** A colleague, a visitor, a
cleaner or a child sits down at it. Pulling the YubiKey as you stand up locks the screen. Plugging
it back in and typing a short PIN, or using Touch ID, gets you back in.

It also must never do the opposite harm: **it must never lock you out of your own Mac.** Touch ID
and your Mac login password keep working with the key lost, broken, blocked or at home.

## What it protects

| Situation | What happens |
|---|---|
| Paired key pulled while armed | Screen locks. Everything running keeps running |
| Key pulled just before sleep, or gone when the Mac wakes | Screen locks |
| A different, unpaired key is plugged in or pulled | Nothing. It never causes a lock, and the menu says the key is not paired |
| The lock request did not take effect | Menu bar shows `Check lock` and a dialog says when |
| The guard cannot lock at all on this macOS | It does not arm, and shows `Lock off` |
| The guard is not running | No shield in the menu bar; `--status` exits 3 |

## What it does not protect against

- **Someone who knows your Mac login password.** They can unlock without the key. That is the
  price of never locking you out, and it is deliberate.
- **Someone who has the key and its PIN.** Same as any PIN-protected card.
- **A Mac you did not pull the key from.** No key pulled, no lock. This is a habit, not a sensor.
- **Software already running as you, or as root.** It can stop the guard, read the screen before
  it locks, or post the system notifications the guard listens for. A lock screen is not a
  defence against malware on the machine.
- **Theft of the Mac itself.** That is FileVault's job, not this project's.
- **The login window before you log in.** The guard runs inside your session only.
- **A fleet that must enforce smart-card-only login.** That is an MDM policy with a recovery
  desk behind it. This project is the opposite trade.

## Known weaknesses, not fixed

1. **The recovery code is on a command line for a moment during set-up.** `ykman piv access
   change-puk` is given the new code as an argument. While that command runs (well under a
   second) any program on the Mac can read it from the process list. The other two places the
   code used to appear on a command line, the keychain save and the 1Password save, now use
   standard input. Fixing the `ykman` step means driving its hidden prompts from a script, in
   the one step that writes to the key; we have not done that without a real key to test it on.
   At that moment the key still has the factory PIN, and the code is only useful to someone
   holding the key.
2. **Three undocumented macOS interfaces.** Locking uses `SACLockScreenImmediate`; lock state
   uses `CGSSessionScreenIsLocked`; unlock and lock are noticed through
   `com.apple.screenIsUnlocked` / `com.apple.screenIsLocked`. Apple can change any of them
   without notice. If the lock function disappears, the guard refuses to arm and says so.
3. **Built on your Mac, not signed by Apple.** There is no Developer ID signature and no
   notarization. What you run is what `swift build` made from the source in front of you. That
   is auditable, and it also means nothing stops a modified copy from claiming to be this.
   Get it from this repository.
4. **The clipboard, when filing the recovery code by hand.** The code is on the clipboard until
   you answer the script's question, or for three minutes. It is marked so clipboard-history
   apps and other devices should skip it. That marking is a convention those apps choose to
   honour; this project cannot enforce it.
5. **A copy of the recovery code stays in the login keychain.** It is readable by you after
   unlocking the keychain, and by software running as you that you allow. It is there so the
   code is never lost between "set on the key" and "filed in your password manager".
6. **"Filed" in Apple Passwords or Chrome is your word.** Those apps offer no way for a script to
   check. Only the 1Password route is read back and compared.
7. **The 400 ms removal threshold.** A key re-seated faster than that is treated as never
   removed. It exists so a loose dock does not lock the Mac.
8. **Tested on one Mac.** See `VERIFICATION.md`, section 3.
9. **It can be switched off in Login Items, and then says nothing.** A guard that is not running cannot warn you. If `ithelp-smartcard-guard` is switched off in System Settings > General > Login Items & Extensions, macOS stops it at once, it does not start at the next login, and pulling the key no longer locks. The only sign is the missing shield. On macOS 27.3 that state was not visible to `launchctl print-disabled` (it still said enabled), and the one command that shows it asks for administrator rights each time, so this project does not run it. `--status` can only say "installed but not running, check Login Items first". Asking launchd to start the guard gets round the switch for the current login; the installer used to do that by accident and now refuses to. This project does not switch it back on by itself: that switch is the user's. An organisation can pin it on with a device-management profile.
10. **The first login after a restart is outside the guard's reach.** The guard starts after you log in. At that first screen a Mac password typed into a box labelled PIN costs one of the key's three PIN tries; the set-up script and the welcome dialog warn about it, and that is all this project can do there.
11. **A key un-paired while it is plugged in still shows `Armed` for up to about half a minute.** Up to 0.3.2 an armed key was never looked at again, so it went on showing `Armed` until it was pulled (seen on a real Mac on 17 Dec 2026). From 0.4.0 the guard looks at an armed key every 30 s and on "Re-scan Keys", and disarms it after two looks in a row, about 2 s apart, that read the key and find it not paired. What is left: (a) for up to about 35 s after an un-pair the menu still says `Armed`, and pulling the key in that time still locks; (b) the guard believes macOS. Two wrong "not paired" answers in a row would disarm a key that is paired; the menu would then say `Unarmed`, and the next look that matches arms it again. A failure to read the account's pairing list counts as "could not read", never as "not paired"; (c) a key whose certificates cannot be read (behind the lock screen, for one) stays armed however long that lasts; (d) up to 0.3.2 pulling an un-paired key still locked, and now, once the menu says `Unarmed`, it does not. Un-pairing is done at the unlocked Mac, where the same person could also quit the guard (weakness 12). The decision rule is proven in the Lean model and tested, and the whole sequence (un-pair, disarm, pull without a lock, pair again, arm) was run once on one Mac on 18 Dec 2026 (see `VERIFICATION.md`, section 3f).
12. **Anyone at the unlocked Mac can quit it.** The menu has "Quit Walk-Away Guard…". It asks first and says that pulling the key will not lock while it is quit; the guard starts again at the next login. This is the same reach as the Login Items switch: a person at your unlocked Mac can already do anything you can. After a quit there is no icon in the menu bar, and `--status` says it was quit and how to start it.

## What would change this document

- A real run where a paired key was pulled, the shield was showing, and the screen stayed open.
- A macOS release that removes or changes one of the three undocumented interfaces.
- A way to do the `ykman` recovery-code step without a command-line argument, tested on a key.
