# 0006. CloudNativePG with barman archives and independent off-site dumps

Status: Accepted

## Context

Postgres is the system of record. The platform needs point-in-time recovery for
the main database and a recovery path that survives the loss of the cluster, its
storage and any credential the cluster holds.

A physical backup stream (base backups plus WAL) is the right tool for
point-in-time recovery, but it is only as safe as the credential that can read
it. Server-side encryption protects against the provider's disks, not against a
compromised key that sits in the cluster. Object storage inside the cluster
cannot be the only copy.

Measurement also mattered: the self-hosted S3 service used inside the cluster
accepts the `x-amz-server-side-encryption` header and neither applies nor echoes
it, so a configuration that says `encryption: AES256` reads as solved while
encrypting nothing.

## Decision

- Run Postgres with CloudNativePG, one cluster per application boundary.
- Archive the main database with barman, through CloudNativePG's Barman Cloud plugin
  (the operator's own barman support ends with 1.31): a nightly base backup plus continuous
  WAL to an off-site object store, 21-day retention, so recovery works to any
  second in that window. (30 days until December 2026; shortened to stay inside
  the store's free storage.)
- Independently, take a nightly logical `pg_dump` of every database, encrypt it
  client-side with rclone `crypt`, and write it to the same kind of off-site
  store. Mirror the Terraform state and the wiki the same way.
- Treat server-side encryption as a no-op against the in-cluster store: any path
  that writes there gets client-side encryption. It is real against the
  off-site provider and used there.
- Assert coverage nightly: every database and every bucket must have a recorded
  off-site copy, or an alert fires.

## Consequences

- Two recovery paths with different failure domains: barman for fine-grained
  recovery, encrypted dumps for the case where the barman credential is the
  thing that was compromised.
- The barman prefix is readable by anyone holding its bucket credential, which the
  cluster holds. A dedicated bucket and key per backup tree is the end state.
- Disk encryption of node storage is not done. If it is, the key must not live on
  the disk it protects.
- Shortening retention is not a security control and is not treated as one.

## Enforced by

- `infrastructure/configs/databases/` and `infrastructure/configs/backups/`
- the in-cluster `backup-coverage` check
- `tests/data/offsite-backup-guard/`
