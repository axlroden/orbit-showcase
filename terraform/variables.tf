variable "zone" {
  description = "The Cloudflare zone every EU record lives in."
  type        = string
  default     = "example.com"
}

# WAN IPv4 of the primary netcup node. netcup 100004; the IP persists across
# reinstall. The hub records are not gated on it on purpose: emptying it must
# never destroy the names every gateway dials.
variable "ingress_ipv4" {
  description = "WAN IPv4 of the WireGuard hub node: the address hub and hub2 are created with (the cluster moves them afterwards). Empty removes the app CNAMEs, never the hub records."
  type        = string
  default     = "203.0.113.14"

  validation {
    condition     = var.ingress_ipv4 == "" || can(cidrnetmask("${var.ingress_ipv4}/32"))
    error_message = "ingress_ipv4 must be a plain IPv4 address or empty."
  }
}

# WAN IPv4s of all Talos control-plane nodes (netcup 100004/100002/100003).
# Origins of both load balancers, so guests' browsers and joining nodes reach a
# surviving node when one is down.
variable "controlplane_ipv4s" {
  description = "WAN IPv4s of every Talos control-plane node; the origins of both load balancers and the dormant A-record underlay. Must stay equal to talos/topf.yaml nodes[].ip."
  type        = list(string)
  default     = ["203.0.113.14", "203.0.113.15", "203.0.113.17"]

  validation {
    condition     = length(var.controlplane_ipv4s) == length(distinct(var.controlplane_ipv4s)) && alltrue([for ip in var.controlplane_ipv4s : can(cidrnetmask("${ip}/32"))])
    error_message = "controlplane_ipv4s must be distinct plain IPv4 addresses."
  }
}

# Cloudflare account (example.com zone owner); LB monitors/pools are
# account-scoped resources.
variable "cloudflare_account_id" {
  description = "Cloudflare account that owns the zone; load balancer monitors and pools are account-scoped."
  type        = string
  default     = "0123456789abcdef0123456789abcdef"

  validation {
    condition     = can(regex("^[0-9a-f]{32}$", var.cloudflare_account_id))
    error_message = "cloudflare_account_id is a 32-character hex id."
  }
}

# The Load Balancing subscription's origin allowance. Terraform does not own
# the subscription (the unpublished cf-lb-sub.sh does, and the ratchet described there
# is why). Two things compare against this number at plan time: the
# precondition on cloudflare_load_balancer_pool.controlplane (lb.tf) REFUSES a
# plan whose declared pools (local.lb_pool_origins) need more units, so an
# origin added here fails the plan before Cloudflare refuses it mid-apply -
# which is how 2026-09-05 lost every app record (README.md); and checks.tf's
# lb_origin_units WARNS when the live pools, including any created outside
# terraform, already exceed it. Lowering it below what the pools use fails
# both, which is the point.
variable "lb_origin_units" {
  description = "Origin units the Cloudflare Load Balancing subscription is paid for. Pools may not consume more."
  type        = number
  default     = 5

  validation {
    condition     = var.lb_origin_units >= 3
    error_message = "lb_origin_units below 3 cannot fund the three-node controlplane pool."
  }
}
