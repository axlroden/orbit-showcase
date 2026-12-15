# Plan-time assertions (Terraform 1.5+ check blocks). A failed check is a
# WARNING on plan and apply, never a refusal - the refusal for the dangerous
# plan shape is tests/ci/tf-lb-record-ordering-guard, which reads the plan JSON.
# What a check buys is that the number is looked at on every plan, in CI,
# rather than when somebody remembers to run the unpublished `cf-lb-sub.sh verify`.

# The origin units the pools consume may not exceed what the subscription is
# paid for. Cloudflare counts origins per pool membership, so the same three
# addresses in a second pool cost three more units - that is exactly how the
# 2026-09-05 apply failed halfway (lb.tf, http_app). The subscription itself
# has no data source, so the allowance is var.lb_origin_units. This reads the
# LIVE pools, so it cannot see origins a plan is about to add; the refusal for
# that is the precondition on cloudflare_load_balancer_pool.controlplane in
# lb.tf, which counts the pools declared in config.
check "lb_origin_units" {
  data "cloudflare_load_balancer_pools" "all" {
    account_id = var.cloudflare_account_id
  }

  assert {
    condition     = sum(concat([0], [for p in data.cloudflare_load_balancer_pools.all.result : length(p.origins)])) <= var.lb_origin_units
    error_message = "Load balancer pools consume more origin units than lb_origin_units says the subscription is paid for; raise the subscription (the unpublished cf-lb-sub.sh upgrade) before adding origins."
  }
}

# The pool declared here and the nodes declared for Talos are the same three
# machines. A node added to one and not the other is a load balancer that
# sends traffic to nothing, or a node nothing can reach.
check "controlplane_matches_pool" {
  assert {
    condition     = toset([for o in cloudflare_load_balancer_pool.controlplane.origins : o.address]) == toset(var.controlplane_ipv4s)
    error_message = "The controlplane pool origins and var.controlplane_ipv4s disagree."
  }
}
