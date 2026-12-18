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

## An old public key in the history (known, and harmless)

Commit `54f1a2c` added a stray file named `-` by mistake, and the next commit deleted it. The
file is a 2048-bit RSA **public** key: the public half of a smart-card key that was once on the
owner's YubiKey. You do not need to report it.

- A public key is the part that is meant to be seen. Nobody can unlock, sign or log in with it.
- The key it belongs to no longer exists. The YubiKey's smart-card compartment has been erased
  and set up again since, which destroys the private half. The owner states this, and the
  erase-and-set-up runs are recorded in [`docs/VERIFICATION.md`](docs/VERIFICATION.md).
- Its identity hash is `49EC746AF8181F22BD9CEB7BBEA646E94E098A80`. That is not the key paired
  with the test Mac today. The same hash appears on purpose in `scripts/test-provision-flow.sh`,
  as the example of an out-of-date key.

The history was deliberately not rewritten to hide it. A rewrite would have broken the
signatures on earlier commits and changed every later commit's hash, and the file would still
have been reachable on GitHub through the first pull request. Saying so plainly is better than
appearing clean.

## Supported versions

The latest signed tag is the supported version (`v0.3.0` was the first). Fixes go to `main` and into the next tag; older tags are not patched.

There is no 0.3.1 release. The tag `v0.3.1` was created by mistake on the same commit as `v0.3.0` and holds the same code. Release tags in this repository cannot be moved or deleted, so it was left where it is and the next release is `v0.3.2`.
