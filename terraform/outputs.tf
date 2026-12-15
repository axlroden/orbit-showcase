# What other tooling needs to know about this state. Read with
# `terraform output`; nothing here is secret.

output "zone_id" {
  description = "Cloudflare zone id of var.zone."
  value       = data.cloudflare_zone.this.id
}

output "app_lb_hostname" {
  description = "The load balancer every HTTP(S) app hostname CNAMEs at."
  value       = cloudflare_load_balancer.http_app.name
}

output "k8s_api_hostname" {
  description = "The load balancer in front of the Talos/Kubernetes API."
  value       = cloudflare_load_balancer.k8s_api.name
}

output "controlplane_origins" {
  description = "Origins the controlplane pool serves; must equal talos/topf.yaml nodes[].ip."
  value       = [for o in cloudflare_load_balancer_pool.controlplane.origins : o.address]
}
