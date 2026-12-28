# Shared machine settings (every node), Talos 1.14 form. In 1.14 the generated
# base is multi-document (UnattendedInstallConfig, KubeCoreDNSConfig, ...) and
# Talos rejects a v1alpha1 field that a multi-doc kind also sets, so install,
# sysctls, coreDNS, node IP and the control-plane taint are documents below.
# The kubelet stays v1alpha1 (extraMounts has no document form), and the etcd
# advertised subnets stay v1alpha1. See README.md, "Upgrading Talos".
cluster:
  etcd:
    advertisedSubnets:
      - {{ .Data.publicSubnet }}
---
# Sysctls (1.14 document form).
apiVersion: v1alpha1
kind: SysctlConfig
params:
  # Let unprivileged (non-root) pods bind low ports, so Traefik on
  # hostNetwork can listen on :80/:443 without running as root. Missing
  # on a fresh node = Traefik crash-loops (hit on 2026-08-13).
  net.ipv4.ip_unprivileged_port_start: "0"
  # This cluster hosts the WireGuard hub: staff clients on wg1 reach the
  # admin subnets behind gateways on wg0 by being routed through it. The
  # CNI enables forwarding as a side effect; declared so a rebuild
  # reproduces it on purpose.
  net.ipv4.ip_forward: "1"
---
# Install target. topf injects the Image Factory installer image for
# talosVersion + schematicId; this document only overrides the disk. netcup
# vServers present the disk as virtio /dev/vda (not /dev/sda).
apiVersion: v1alpha1
kind: UnattendedInstallConfig
provisioning:
  diskSelector:
    match: disk.dev_path == "/dev/vda"
  wipe: true
---
# CoreDNS is Flux-owned (infrastructure/controllers/coredns) so it can carry
# the actions-runner toleration and a hostname spread. Talos's copy stays off;
# see README.md before any upgrade-k8s.
apiVersion: v1alpha1
kind: KubeCoreDNSConfig
enabled: false
---
# Kubelet node IP (1.14 document form of machine.kubelet.nodeIP). Public
# addresses, not the 10.15.0.0/24 WireGuard range the hub node also carries:
# node 1 advertised 10.15.0.1 before 2026-08-13 and that would have blocked
# the joins.
apiVersion: v1alpha1
kind: KubeNodeConfig
nodeIP:
  validSubnets:
    - {{ .Data.publicSubnet }}
taints:
  # All three nodes are control plane AND schedulable (3-node etcd quorum plus
  # pod failover in one shape; the unpublished ha-plan.md). 1.14 replaces
  # allowSchedulingOnControlPlanes with the node taints; delete the base
  # control-plane NoSchedule taint so the nodes match today (no taints).
  node-role.kubernetes.io/control-plane:
    $patch: delete
---
# Workload isolation stays OFF, as on the running 1.13 nodes. The 1.14 base
# turns it on; that moves containerd, the kubelet and all pods into a new PID
# and mount namespace and breaks hostPID and host-mount workloads
# (node-exporter, kube-router, fluent-bit, wg-hub-agent). Turning it on is its
# own change.
apiVersion: v1alpha1
kind: SecurityProfileConfig
workloadIsolation: false
---
# Kubelet: keep the v1alpha1 block. local-path-provisioner needs
# /var/mnt/local-path writable and shared in the kubelet's mount namespace, and
# only the v1alpha1 extraMounts bind gives that (the kubelet gets /var/mnt as
# rbind,rslave,ro otherwise). 1.14 has no KubeletConfig document equivalent for
# extraMounts, so delete the base document and let the v1alpha1 block carry the
# kubelet. A UserVolumeConfig is the long-term route but moves the data.
apiVersion: v1alpha1
kind: KubeletConfig
$patch: delete
---
machine:
  kubelet:
    # From topf.yaml data.kubeletVersion (Renovate-tracked), so a Kubernetes
    # bump cannot leave the kubelet pinned to the old tag.
    image: ghcr.io/siderolabs/kubelet:{{ .Data.kubeletVersion }}
    defaultRuntimeSeccompProfileEnabled: true
    # The 1.14 KubeletConfig document hardcodes this true; v1alpha1 does not.
    disableManifestsDirectory: true
    extraMounts:
      - destination: /var/mnt/local-path
        type: bind
        source: /var/mnt/local-path
        options: [bind, rshared, rw]
---
# Anonymous apiserver auth stays OFF, as on the running nodes
# (--anonymous-auth=false). The 1.14 base enables it for /livez, /readyz and
# /healthz on the public :6443; that is its own decision, not part of an upgrade.
apiVersion: v1alpha1
kind: KubeAuthenticationConfig
configuration:
  anonymous:
    enabled: false
    conditions: []
{{- if .Data.oidcClientId }}
  # OIDC sign-in through the in-cluster ZITADEL (the unpublished kubectl-oidc.md). Structured
  # AuthenticationConfiguration, not --oidc-* flags: it takes CEL, which the roles claim needs.
  # ZITADEL has no groups; a project role arrives as a key of the object claim
  # urn:zitadel:iam:org:project:roles, and each key becomes the group `oidc:<role>`
  # (bound in the unpublished rbac app). The user is `oidc:<verified email>`; the prefix keeps an OIDC
  # identity from ever colliding with a certificate user such as `admin`.
  # Rendered only once data.oidcClientId is set in topf.yaml, so merging the ZITADEL side first
  # changes nothing on the nodes. The API server reads the issuer's discovery document lazily,
  # so a ZITADEL outage only stops OIDC logins; the admin kubeconfig (certificate) is unaffected.
  jwt:
    - issuer:
        url: {{ .Data.oidcIssuer }}
        audiences:
          - "{{ .Data.oidcClientId }}"
        audienceMatchPolicy: MatchAny
      claimValidationRules:
        - expression: "claims.email_verified == true"
          message: "the ZITADEL email must be verified"
        # Pin the authorized party: ZITADEL issues a project's audience scope to any of its clients
        # without a grant check, so aud alone would accept a token minted through another application.
        - expression: "claims.azp == '{{ .Data.oidcClientId }}'"
          message: "the token must be issued to the kubectl application"
      claimMappings:
        username:
          expression: "'oidc:' + claims.email"
        # Read the roles claim with the optional index: on kube-apiserver 1.36 `'key' in claims`
        # compiles but fails every sign-in with "no such overload", and has() takes no URN key.
        # dyn() lets map() walk the role keys.
        groups:
          expression: "dyn(claims[?'urn:zitadel:iam:org:project:roles'].orValue({})).map(r, 'oidc:' + r)"
      userValidationRules:
        - expression: "!user.username.startsWith('system:')"
          message: "an OIDC user may not claim a system: name"
{{- end }}
