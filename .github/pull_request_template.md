## What and why

<!-- The need, in a sentence or two. Link the issue if there is one. -->

## What changes in the cluster

<!-- Flux-managed objects added, changed or removed. A merge is a deploy. -->

## Checks

- [ ] `pre-commit run -a` passes
- [ ] `make test` passes (and the suite's `mutation-check.sh` if a guard changed)
- [ ] `make validate` passes for every entrypoint I touched
- [ ] No secret in plaintext; encrypted files were changed with `sops`, not by hand
- [ ] Examples use documentation values (`example.com`, `192.0.2.0/24`)

## Rollback

<!-- How to undo this, and anything a plain revert would not undo (image automation, CRDs, DNS). -->
