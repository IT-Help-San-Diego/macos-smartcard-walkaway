# Security

This project locks a Mac when a YubiKey is pulled. If it has a flaw, people should hear about it
from us, quickly and in plain words.

## Reporting a problem

Please report privately first, so a fix can be ready before the details are public:

- Use **"Report a vulnerability"** under this repository's **Security** tab on GitHub.

Say what you did, what you expected, and what happened. A macOS version, YubiKey model and
firmware, and the output of `ithelp-smartcard-guard --status --json` help a great deal.

You will get an answer from a person. If we cannot reproduce it, we will say so and say what we
tried. If we can, the fix and the write-up will credit you unless you ask us not to.

## What counts

- The screen did not lock when a paired key was pulled, and the menu bar still showed a shield.
- The screen locked for a key that was not paired with the account.
- The guard reported `ARMED` when it was not protecting the Mac.
- `provision-key.sh` touched anything on a YubiKey other than the smart-card (PIV) compartment.
- A secret (YubiKey PIN, recovery code, Mac login password) ended up somewhere this project's
  documents say it never goes.
- Anything in [`docs/VERIFICATION.md`](docs/VERIFICATION.md) or
  [`docs/THREAT-MODEL.md`](docs/THREAT-MODEL.md) that is stated as true and is not.

That last one matters as much as the others. A wrong claim in the documents is a bug.

## What is already known

[`docs/THREAT-MODEL.md`](docs/THREAT-MODEL.md) lists what this project does not protect against
and the weaknesses we know about and have not fixed. Reports that add evidence to one of those
are still welcome.

## Supported versions

There are no tagged releases yet. Fixes go to `main`.
