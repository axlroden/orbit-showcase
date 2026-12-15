# Demo secrets

Every `*.sops.yaml` outside `clusters/local` is a **placeholder**: the same
Secret names and keys the real platform uses, with throwaway values, encrypted
with [SOPS](https://github.com/getsops/sops) to the age key in this folder.

`age.agekey` is the **private** half of that key and it is published on purpose.
It decrypts only these placeholders, so anyone can run the cluster locally
without being handed a secret. Do not reuse it for anything real.

```sh
export SOPS_AGE_KEY_FILE=demo/age.agekey
sops --decrypt infrastructure/configs/cert-manager/cloudflare-token.sops.yaml
```

The demo cluster ([clusters/local](../clusters/local/README.md)) has a published
key of its own, `clusters/local/demo-age-key.txt`. `make demo` loads it into the
cluster it boots, and Flux decrypts the demo's Secrets with it: the Grafana
login, the object store's root credentials and the database's backup
credentials, all for a cluster that exists only on your machine.

```sh
SOPS_AGE_KEY_FILE=clusters/local/demo-age-key.txt sops --decrypt clusters/local/monitoring/grafana-admin.sops.yaml
```

The real platform encrypts to different keys that are never committed.
