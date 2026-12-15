# talos/patches

topf merges these onto the config it generates from `../topf.yaml` and the
secrets bundle, in this order, lexically within each directory, later wins:

| Directory | Applies to |
|---|---|
| `all/` | every node |
| `control-plane/` | nodes with `role: control-plane` (all three today, so nothing lives here yet) |
| `node/<host>/` | that host only (per-node overrides; none today, the nodes are identical apart from address) |

`*.yaml` is a strategic merge patch. `*.yaml.tpl` is the same after Go
templating with `.Node.Host`, `.Node.IP`, `.Nodes`, `.Data.<key>` from
`topf.yaml`. JSON 6902 patches are not supported.

The ingress firewall is committed under `node/` for all three
nodes. Everything here is rendered by topf, so a committed firewall file is
armed by the next routine `topf apply`. A new node gets it through the drill in
`../README.md` (local copy, `--mode try`, commit after it passes). Folding the
three copies into `all/` is a separate change: the copies differ in the
umb-only hostPorts and ksr's UDP 1814-1815.

Before the first `topf apply` on a cluster that was configured by hand (this
one was): run `topf apply --dry-run` and read the diff against every node.
Anything the live config has that these patches do not is either a field
that belongs in a patch here or drift to be dropped on purpose, and the diff
is where that decision gets made.
