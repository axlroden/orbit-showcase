# 0003. SOPS with age, plus an offline recovery recipient

Status: Accepted

## Context

Flux needs the cluster's secrets in Git to apply them, and the repository is the
only record of the desired state. Secrets therefore have to live in the
repository, encrypted, with diffs that stay reviewable.

An external secrets operator would add a controller, a backing store and a
failure mode for the cluster's own bootstrap, and would keep the secrets out of
the review flow. A single encryption key has the opposite problem: the one key
doubles as a single point of failure. It lives on an operator laptop and in the
cluster, so losing both makes every secret in the repository unreadable.

## Decision

- Encrypt secrets with SOPS and age, and let Flux decrypt them in-cluster. Only
  `data` and `stringData` values of Kubernetes Secrets are encrypted; keys and
  structure stay readable so diffs mean something.
- Encrypt every file to two age recipients. The operating key is on the
  operator's machine and in the cluster. The recovery key's private half exists
  only in an offline-capable password manager item, never on a laptop or in the
  cluster. Either key alone decrypts everything.
- Keep the private keys out of the repository, out of CI, and out of the
  tooling. CI that needs a credential gets that single credential as a
  repository secret, never the age key.
- Hand edits to the unencrypted part of a SOPS file break its MAC. The
  documented repair is to decrypt with `--ignore-mac` and re-encrypt.

## Consequences

- Losing the operator laptop and the cluster is recoverable through the
  recovery key; compromising the cluster does not expose the recovery key.
- Adding or rotating a recipient means `sops updatekeys` on every file, and
  verifying each key alone afterwards.
- The ciphertext is public-safe only as long as the keys stay private; the
  repository leaks nothing about values, but it does reveal which secrets exist.
- Secrets that must be identical in several namespaces are copies. Drift
  between copies is its own failure class and has its own check (see below).

## Enforced by

- `tests/security/secrets-encrypted/` fails on any `*.sops.*` file that is not
  actually encrypted, and on any plaintext Secret
- the `secret-pairing` check in `infrastructure/configs/checks/` compares
  declared copies of a shared secret
