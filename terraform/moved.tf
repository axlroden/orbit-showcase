# cloudflare provider v4 -> v5: cloudflare_record became cloudflare_dns_record.
# Each block moves the whole resource, so every record keeps its Cloudflare ID and
# the plan reads "moved", never destroy + create. Remove after the migration apply
# has run on master and a later plan is empty.

moved {
  from = cloudflare_record.google_mx
  to   = cloudflare_dns_record.google_mx
}

moved {
  from = cloudflare_record.google_site_verification
  to   = cloudflare_dns_record.google_site_verification
}

moved {
  from = cloudflare_record.google_dkim
  to   = cloudflare_dns_record.google_dkim
}

moved {
  from = cloudflare_record.app
  to   = cloudflare_dns_record.app
}

moved {
  from = cloudflare_record.portal_app
  to   = cloudflare_dns_record.portal_app
}

moved {
  from = cloudflare_record.lb_underlay
  to   = cloudflare_dns_record.lb_underlay
}

moved {
  from = cloudflare_record.k8s_underlay
  to   = cloudflare_dns_record.k8s_underlay
}

moved {
  from = cloudflare_record.hub
  to   = cloudflare_dns_record.hub
}

moved {
  from = cloudflare_record.hub2
  to   = cloudflare_dns_record.hub2
}

moved {
  from = cloudflare_record.hotspot_login
  to   = cloudflare_dns_record.hotspot_login
}

moved {
  from = cloudflare_record.demo_portal_wildcard
  to   = cloudflare_dns_record.demo_portal_wildcard
}

moved {
  from = cloudflare_record.portal_wildcard
  to   = cloudflare_dns_record.portal_wildcard
}

moved {
  from = cloudflare_record.liftoff_wildcard
  to   = cloudflare_dns_record.liftoff_wildcard
}

moved {
  from = cloudflare_record.garage_web_wildcard
  to   = cloudflare_dns_record.garage_web_wildcard
}

moved {
  from = cloudflare_record.mg_spf
  to   = cloudflare_dns_record.mg_spf
}

moved {
  from = cloudflare_record.mg_dkim
  to   = cloudflare_dns_record.mg_dkim
}

moved {
  from = cloudflare_record.mg_tracking
  to   = cloudflare_dns_record.mg_tracking
}

moved {
  from = cloudflare_record.mg_dmarc
  to   = cloudflare_dns_record.mg_dmarc
}

moved {
  from = cloudflare_record.apex_dmarc
  to   = cloudflare_dns_record.apex_dmarc
}

moved {
  from = cloudflare_record.apple_domain_verification
  to   = cloudflare_dns_record.apple_domain_verification
}

moved {
  from = cloudflare_record.india
  to   = cloudflare_dns_record.india
}

moved {
  from = cloudflare_record.india_portal_wildcard
  to   = cloudflare_dns_record.india_portal_wildcard
}
