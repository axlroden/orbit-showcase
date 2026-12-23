# talos/patches

topf merges these onto the config it generates from `../topf.yaml` and the
secrets bundle, in this order, lexically within each directory, later wins:

| Directory | Applies to |
|---|---|
| `all/` | every node |
| `control-plane/` | nodes with `role: control-plane` (all three today, so nothing lives here yet) |
| `node/<host>/` | that host only (today only the firewall ports that only `node-4` serves) |

`*.yaml` is a strategic merge patch. `*.yaml.tpl` is the same after Go
templating with `.Node.Host`, `.Node.IP`, `.Nodes`, `.Data.<key>` from
`topf.yaml`. JSON 6902 patches are not supported.

The ingress firewall is `all/10-ingress-firewall.yaml`, plus
`node/node-4/` for the two public hostPorts pinned there. Everything here
is rendered by topf, so a merged rule change is armed by the next routine `topf
apply`: take it to the nodes first, one at a time, with the drill in `../README.md`.

Before the first `topf apply` on a cluster that was configured by hand (this
one was): run `topf apply --dry-run` and read the diff against every node.
Anything the live config has that these patches do not is either a field
that belongs in a patch here or drift to be dropped on purpose, and the diff
is where that decision gets made.
