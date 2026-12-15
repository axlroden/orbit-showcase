# Every node's Talos API and the apiserver answer for the DNS endpoint and for
# all three node addresses, so talosctl and kubectl work whichever node the
# load balancer hands out. Derived from topf.yaml, not typed twice.
machine:
  certSANs:
    - {{ .Data.apiHostname }}
{{- range .Data.nodeIPs }}
    - {{ . }}
{{- end }}
---
# 1.14 document form of cluster.apiServer.certSANs.
apiVersion: v1alpha1
kind: KubeAPIServerConfig
# 1.14 adds startup, readiness and liveness probes on /livez and /readyz that
# are unauthenticated, so they need anonymous access to the health paths.
# Anonymous auth stays off here (00-machine.yaml.tpl), as on the 1.13 nodes,
# which run the apiserver with no probes. Keep that shape.
startupProbes: false
certExtraSANs:
  - {{ .Data.apiHostname }}
{{- range .Data.nodeIPs }}
  - {{ . }}
{{- end }}
