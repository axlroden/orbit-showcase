# Terraform remote state in Cloudflare R2, EU jurisdiction.
#
# Moved off the self-hosted Garage (infrastructure/controllers/garage) on
# 2026-08-13 for one reason: STATE LOCKING. Garage has no consensus algorithm,
# so by its own documentation it cannot implement conditional writes for mutual
# exclusion - every racer wins. Terraform's `use_lockfile` acquires the lock
# with a conditional PutObject (If-None-Match), so on Garage there was no way
# to lock this state at all, and orbit ran unlocked. That same gap is what
# forced buzzer's object store from Garage to SeaweedFS (git hosting needs
# If-Match CAS).
#
# Backblaze B2 was evaluated first and rejected: its S3 API answers the
# lockfile PutObject with `501 A header you provided implies functionality
# that is not implemented`, and hashicorp/terraform#37143 was closed as not
# planned. B2 remains the off-site backup target, which it is good at.
#
# The bucket is jurisdiction-pinned to the EU (created with
# `cf-r2-jurisdiction: eu`, reported location EEUR). Jurisdiction CANNOT be
# changed after creation - a replacement bucket would have to be made. That is
# also why the endpoint host carries `.eu.`: jurisdiction-restricted buckets
# are only reachable on their own endpoint.
#
# Credentials: R2 S3 credentials for the bucket-scoped API token
# "orbit-terraform-state" (Workers R2 Storage Bucket Item Write, restricted to
# this bucket alone). Export before running terraform - see providers.tf:
#   export AWS_ACCESS_KEY_ID=$(sops -d ../secrets/infra.sops.yaml \
#     | yq -r '.cloudflare.r2_access_key_id')
#   export AWS_SECRET_ACCESS_KEY=$(sops -d ../secrets/infra.sops.yaml \
#     | yq -r '.cloudflare.r2_secret_access_key')
#
# R2 is not AWS, so the AWS-only validations stay skipped. region must be
# "auto". skip_s3_checksum stays: R2 rejects the newer default checksum
# headers the AWS provider would otherwise send.
terraform {
  backend "s3" {
    bucket = "orbit-terraform-state"
    key    = "orbit/terraform.tfstate"
    region = "auto"
    endpoints = {
      s3 = "https://0123456789abcdef0123456789abcdef.eu.r2.cloudflarestorage.com"
    }
    use_path_style              = true
    use_lockfile                = true
    skip_credentials_validation = true
    skip_region_validation      = true
    skip_requesting_account_id  = true
    skip_metadata_api_check     = true
    skip_s3_checksum            = true
  }
}
