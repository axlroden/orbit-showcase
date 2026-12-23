# Cloudflare Load Balancer for the Kubernetes/Talos API endpoint.
#
# DNS-only mode (proxied=false): Cloudflare cannot proxy raw TLS on :6443, but
# the LB still answers DNS queries with only origins whose health monitor
# passes, TTL 30s - so k8s.example.com never resolves to a dead node. This
# replaces the plain round-robin A records (which kept serving dead IPs).
#
# In-cluster traffic does not depend on this: kubelets go through KubePrism
# (localhost proxy to all apiservers) and talosctl fans out over its endpoint
# list. This LB serves the nodes: joining ones, and any use of the Talos
# clusterEndpoint. It is not a way in for people. The node firewalls admit 6443
# and 50000 only from the nodes, KubeSpan and the staff tunnels (6443 also from
# pods), so kubectl goes over the staff VPN to https://10.16.0.1:6443, or
# https://10.16.1.1:6443 on hub 2 ("Cluster access" in docs/wiki/08).
#
# Billing: Load Balancing subscription `load_balancing_basic_plus` (enabled
# 2026-08-13 via API on the account). Terraform does NOT own it - the pool
# below consumes origin units that were bought by hand, so changing the
# origin count here can outrun what is paid for. The unpublished `cf-lb-sub.sh verify`
# checks the two against each other; see ha-plan.md item 1 for the ratchet and
# the 2026-09-13 cancel/recreate.

resource "cloudflare_load_balancer_monitor" "k8s_api" {
  account_id = var.cloudflare_account_id

  # HTTPS to each node's Traefik (hostPort 443), which routes this Host and
  # /livez to THAT node's own apiserver over loopback
  # (infrastructure/controllers/networking/apiserver-health.yaml), so :6443 does
  # not need Cloudflare's ranges to reach it, and no node's
  # ingress-admin-apis admits them. allow_insecure: the probe
  # targets a node IP, so Traefik answers with its default certificate.
  # Anonymous apiserver auth is off, so the apiserver itself answers 401 with
  # "Unauthorized" in the body; Traefik's 404/502 pages cannot produce that, so it
  # proves this node's apiserver answers (not /livez's internal checks).
  type           = "https"
  method         = "GET"
  path           = "/livez"
  port           = 443
  header         = { Host = ["k8s.${var.zone}"] }
  expected_codes = "401"
  expected_body  = "Unauthorized"
  allow_insecure = true
  interval       = 60
  retries        = 2
  timeout        = 5
  description    = "kube-apiserver answers 401 through Traefik"

  # The destroy of this object is the outage README.md describes: every app
  # hostname (or the Kubernetes API endpoint) CNAMEs at a name that stops
  # resolving the moment it is gone, and a replace is a destroy first.
  # prevent_destroy makes Terraform refuse such a plan instead of running it;
  # a deliberate replacement removes this block in the same reviewed change.
  lifecycle {
    prevent_destroy = true
  }
}

# The origins of EVERY pool this config declares, keyed by pool, read by the
# precondition below. Cloudflare counts origin units per pool membership, so
# the same address in two pools is two units. A new pool adds its origin list
# here too, so the plan is refused before Cloudflare refuses the apply halfway
# (2026-09-05). The pools keep `for_each = { for ip in var.X ... }` literally:
# tests/dns/cloudflare-proxy-guard and tests/lib/dns_records parse that shape.
locals {
  lb_pool_origins = {
    controlplane = var.controlplane_ipv4s
  }
}

resource "cloudflare_load_balancer_pool" "controlplane" {
  account_id = var.cloudflare_account_id
  name       = "orbit-controlplane"
  monitor    = cloudflare_load_balancer_monitor.k8s_api.id

  # One node answering is enough to keep the record resolving.
  minimum_origins = 1

  origins = [
    for ip in var.controlplane_ipv4s : {
      name    = "node-${replace(ip, ".", "-")}"
      address = ip
      enabled = true
    }
  ]

  # Health checks from Western Europe - closest region to Nuremberg.
  check_regions = ["WEU"]

  # The destroy of this object is the outage README.md describes: every app
  # hostname (or the Kubernetes API endpoint) CNAMEs at a name that stops
  # resolving the moment it is gone, and a replace is a destroy first.
  # prevent_destroy makes Terraform refuse such a plan instead of running it;
  # a deliberate replacement removes this block in the same reviewed change.
  lifecycle {
    prevent_destroy = true

    # A REFUSAL, unlike checks.tf's lb_origin_units (a warning that reads the
    # LIVE pools and so cannot see origins this plan adds).
    precondition {
      condition     = sum(concat([0], [for origins in values(local.lb_pool_origins) : length(origins)])) <= var.lb_origin_units
      error_message = "The pools declared in lb.tf (local.lb_pool_origins) would consume more origin units than lb_origin_units says the subscription is paid for; raise the subscription (the unpublished cf-lb-sub.sh upgrade) and lb_origin_units before adding origins."
    }
  }
}

resource "cloudflare_load_balancer" "k8s_api" {
  zone_id       = data.cloudflare_zone.this.id
  name          = "k8s.${var.zone}"
  default_pools = [cloudflare_load_balancer_pool.controlplane.id]
  fallback_pool = cloudflare_load_balancer_pool.controlplane.id
  # proxied defaults to false (DNS-only); the provider forbids setting it
  # together with ttl.
  ttl         = 30
  description = "Talos/Kubernetes API - health-checked DNS failover"
  # Declared rather than left implicit, and it is the live value - so this
  # closes a standing plan diff with NO write to the load balancer that fronts
  # the Talos API. Left unset, the effective policy is Cloudflare's default,
  # which resolves to "off" only while there is a single default pool: add a
  # region or POP pool later and the same silence becomes geo steering on the
  # Kubernetes API endpoint. One line buys that off.
  steering_policy = "off"

  # The destroy of this object is the outage README.md describes: every app
  # hostname (or the Kubernetes API endpoint) CNAMEs at a name that stops
  # resolving the moment it is gone, and a replace is a destroy first.
  # prevent_destroy makes Terraform refuse such a plan instead of running it;
  # a deliberate replacement removes this block in the same reviewed change.
  lifecycle {
    prevent_destroy = true
  }
}

# This monitor was applied independently while the ingress load-balancer work
# was blocked on Cloudflare's origin-unit limit. Keep it declared: removing it
# from configuration makes an otherwise unrelated `terraform apply` destroy a
# live Traefik reachability check.
#
# IT IS DELIBERATELY NOT ATTACHED TO A POOL - see the http_app comment below.
# A monitor with no pool costs nothing and checks nothing; it is kept because
# it is the only piece of the finer-grained design that already exists live,
# and attaching it is the one-line change if the origin allowance is ever
# raised. Do not "tidy" it away.
#
# It accepts every non-5xx response because a request without an application
# Host header correctly receives Traefik's default 404; that still proves TLS
# termination and the ingress process are healthy. expected_codes uses
# "2xx,3xx,4xx" rather than the semantically equivalent "200-499": Cloudflare's
# live API rejects a numeric range spanning multiple hundreds (error 1002, "not
# a valid code for HTTPS monitors"); comma-separated single-hundred wildcards
# are the documented accepted syntax and were verified live
# (id=0123456789abcdef0123456789abcdef).
resource "cloudflare_load_balancer_monitor" "traefik_https" {
  account_id     = var.cloudflare_account_id
  type           = "https"
  method         = "GET"
  path           = "/"
  port           = 443
  interval       = 60
  retries        = 2
  timeout        = 5
  allow_insecure = true
  expected_codes = "2xx,3xx,4xx"
  description    = "Traefik ingress HTTP(S) reachability"

  # The destroy of this object is the outage README.md describes: every app
  # hostname (or the Kubernetes API endpoint) CNAMEs at a name that stops
  # resolving the moment it is gone, and a replace is a destroy first.
  # prevent_destroy makes Terraform refuse such a plan instead of running it;
  # a deliberate replacement removes this block in the same reviewed change.
  lifecycle {
    prevent_destroy = true
  }
}

# lb.example.com completes the unpublished ha-plan.md item 1, "Ingress HA DNS": every
# HTTP(S) app hostname CNAMEs here (dns.tf) instead of pinning to one node's
# fixed IPv4, so a dead node stops being served in DNS.
#
# IT REUSES THE orbit-controlplane POOL ABOVE, AND THAT IS A DELIBERATE
# TRADE-OFF, NOT AN OVERSIGHT. The obvious design is a second pool with its
# own HTTPS:443 monitor (traefik_https, right above). That design was built,
# approved and applied on 2026-09-05 - and Cloudflare rejected it:
#
#   error creating load balancer pool: adding 3 origins to current total (3)
#   would surpass the limit (5): validation failed (1002)
#
# The account's Load Balancing subscription allows 5 configured ORIGINS across
# all pools; orbit-controlplane already holds 3, and origins are counted per
# pool-membership, so the same three node IPs in a second pool cost 3 more.
# Pools and load balancers themselves are capped at 20 - only origins are
# scarce. Pointing this LB at the existing pool is therefore 0 new origins and
# no change to the bill, which is what ha-plan.md item 1 said to do in the
# first place ("Pools are account-level - reuse orbit-controlplane origins
# where it fits").
#
# WHAT THAT COSTS, STATED PLAINLY: a Cloudflare pool carries exactly ONE
# monitor, and orbit-controlplane's is k8s_api (HTTPS :443 /livez, answered by
# the node's own apiserver through Traefik, ticket). So ingress failover is
# driven by that probe: a node is dropped from app DNS when its Traefik is down
# AND when its apiserver is down, even if the other half still serves. The
# signal is no longer pure node loss; it is node loss plus either process. That
# is the finer signal the sixth origin unit would have bought, paid for with
# the coupling that an apiserver fault on one node also removes that node's
# app traffic. If every node fails the probe the pool is its own fallback, so
# names keep resolving to all three nodes.
#
# The monitor swap is NOT an alternative: moving orbit-controlplane onto
# traefik_https would fix ingress failover by breaking the Kubernetes API's,
# which is the more critical of the two.
#
# DNS-only (proxied=false, ttl=30), matching k8s_api and today's plain A
# records: this closes ha-plan item 1 (failover) without touching
# sec-05-cloudflare-origin-ip-is-published-on-five-records (WAF/DDoS via
# Cloudflare proxying), which the human separately ruled "as intended" - see
# dns.tf's comment on the app record block for how the two relate.
resource "cloudflare_load_balancer" "http_app" {
  zone_id       = data.cloudflare_zone.this.id
  name          = "lb.${var.zone}"
  default_pools = [cloudflare_load_balancer_pool.controlplane.id]
  fallback_pool = cloudflare_load_balancer_pool.controlplane.id
  # proxied defaults to false (DNS-only); the provider forbids setting it
  # together with ttl - same constraint as k8s_api above.
  ttl             = 30
  description     = "Traefik ingress - health-checked DNS failover for app hostnames"
  steering_policy = "off"

  # The destroy of this object is the outage README.md describes: every app
  # hostname (or the Kubernetes API endpoint) CNAMEs at a name that stops
  # resolving the moment it is gone, and a replace is a destroy first.
  # prevent_destroy makes Terraform refuse such a plan instead of running it;
  # a deliberate replacement removes this block in the same reviewed change.
  lifecycle {
    prevent_destroy = true
  }
}
