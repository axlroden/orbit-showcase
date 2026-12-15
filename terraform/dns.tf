# Cloudflare DNS for example.com. HTTP(S) app hostnames are CNAMEs to
# lb.example.com (the unpublished ha-plan.md item 1, "Ingress HA DNS") - the
# health-checked Cloudflare Load Balancer in lb.tf, which serves only nodes
# currently passing its check, instead of pinning every app to one node's fixed
# IPv4. Non-HTTP(S) records (RADIUS/WireGuard endpoints, the Mailgun sending
# subdomain below) still resolve straight to var.ingress_ipv4 - they do not go
# through Traefik, so the LB does not apply to them.
#
# Be precise about what the health check is, because lb.tf reuses the
# orbit-controlplane pool to stay inside Cloudflare's 5-origin allowance: it is
# the apiserver /livez answered through each node's Traefik on 443, NOT a Traefik check of its own. Same three nodes, so a node
# going down removes it from these records - which is what item 1 is for. A node
# that is up with a broken Traefik is dropped too (it cannot answer). lb.tf's comment on
# cloudflare_load_balancer.http_app has the full trade-off.
#
# ttl = 60 AND NOT 30, WHICH IS NOT A STYLE CHOICE: Cloudflare accepts ttl 30 on
# a load balancer but rejects it on a plain DNS record (error 9021, minimum 60).
# The 2026-09-05 attempt that used 30 here failed on its first create - AFTER
# terraform had already destroyed all 24 records, because they depend only on
# the LB's name string and nothing orders the graph the other way. A failed
# apply on this file is not a no-op rollback; see ha-plan.md item 1.
#
# THE PORTAL RECORDS WERE HELD BACK AS A RECORDS UNTIL ticket, NOT ANY MORE:
# see local.walled_garden_hosts for the mechanism and what unblocked them.
#
# THE ORDERING LESSON THAT COST TWO ROLLBACKS, kept because it is what makes
# this file safe to change again: DNS-level HA in front of app-level single-node
# reachability converts a hidden defect into a visible outage. The first flip
# (2026-09-05) was rolled back within minutes because five hostnames - netbox,
# keep, zabbix, demo, demo-portal - answered only on the node their pod sat on
# and 502'd from the other two. That was ticket (a cross-node hostNetwork
# source-address problem, fixed by #149), not a DNS fault. Before touching the
# record type here again, re-run the per-node matrix: every hostname, all three
# node IPs, via curl --resolve, and compare RESPONSE HEADERS and not only status
# codes - Traefik's own default 404 matches on every node too and reads as
# agreement. Measured that way on 2026-09-05, all 24 names agreed across
# 203.0.113.14 / 203.0.113.15 / 203.0.113.17.
#
# AND VERIFY THE CERTIFICATE. That pass found `api` and `login` serving
# Traefik's self-signed default (no route, no Certificate) - identically on all
# three nodes and identically before the flip, so not a regression from it, but
# invisible for as long as the matrix ran with `-k`. `login` is correct by
# design: mikrotik boxes answer that name locally from a cert certsync ships
# them, and nothing terminates it here. `api` was not, and ticket retired it -
# see the note where its map entry used to be.
#
# THE `-k` WAS NEVER FORCED, WHICH IS THE CORRECTION WORTH CARRYING. This file
# used to say the matrix had to run with `-k` because a node-targeted request
# cannot present a matching cert. That is not how curl works: `--resolve`
# changes only which ADDRESS is dialled, while SNI and the hostname the chain is
# verified against stay the name you asked for. Verification-on plus `--resolve`
# is a perfectly good per-node probe, and it is what caught this - three nodes,
# three `curl: (60)`. So the TLS blindness was a habit, not a constraint, and
# the unpublished check-app-hostname-tls.sh now runs both passes with a control that
# proves the verifying pass can still fail.
#
# The declaration-level half of the same class is the unpublished dns-app-hostname-coverage check,
# which fails a record published here with no route and no cert in the Flux
# render - at PR time, without a cluster. Prefer fixing a red there to
# discovering it from a node again.
#
# THE "failed apply is not a no-op rollback" HAZARD ABOVE WAS MISDIAGNOSED ONCE
# AND FIXED PROPERLY LATER - read terraform/README.md
# before running `terraform apply` here. The original write-up named a missing
# `depends_on` as the fix; that is wrong; a replace's DESTROY of an old record
# is never ordered against another resource's CREATE, `depends_on` cannot
# express that ordering, and `terraform validate` cannot catch it either - it
# passed on the exact plan that caused the outage. `tests/ci/tf-lb-record-ordering-guard`
# refuses the dangerous plan shape before `apply` runs; terraform/README.md has
# the two-phase procedure.

data "cloudflare_zone" "this" {
  filter = {
    name = var.zone
  }
}

locals {
  # host -> subdomain. Apex is the marketing/portal root; app hosts below.
  #
  # HISTORY: `api` WAS DROPPED, AND THAT WAS A DECISION, not an
  # omission - which is why it is written here rather than left as a gap.
  # `api = "api"` sat in this map described as "nova API + portal public
  # endpoints", and nothing in any repo has ever served it: nova puts its API
  # and admin SPA on one origin, admin.example.com (nova's unpublished ingress.yaml),
  # nova's own mikrotik bootstrap defaults to that name (internal/api/
  # mtbootstrap.go publicBaseURL), and the cluster has neither an Ingress nor a
  # Certificate for `api`. So the record published our ingress addresses under a
  # name that answered every caller with an untrusted certificate and a 404.
  #
  # WHAT MADE IT DECIDABLE rather than a matter of taste: the one thing that
  # wants this hostname is nova's guest-marketing contract (nova
  # docs/api/guest-marketing.md), whose double opt-in and unsubscribe links are
  # built from NOVA_PUBLIC_BASE_URL - and that variable is set nowhere in this
  # repo, with no mailer configured either, so nova disables those links
  # outright (internal/api/portal_contact.go returns early on an empty
  # publicBase). The feature that would need the origin is not deployed, so
  # nobody can be calling it, and NXDOMAIN is strictly better than an endpoint
  # that teaches people to click through a certificate warning aimed at our own
  # nodes.
  #
  # PUTTING IT BACK IS ONE LINE, deliberately: when the guest-marketing origin
  # actually ships, re-add the entry AND the Ingress + Certificate in the same
  # change. The unpublished dns-app-hostname-coverage check fails the record without them.
  #
  # UPDATE 2026-09-27: the feature shipped, and it did NOT need
  # `api`. NOVA_PUBLIC_BASE_URL is now set, in nova's unpublished deployment.yaml, to
  # https://admin.example.com - that host already routes every /portal path
  # to nova-api and is opened pre-auth on gateways. So the reasoning above
  # ("set nowhere") is history.
  #
  # UPDATE 2026-10-19: the record is BACK, for a different reason
  # than the one ticket dropped it for. api.example.com is now the integrator
  # host for nova's public API: nova's unpublished public-api-ingress.yaml routes only
  # /public/ there (never the admin API or console) and carries its own
  # Certificate, in this same change as the record, as the way back above asks.
  records = {
    # Apex and www 307 to https://admin.example.com/login (ticket,
    # nova's unpublished apex-redirect.yaml). Cloudflare flattens the apex CNAME. Only
    # the CNAME is ours: the apex MX/SPF/DMARC/Apple TXT stay unmanaged, see
    # the Email Routing paragraph further down.
    apex = "@"
    www  = "www"

    admin   = "admin"   # nova admin UI
    portal  = "portal"  # beacon captive portal
    grafana = "grafana" # observability
    s3      = "s3"      # garage S3 API
    wiki    = "wiki"    # outline wiki
    attic   = "attic"   # nix binary cache (attic)
    alerts  = "alerts"  # alertmanager (internal)
    auth    = "auth"    # zitadel IdP (public)
    ruckus  = "ruckus"  # Ruckus vSZ UI behind a ZITADEL login (oauth2-proxy)
    liftoff = "liftoff" # BMC deploy tool behind a ZITADEL login (oauth2-proxy)
    pms     = "pms"     # inbound PMS webhook receiver (public: vendors deliver here)

    glitchtip = "glitchtip" # error tracking (public: browser SDKs post events)
    zabbix    = "zabbix"    # zabbix monitoring engine UI (internal-ops only)
    netbox    = "netbox"    # netbox inventory source of truth UI (internal-ops only)
    keep      = "keep"      # keep alert dedup/correlation UI (internal-ops only)
    unifi     = "unifi"     # UniFi OS Server controller UI (internal-ops only)
    support   = "support"   # zammad helpdesk (staff sign in with ZITADEL; customers use email)

    # Apple MDM device endpoints (nova F10). Apple TVs on guest VLANs check in
    # here. Its own host because device enrollment profiles bake the URL in
    # permanently - a managed fleet can never be moved off it without erasing
    # and re-enrolling every box, so it must not ride on admin's lifecycle.
    mdm = "mdm"

    # nova public integrator API: only /public/ is routed, see
    # nova's unpublished public-api-ingress.yaml. This is the deliberate return of `api`
    # that the ticket note above describes, with its Ingress and cert shipped
    # in the same change.
    api = "api"

    # The nova-demo stack. Adopted into terraform 2026-08-19: they existed in
    # the zone but not in state, while pointing at var.ingress_ipv4 - which
    # terraform owns. An ingress change would have rewritten every record here
    # and silently left these behind, with a clean plan throughout.
    demo        = "demo"
    demo_portal = "demo-portal"

    flux-webhook = "flux-webhook" # Flux webhook receiver (CI pings for instant image scans)

    # almanac reporting portal. Moved off the home Proxmox host, which is its
    # own single point of failure - almanac.example.org points at the home WAN and
    # went down with that box on 2026-08-23. The old name is deliberately left
    # alone here: it is in example.org, a different zone this terraform does not
    # manage, and retiring it is a separate decision.
    almanac = "almanac"
  }
}

# Comments that already existed on adopted records. Declared rather than left
# out: terraform would otherwise null them on the first apply, deleting four
# pieces of operational context somebody wrote by hand - the same shape as the
# load balancer's steering_policy, and the same remedy. Declaring them also
# moves the text into review, where it belongs.
locals {
  record_comments = {
    demo        = "nova demo (nova-demo namespace on orbit)"
    demo_portal = "nova demo portal (beacon-demo)"
  }
}

locals {
  # Keys of local.records that must KEEP resolving to the single
  # var.ingress_ipv4 rather than CNAMEing at the load balancer, plus their
  # wildcards (cloudflare_dns_record.portal_wildcard, demo_portal_wildcard).
  #
  # THE MECHANISM, read out of nova rather than assumed: a mikrotik hotspot's
  # walled garden has two tables, and only one of them is hostname-based.
  # nova/internal/api/gwseed.go seeds `WalledGarden.Hosts` with the portal
  # hostnames (dst-host - HTTP only) and `WalledGarden.IPs` with exactly one
  # entry, `portalIngressIP()`, hardcoded to "203.0.113.14" with no override
  # set anywhere in this repo. nova/internal/routeros/applier_hotspot.go writes
  # that single address into /ip/hotspot/walled-garden/ip as the dst-address
  # allow. An unauthenticated guest opening HTTPS to the portal therefore
  # matches on ADDRESS, not on name - so the moment DNS hands that guest
  # 203.0.113.15 or 203.0.113.17 the connection is not in the walled garden
  # and the splash page never loads. Spreading these names over three addresses
  # is exactly the CDN/round-robin case both codebases warn about.
  #
  # Meridian boxes do NOT have this problem and are not the reason for this
  # list: meridian/modules/portal-whitelist.nix re-resolves the portal host,
  # loads EVERY returned A record into the nft `wl` set, and pins guest dnsmasq
  # from the same resolution - so set and pin cannot disagree whatever the LB
  # answers. The live fleet is 3 meridian gateways plus one enabled mikrotik
  # (chr-lab-01, a lab CHR); the retired ruckus/unifi rows do not serve guests.
  # So the exposure today is one lab box - but the seed shape is what every
  # future mikrotik hotspot gets, and a portal that silently fails pre-auth is
  # not something to discover from a hotel.
  #
  # ticket unblocked this: gwseed.go's WalledGarden.IPs now carries all three
  # controlplane addresses (203.0.113.14, 203.0.113.15, 203.0.113.17 -
  # note the third is in .53, not .52), applier_hotspot.go
  # already iterated the list with no length assumption, and chr-lab-01 (the
  # one enabled mikrotik in the fleet) was re-provisioned and confirmed on-box
  # via /ip/hotspot/walled-garden/ip/print - all three now match=accept. So an
  # unauthenticated guest's HTTPS connection reaches the walled garden whichever
  # of the three the LB hands out, and these four names can CNAME like the rest.
  walled_garden_hosts = []
}

# HTTP(S) app hostnames -> lb.example.com. See the file header for the ttl and
# for what the LB's health check actually watches.
resource "cloudflare_dns_record" "app" {
  for_each = var.ingress_ipv4 == "" ? {} : { for k, v in local.records : k => v if !contains(local.walled_garden_hosts, k) }

  zone_id = data.cloudflare_zone.this.id
  name    = each.value
  type    = "CNAME"
  content = cloudflare_load_balancer.http_app.name
  proxied = false
  ttl     = 60
  comment = lookup(local.record_comments, each.key, null)
}

# The captive-portal hosts held back from the LB - see local.walled_garden_hosts
# for why, and note this is a SEPARATE reason from the proxied=false exemption
# these names also carry in tests/dns/cloudflare-proxy-guard/EXEMPT. Split into their
# own resource rather than branched inside the one above so that the record type
# is readable in the plan, and so the guard keeps recognising both shapes.
resource "cloudflare_dns_record" "portal_app" {
  for_each = var.ingress_ipv4 == "" ? {} : { for k, v in local.records : k => v if contains(local.walled_garden_hosts, k) }

  zone_id = data.cloudflare_zone.this.id
  name    = each.value
  type    = "A"
  content = var.ingress_ipv4
  proxied = false
  ttl     = 300
  comment = lookup(local.record_comments, each.key, null)
}

# The portal/demo_portal state-only move (portal_app -> app, ticket) has
# applied and settled - state now holds them under cloudflare_dns_record.app
# directly, so the moved{} pair that recorded that rename is dropped per the
# original ticket plan (item 4). Re-add one only if walled_garden_hosts
# takes a name back in the future and the state needs to move again.

# k8s.example.com (Talos/Kubernetes API endpoint) is a health-checked
# Cloudflare Load Balancer, not plain A records - see lb.tf. It does, as of
# ticket, ALSO carry a dormant A underlay; the block directly below is that,
# and it does not change which of the two answers on a normal day.

# --- DORMANT A-RECORD UNDERLAY FOR THE TWO LOAD-BALANCER NAMES -----
#
# A CLOUDFLARE LOAD BALANCER IS NOT A DNS RECORD, and that is the whole
# exposure. It occupies a hostname from a different API surface entirely, so
# listing this zone's dns_records on 2026-09-06 returns 24 CNAMEs whose content
# is `lb.example.com` and NOT ONE RECORD ON THAT NAME ITSELF. The entire
# public app estate, plus the Talos/Kubernetes API endpoint, therefore hangs
# off two names that resolve only for as long as the Load Balancing
# subscription is alive.
#
# IT IS NOT ALIVE FOR LONG, and this was read rather than assumed: account
# subscription 0123456789abcdef0123456789abcdef carries
# cancel_at_period_end=true with current_period_end 2026-09-13T00:00:00Z.
# The unpublished cf-lb-sub.sh and the orbit-lb-sub-recreate task rebuy at 06:00Z, so the
# INTENDED gap is hours rather than days - but six hours of NXDOMAIN across
# every app hostname is still an outage, and a rebuy that fails is an
# open-ended one with nothing underneath it.
#
# WHAT CLOUDFLARE DOES WITH BOTH ON ONE NAME, which is the mechanism that makes
# this safe: an ordinary record and a load balancer may coexist on a hostname,
# and THE LOAD BALANCER TAKES PRECEDENCE while it is serving. Cloudflare
# documents the neighbouring state for a DISABLED load balancer - "if you have
# existing DNS records, these records will be served", and with none,
# "requests to the hostname will fail". So on a normal day these six records
# change nothing whatsoever; they answer only in the state that currently
# black-holes the estate.
#
# THE LAPSE IS NOT PROVED TO BEHAVE LIKE A DISABLE, and saying so is better
# than implying a measurement nobody made: the only way to measure a lapse is
# to let the subscription lapse. Disable is the documented neighbour, and the
# underlay costs nothing if the lapse turns out to behave differently.
#
# WHAT THIS IS NOT: parity with the load balancer. A plain A record over three
# addresses is round-robin with NO health checking, so for as long as it is
# serving, a dead node takes a third of the traffic. This is a FLOOR - it
# converts a total outage into partial degradation - and it is NOT a reason to
# stop caring about the subscription. ticket (move the rebuy trigger) is the
# complementary half and is still wanted. What makes the floor worth having at
# all is ticket (#149): cross-node reachability is fixed, so the other two
# nodes genuinely do serve every hostname - which was NOT true when #146
# measured a 2-of-3 failure and rolled the flip back.
#
# ttl = 60 AND NOT 30, for exactly the reason in this file's header: Cloudflare
# accepts ttl 30 on a load balancer and rejects it on a plain record (error
# 9021, minimum 60). The two LBs in lb.tf keep their 30; these cannot have it,
# and #146 is what a 30 here costs.
#
# GATED ON var.controlplane_ipv4s, NOT var.ingress_ipv4 like the app records
# above, because these follow the LOAD BALANCERS rather than the app estate -
# same as lb.tf, which is not gated on ingress_ipv4 either. An empty
# controlplane list yields no records, which is the only deactivation that
# means anything here.
resource "cloudflare_dns_record" "lb_underlay" {
  for_each = toset(var.controlplane_ipv4s)

  zone_id = data.cloudflare_zone.this.id
  name    = "lb"
  type    = "A"
  content = each.value
  proxied = false
  ttl     = 60
  comment = "ticket dormant underlay; the load balancer answers while it lives"
}

resource "cloudflare_dns_record" "k8s_underlay" {
  for_each = toset(var.controlplane_ipv4s)

  zone_id = data.cloudflare_zone.this.id
  name    = "k8s"
  type    = "A"
  content = each.value
  proxied = false
  ttl     = 60
  comment = "ticket dormant underlay; the load balancer answers while it lives"
}

# hub.example.com - the WireGuard hub's endpoint as a NAME, so the hub can
# change nodes without every gateway being re-provisioned (the unpublished ha-plan.md
# item 2, step 1). Gateways dial this on UDP 51822; nothing HTTP answers it,
# which is why it is exempt in the unpublished dns-app-hostname-coverage check and, as raw
# WireGuard that Cloudflare's proxy cannot carry, in tests/dns/cloudflare-proxy-guard.
#
# THE VALUE IS OWNED BY THE CLUSTER: hub-dns-follow (wg-portal namespace)
# re-points this record at the holder of the wg-hub-1 Lease, the wg-hub-agent hub
# pod, so terraform must not fight it. (The `comment` attribute below still names
# the wg-portal pod; it is left alone so this file does not plan an update of the
# record every gateway dials.) ignore_changes keeps terraform creating the
# record with today's hub as the floor and never "correcting" a failover.
# ttl 60 is the floor Cloudflare accepts on a plain record (see file header),
# and it bounds how long a gateway keeps resolving a dead hub.
resource "cloudflare_dns_record" "hub" {
  zone_id = data.cloudflare_zone.this.id
  name    = "hub"
  type    = "A"
  content = var.ingress_ipv4
  proxied = false
  ttl     = 60
  comment = "WireGuard hub endpoint; value follows the wg-portal pod (ha-plan item 2)"

  lifecycle {
    ignore_changes = [content]
  }
}

# hub2.example.com - the SECOND WireGuard hub's endpoint (ticket, two active hubs). Same mechanism as
# hub above: gateways dial UDP 51822 (staff UDP 51821 by IP), nothing HTTP answers it, and the value is owned by
# the cluster: hub-dns-follow-2 re-points it at the holder of the wg-hub-2 Lease. The content below is only the
# floor terraform creates it with (the same floor as hub; the follower moves it to node-4, where hub 2
# is pinned, within a minute of the hub 2 pod being Ready); ignore_changes keeps terraform from
# "correcting" a failover. ttl 60, not proxied (raw WireGuard).
resource "cloudflare_dns_record" "hub2" {
  zone_id = data.cloudflare_zone.this.id
  name    = "hub2"
  type    = "A"
  content = var.ingress_ipv4
  proxied = false
  ttl     = 60
  comment = "WireGuard hub 2 endpoint; value follows the wg-hub-2 Lease holder"

  lifecycle {
    ignore_changes = [content]
  }
}

# login.example.com gets its own resource rather than a key in the map above,
# because its blast radius is nothing like the others': it is the fleet-shared
# hotspot HTTPS login host. EVERY guest device on EVERY mikrotik site resolves
# it, nova's captive-portal API answers on it, and a fleet-shared certificate
# is issued for it (nova's unpublished hotspot-login-cert.yaml). A name that guest wifi
# stops working without should be legible in the plan on its own line, not one
# of eighteen map keys.
#
# Adopted into terraform 2026-08-19 - it had been live and unmanaged, riding
# an address terraform rewrites.
#
# THIS ONE DOES GO TO THE LB even though it is a captive-portal name, and the
# distinction from local.walled_garden_hosts is the mechanism: a mikrotik
# hotspot profile carries `dns-name = login.example.com`
# (nova/internal/api/gwseed.go hotspotLoginHost), so the ROUTER answers this
# name for its own guests and they never resolve it publicly. What the public
# record is actually for is the ACME HTTP-01 challenge for the fleet-shared
# cert, and that is served by Traefik, which is a DaemonSet on all three nodes -
# so putting it behind the LB is the one thing that keeps issuance working when
# a node is down. Measured 2026-09-05: this name returns Traefik's default 404
# byte-for-byte identically on all three nodes today, i.e. no route change.
resource "cloudflare_dns_record" "hotspot_login" {
  count = var.ingress_ipv4 == "" ? 0 : 1

  zone_id = data.cloudflare_zone.this.id
  name    = "login"
  type    = "CNAME"
  content = cloudflare_load_balancer.http_app.name
  proxied = false
  ttl     = 60
  comment = "hotspot HTTPS login cert - ACME HTTP-01 only; boxes answer locally"
}

# Wildcard for the demo portal's per-hotel subdomains - the demo-side twin of
# portal_wildcard below. Adopted 2026-08-19 with the demo records above.
#
# CNAMEs at the LB as of see local.walled_garden_hosts for why this
# was held back and what unblocked it.
resource "cloudflare_dns_record" "demo_portal_wildcard" {
  count = var.ingress_ipv4 == "" ? 0 : 1

  zone_id = data.cloudflare_zone.this.id
  name    = "*.demo-portal"
  type    = "CNAME"
  content = cloudflare_load_balancer.http_app.name
  proxied = false
  ttl     = 60
  comment = "nova demo portal (beacon-demo)"
}

# DELIBERATELY UNMANAGED, so the next enumeration does not re-raise them as
# strays: Cloudflare Email Routing owns the apex MX records
# (route{1,2,3}.mx.cloudflare.net), the apex SPF that authorises them, and the
# cf2024-1._domainkey DKIM record. They are generated and rotated by the
# platform; importing them buys a fight with Cloudflare on every Email Routing
# change. An unexplained exception is indistinguishable from an oversight -
# hence this paragraph.
#
# Note the two v=spf1 records in this zone are on DIFFERENT names and are both
# correct: notify.example.com authorises Mailgun (outbound, managed below),
# the apex authorises Cloudflare (inbound). One SPF record per name.

# Per-hotel portal subdomains (e.g. aurora.portal.example.com) resolve via a
# wildcard so beacon can serve any hotel slug without a DNS change per site.
#
# CNAMEs at the LB as of ticket - this was the one the walled garden hit
# hardest: nova seeded `<slug>.portal.example.com` into the hotspot's hostname
# table but allowed the address only once. See local.walled_garden_hosts for
# what unblocked it.
resource "cloudflare_dns_record" "portal_wildcard" {
  count = var.ingress_ipv4 == "" ? 0 : 1

  zone_id = data.cloudflare_zone.this.id
  name    = "*.portal"
  type    = "CNAME"
  content = cloudflare_load_balancer.http_app.name
  proxied = false
  ttl     = 60
}

# liftoff's per-session KVM origins (kvm-<id>.liftoff.example.com): one
# origin per connected BMC, proxied to that BMC's own HTML5 iKVM. Wildcard
# because the ids are minted per session. Plain HTTPS through Traefik, so the
# LB like every app host; the unpublished liftoff app carries the matching wildcard
# Certificate and Ingress rule.
resource "cloudflare_dns_record" "liftoff_wildcard" {
  count = var.ingress_ipv4 == "" ? 0 : 1

  zone_id = data.cloudflare_zone.this.id
  name    = "*.liftoff"
  type    = "CNAME"
  content = cloudflare_load_balancer.http_app.name
  proxied = false
  ttl     = 60
}

# Garage public web endpoint: <bucket>.web.example.com serves website-enabled
# buckets anonymously (meridian install assets). Wildcard so any public bucket
# resolves without a DNS change.
#
# Goes to the LB: this is plain HTTP(S) through Traefik with no captive-portal
# involvement. Verified 2026-09-05 that meridian-assets.web.example.com returns
# Garage's own 404 (text/html, 120 bytes - not Traefik's 19-byte default) from
# all three nodes, i.e. the backend is reachable cross-node.
resource "cloudflare_dns_record" "garage_web_wildcard" {
  count = var.ingress_ipv4 == "" ? 0 : 1

  zone_id = data.cloudflare_zone.this.id
  name    = "*.web"
  type    = "CNAME"
  content = cloudflare_load_balancer.http_app.name
  proxied = false
  ttl     = 60
}

# --- Mailgun (EU) outbound email for notify.example.com ---------------------
# Dedicated sending subdomain so sender reputation is isolated from the apex
# (example.com stays free for eventual Google Workspace). Records come from
# Mailgun's EU domain (api.eu.mailgun.net); SPF + DKIM are what gate sending,
# the tracking CNAME powers open/click stats. Send-only: no MX (we don't
# receive at this subdomain). DMARC starts at p=none (monitor) - tighten later.
resource "cloudflare_dns_record" "mg_spf" {
  zone_id = data.cloudflare_zone.this.id
  name    = "notify"
  type    = "TXT"
  content = "v=spf1 include:mailgun.org ~all"
  ttl     = 300
}

# 2048-bit DKIM key, the active Mailgun signing key since 2026-12-05.
# It replaced the RSA-1024 `email` selector, which is removed.
resource "cloudflare_dns_record" "mg_dkim_2048" {
  zone_id = data.cloudflare_zone.this.id
  name    = "mg202612._domainkey.notify"
  type    = "TXT"
  content = "k=rsa; p=MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA0sSOsu7vj6nVBd4qw5JAmOBUUlvrlSmQ0xBsI1gn8h0jDPoswvTmB6p0eZnSK5Kegjb5TL98IVza0MDdp1drzg6InZIbmqyLwuevq9nvq9/hNJgzWGEha0QdshDzPMYgBz6oHy+DTGRPCmsC4Kew7egDxNDNeCabTW4+HgUn6mlBFL0XGhA9IkaY8Eo6KAPbJMmoDF5hr4FWa40OiT6ima+vDJlmu03UPdpPomfBxyEyAIXZtRJrKLwARVQMeP46TPclegQlIc/mcSiV+1CSU0iKZM7GrluJw1d5xJ3tJNigLp3CVLF5hAUDkQ1OZsJMknnUGr2zTqPR223q529w+wIDAQAB"
  ttl     = 300
}

resource "cloudflare_dns_record" "mg_tracking" {
  zone_id = data.cloudflare_zone.this.id
  name    = "email.notify"
  type    = "CNAME"
  content = "eu.mailgun.org"
  proxied = false
  ttl     = 300
}

# DMARC for the Mailgun sending subdomain.
#
# The rua address changed 2026-08-19 from maintainer@example.org, and the reason is
# worth keeping: a rua destination in a DIFFERENT domain is an "external
# destination" under RFC 7489 7.1, and the receiving domain must publish
# <reporting-domain>._report._dmarc.<destination> to authorise it. example.org
# publishes no such record - checked, in both the subdomain and
# organizational-domain forms - so conforming reporters have been declining to
# send these reports for the life of the record. It was a monitoring record
# that monitored nothing.
#
# neo@example.com is inside the reported domain, so no authorisation record is
# needed, and Cloudflare Email Routing already forwards it to maintainer. Same
# destination in practice, without depending on a record in a zone this repo
# does not manage.
resource "cloudflare_dns_record" "mg_dmarc" {
  zone_id = data.cloudflare_zone.this.id
  name    = "_dmarc.notify"
  type    = "TXT"
  content = "v=DMARC1; p=none; rua=mailto:neo@example.com"
  ttl     = 300
}

# DMARC for the APEX. Until now example.com published no policy at all, so a
# receiver evaluating mail forged as @example.com had nothing to consult and
# no reason to reject it.
#
# POLICY, and the reasoning belongs next to it: nothing in this estate sends
# mail from the apex. nova's SMTP is unconfigured in production (no NOVA_SMTP_*
# key exists in the nova-app secret), alertmanager delivers to Slack rather than
# mail, and the only mail path that exists - Mailgun - sends from
# notify.example.com, which has its own record above. On a domain that sends
# nothing, p=none is the worst of the options: spoofable AND merely observed.
# Reports still arrive under p=reject, so nothing is lost by starting there.
#
# sp=reject covers subdomains that publish no record of their own. notify
# publishes one, so it is unaffected.
#
# ALIGNMENT IS DELIBERATELY LEFT RELAXED (no aspf=/adkim=). When nova's mail is
# eventually wired through Mailgun, a From of @example.com still passes because
# relaxed alignment matches on the organizational domain - notify.example.com
# and example.com share it. Tightening to strict would break that combination
# on a day nobody connected the two changes.
resource "cloudflare_dns_record" "apex_dmarc" {
  zone_id = data.cloudflare_zone.this.id
  name    = "_dmarc"
  type    = "TXT"
  content = "v=DMARC1; p=reject; sp=reject; rua=mailto:neo@example.com; fo=1"
  ttl     = 300
}

# Apple domain verification (Apple Business Manager); apex TXT, safe to keep.
resource "cloudflare_dns_record" "apple_domain_verification" {
  zone_id = data.cloudflare_zone.this.id
  name    = "@"
  type    = "TXT"
  content = "apple-domain-verification=e1CIvI6EZ7DeiSCD"
  ttl     = 300
}

# --- Inbound contact address: hello@example.com -> maintainer@example.org ------------
#
# The marketing site's "Book a demo" / "Talk to us" buttons point at this
# address (almanac site/index.html, decided 2026-09-27). It rides Cloudflare
# Email Routing, which is already live on the apex (the MX/SPF/DKIM records
# above are deliberately unmanaged - see that paragraph) and already forwards
# neo@example.com to the same inbox.
#
# Only the RULE is managed here. The destination address maintainer@example.org is an
# account-level object that Cloudflare created and verified when neo@ was set
# up by hand; declaring it as cloudflare_email_routing_address would try to
# create a second copy and fail. Referencing it by email in the action is how
# the platform links a rule to a verified destination. The neo@ rule and the
# (disabled) catch-all stay hand-managed, like the MX records: importing them
# buys the same fight with the platform for no gain.
resource "cloudflare_email_routing_rule" "hello" {
  zone_id = data.cloudflare_zone.this.id
  name    = "hello to the maintainer (site contact)"
  enabled = true

  matchers = [{
    type  = "literal"
    field = "to"
    value = "hello@example.com"
  }]

  actions = [{
    type  = "forward"
    value = ["maintainer@example.org"]
  }]
}
