# Tools image for the WireGuard hub's helper workloads in namespace wg-portal:
# wg-hub-admin-guard, wg-hub-snat, wg-portal-port-wall, wg-hub-route (both
# containers), wg-hub-reaper and hub-dns-follow. Their scripts live in the
# manifests; this image only carries the binaries they call:
#   iptables, iptables-restore, ip6tables, ip6tables-restore (nf_tables backend)
#   ip (iproute2: route proto/onlink, rule, link)   wg   curl   jq
#   busybox sh, awk, sed, grep, cut, sort, tr, wc, date, sleep
# The iptables backend MUST be nf_tables, the one flannel and kube-router use on
# Talos (no legacy tables there): a legacy-backend rule would land in tables the
# kernel path never consults. The build fails if it is anything else.
#
# Built by the unpublished wg-hub-tools-image.yml workflow; what runs is pinned by
# digest in the manifests.
FROM alpine:3.24

RUN apk add --no-cache \
      curl \
      iproute2 \
      iptables \
      jq \
      wireguard-tools-wg \
    && for b in curl jq wg ip iptables iptables-restore ip6tables ip6tables-restore awk sed; do \
         command -v "$b" >/dev/null || { echo "missing: $b" >&2; exit 1; }; \
       done \
    && iptables -V | grep -F '(nf_tables)' \
    && ip6tables -V | grep -F '(nf_tables)'
