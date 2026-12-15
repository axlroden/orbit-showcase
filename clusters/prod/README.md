# clusters/prod

The Flux entrypoint for the EU cluster (`flux-system` root Kustomization,
path `./clusters/prod`). `kustomization.yaml` lists what is applied here:

| File | Flux Kustomizations | Renders |
|---|---|---|
| `flux-system/` | `flux-system` (bootstrap) | the Flux controllers and the GitRepository |
| `infrastructure.yaml` | `infra-sources` -> `infra-controllers` -> `infra-configs` | the `ks.yaml` of every chart source, controller and config group |
| `apps.yaml` | `apps` | the `ks.yaml` of every app and runner pool under `apps/` |
| `policies.yaml` | `policies` | the admission policies in `policies/` (Kyverno, Audit) |
| `image-automation.yaml` | - | ImageRepository / ImagePolicy / ImageUpdateAutomation |
| `notifications.yaml` | - | the Alertmanager Provider and the Alert |

The parents carry `wait: true`, so `dependsOn: infra-configs` on an app still
means every controller and config group is Ready. The children (the Flux
Kustomizations that apply manifests) are declared next to those manifests:
`apps/<app>/ks.yaml`, `infrastructure/controllers/<name>/ks.yaml`,
`infrastructure/configs/<group>/ks.yaml`. Their shared defaults come from
`components/flux-defaults`.

## Push-to-live fast path

Deploys are webhook-driven, polls are only fallbacks (see
`infrastructure/configs/flux/flux-webhook.yaml`):

1. App CI (nova/beacon/comet) pushes `build-<n>` to ghcr, then POSTs the
   `images` Receiver -> immediate registry scan (fallback poll: 2m).
2. ImagePolicy update triggers image-automation (event-driven) -> bot commit
   to this repo.
3. A GitHub webhook on this repo POSTs the `orbit-git` Receiver on every
   push -> immediate source fetch (fallback poll: 1m), kustomizations apply.

ghcr push -> rolled out is well under a minute; a full app deploy is
dominated by the CI build itself.

## Rolling back an app image

`git revert` alone is undone by the next scan: the ImagePolicy still selects
the newest build. Suspend the automation (`apps`, in `image-automation.yaml`)
first, revert with an `Image-Rollback: <reason>` line in the commit message,
and resume only once a higher, fixed build exists:

```
flux suspend image update apps
flux resume image update apps
```

A forgotten suspend raises `FluxSuspended` after 30m.
