# Terraform and provider versions. The provider blocks are in providers.tf.
terraform {
  # >= 1.10 for the S3 backend's native `use_lockfile` state locking, which
  # backend.tf depends on. Below 1.10 the option is silently unknown and the
  # state would go back to being unlocked.
  required_version = ">= 1.10, < 2.0"
  required_providers {
    # v5 since ticket. cloudflare_record became cloudflare_dns_record (moved.tf
    # carries every record across with no destroy), and the load balancer, pool
    # and email-routing schemas changed shape. Minor-pinned: v5 is a generated
    # provider and minors have changed schemas.
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5.29.0"
    }
    vultr = {
      source  = "vultr/vultr"
      version = "~> 2.21"
    }
  }
}
