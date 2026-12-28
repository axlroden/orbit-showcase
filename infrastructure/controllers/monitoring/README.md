# Box monitoring backend (Zabbix replacement)

Single-node VictoriaMetrics + vmalert + Alertmanager + Grafana in namespace
`monitoring` (under `infrastructure/controllers/monitoring/`, not `apps/`),
ingesting metrics from the box fleet. Logs go through Loki and Fluent Bit in the same
directory.

## Components

| Piece | File | Notes |
|---|---|---|
| VictoriaMetrics single | `victoria-metrics.yaml` | 12mo retention, 40Gi local-path PVC on `node-3` (the node without a WireGuard hub), embedded scraper (no vmagent) |
| Remote-write ingest | `vm-remote-write.yaml` | ClusterIP + Traefik Ingress `vmetrics.fleet` routing only `/api/v1/write` to VM `:8428`, behind the `gateway-allow` middleware (WG gateway subnets only: 10.15.0.0/24 hub 1, 10.15.1.0/24 hub 2). Not a NodePort: NodePorts are unreachable over wg0 (same pattern as `loki-tunnel.yaml`) |
| mktxp | `mktxp.yaml`, `mktxp-secret.sops.yaml` | RouterOS exporter scraped on `:49090`; targets refreshed from nova by the `mktxp-refresh` CronJob (15m); read-only RouterOS creds plus a nova token in the secret; at 0 replicas until the first MikroTik gateway exists |
| vmalert | `vmalert.yaml` | rule groups `platform`, `flux`, `boxes`, `alerting` -> Alertmanager |
| Alertmanager | `alertmanager.yaml` | Slack receiver, `heartbeat` receiver (Better Stack), `email-oob` receiver (Mailgun relay); no volume, so it can run on any node |
| Grafana | `grafana.yaml`, `grafana-proxy.yaml`, `grafana-networkpolicy.yaml` | VM + Loki datasources; `grafana.example.com` is public behind `grafana-proxy` (oauth2-proxy, ZITADEL project Acme Infra, role check ON); in-cluster, only grafana-proxy and VM reach Grafana |

## Data flow

```
meridian boxes ── node_exporter (loopback) ── Alloy remote_write ──► https://vmetrics.fleet/api/v1/write (Traefik :443 hostPort on WG hub)
MikroTik boxes ── RouterOS API :8728 ◄── mktxp (in-cluster) ──► /metrics :49090 ──► VM scrape
nova           ── /metrics :8080 per pod ◄── VM scrape (jobs "nova" for nova-api, "nova-radius" for the RADIUS pods)
cluster/k8s    ── cadvisor/kubelet/kube-state/traefik/fluent-bit/garage/cnpg/blackbox ── VM embedded scrape
alerting path  ── alertmanager :9093 + vmalert :8880 ── VM scrape
VictoriaMetrics (:8428) ──► vmalert ──► Alertmanager;  Grafana reads VM
```

## Contract: meridian box side (`modules/metricship.nix` in meridian)

- node_exporter on loopback only (`127.0.0.1:9100`), never scraped from the cluster.
- Grafana Alloy scrapes it every 30s and remote-writes to
  `https://vmetrics.fleet/api/v1/write`. `vmetrics.fleet` is pinned to the WG
  hub (`10.15.0.1`) in the box's `/etc/hosts`; TLS is Traefik's default cert and
  Alloy skips verification (the payload is inside the tunnel).
- Every series carries the external label `nas_identifier = <box>` (from
  `MERIDIAN_NAS_ID` in `/etc/meridian/secret.env`, else the agent's configured
  NAS id, never the hostname). The `boxes` alerts and Grafana dashboards group by
  it. Alloy's WAL buffers in `/var/lib/alloy`.
- The agent's own `/metrics` (job `meridian`) goes the same way. Its
  `meridian_wan_active{nas_identifier,wan="primary|backup"}` feeds `WANFailoverActive`.

## Contract: nova side

- `/metrics` on each nova-api pod (`:8080`, bearer token, job `nova`) and on each
  nova-radius pod of both hubs (`:8080`, no token, job `nova-radius`), scraped in-cluster.
- `GET /api/v1/metrics/mikrotik-targets` (bearer token) emits a ready
  `mktxp.conf`: one `[<box>]` section per MikroTik box with `hostname = <wg_ip>`
  and `enabled = True`, no credentials and no port. mktxp's `seed-config`
  initContainer adds both: a `[default]` section with the read-only login from
  `mktxp-secret`, and `port = 8728` in every box section. While nova lists no box
  the CronJob changes nothing.

## External monitoring (Better Stack, one account, not reconciled by Flux)

Every component above has one replica, so two external legs cover the stack's own
death. This section is the source of truth for what the account must contain.

What survives a lost node: vmalert and Alertmanager are rescheduled after about
six minutes. VictoriaMetrics stays with its volume on `node-3`, so losing
the hub node (`node-2`) leaves metrics and alerts working, and losing
`node-3` stops both and only the heartbeat reports it. Loki and Grafana sit on the hub
node's disk, and Loki's chunks in Garage there: logs and dashboards are gone
until that node is back.

1. **Dead man's switch.** vmalert's `Watchdog` always fires; Alertmanager routes
   it to the `heartbeat` webhook receiver, which pings the Better Stack
   heartbeat every ~5m (`repeat_interval: 5m`, `group_wait: 0s`). Period 5 min,
   grace 5 min, so it pages at ~10 min of silence. The URL in
   `alertmanager-heartbeat.sops.yaml` is a capability URL, treat as secret.
   - **It proves only that one receiver delivers, and not the one humans read.**
     Slack can drop every alert while the heartbeat stays green. The `alerting`
     rule group in `vmalert.yaml` covers that gap.
   - **Out-of-band path:** `AlertmanagerNotificationsFailing` and
     `VMAlertSendingFailed` route to BOTH `email-oob` and `slack`, so the two
     integrations watch each other. Two routes are needed: a matching child
     route suppresses the parent's receiver even with `continue: true` (that
     only continues to siblings). After any route change run
     `amtool config routes test`; `AlertmanagerNotificationsFailing` must
     resolve to `email-oob,slack`.
   - Do not route delivery failures to the heartbeat's `/fail` path: Watchdog
     re-pings every 5m so it would flap, and a flapping alert gets muted.
2. **Active HTTP checks** (run on betterstack.com): `https://admin.example.com`
   (nova admin UI) and `https://portal.example.com` (beacon portal); status 2xx,
   3-min frequency, 120s confirmation, email alerts, SSL-expiry warning at 14d.
   Slack rides Better Stack's own integration (OAuth in their UI, not API-manageable).
   `api.example.com` has no monitor; a status monitor on `/public/v1/hotel`
   would have to accept 401.

## Alert rules for boxes

The `boxes` group in `vmalert.yaml` is the list; each rule's comment says what it
covers. A MikroTik box that stops answering is `MikrotikGatewayContactLost`, from
nova's poll, and does not need mktxp.

`NovaAPIDeploymentDegraded` lives in `platform`, not `boxes`: the group name is
carried onto the alert as `alertgroup`. Cert expiry is `CertExpiringSoon`
(critical, <10d, Traefik) and `ManagedCertRenewalStalled` (2d past the renewal time, cert-manager).
