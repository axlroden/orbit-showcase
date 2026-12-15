# topf does not set the hostname by itself. HostnameConfig is the multi-doc
# form (Talos 1.12+); the node name in Kubernetes follows it.
apiVersion: v1alpha1
kind: HostnameConfig
# The generated base config carries `auto: stable`; Talos rejects it next to
# a static hostname, so switch it off explicitly.
auto: "off"
hostname: {{ .Node.Host }}
