# Provider configuration. Versions are pinned in versions.tf.
#
# Credentials come from the environment, never from HCL: in CI from the four
# repository secrets terraform.yml maps (README.md, "Credentials"); by hand,
# decrypted from the unpublished infra.sops.yaml with the orbit age key.
#
# A worthwhile next step once CI runs with the age key or a scoped SOPS
# provider token: Terraform 1.10+ ephemeral values let the token be read
# straight from the SOPS file at plan time without ever landing in the plan
# or state (`ephemeral "sops_file"` from the carlpett/sops provider), which
# would retire the four copies in GitHub secrets. The unpublished gitops-structure.md.

# Token comes from the environment, decrypted from the unpublished infra.sops.yaml:
#   export CLOUDFLARE_API_TOKEN=$(sops -d ../secrets/infra.sops.yaml | yq '.cloudflare.api_token')
provider "cloudflare" {}

# India region (Vultr Mumbai). Key from the same SOPS file:
#   export VULTR_API_KEY=$(sops -d ../secrets/infra.sops.yaml | yq '.vultr.api_key')
provider "vultr" {}
