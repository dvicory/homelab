## Context

The [isolation decision](../../../docs/architecture/decisions/0001-unprivileged-application-compute.md)
chose an unprivileged Incus container for the first deployment. It remains
selected. An operator may instead prepare a new VM. Neither a routine
activation nor a replacement switches guest type. The [delta spec](specs/compute-recovery/spec.md)
contains proposed guarantees; current specs remain authoritative.

Production inspection, secrets, deployment, and destruction require separate
authorization. Workload-specific manifests, routes, data, and runtime
acceptance belong to later cuts.

Nix/Den owns concrete configuration. Operational steps live in the downstream
operations runbook, not in this design.

## Ownership and lifecycle

- Host metadata stays in Den entities; aspects supply behavior through existing
  access, persistence, and secret-request conventions.
- NixOS preseed owns Incus projects, networks, profiles, and pools. Check for
  conflicts before first adoption: preseed can overwrite existing resources.
  The declared project carries an ownership marker. A project without it that
  differs from the declaration is refused; a project with it receives the
  declared project and profile state. Instance operations still require the
  applied envelope to match the declaration.
- `compute-guest` only inspects, creates, and explicitly replaces instances. It
  verifies effective configuration, retained prerequisites, identity, and image
  availability; it does not reconcile the envelope or know application
  details.
- Host activation, guest OS activation, and application release are separate.
  An unrelated host switch must not replace compute or require a guest build.
  NixOS deployment-frontend choice remains open.
- One host-side lock serializes guest mutation, identity staging, and operator
  maintenance. Acquire artifacts before destruction; distinguish absence from
  daemon/access errors; never delete the containing pool or retained paths.

## Mechanisms and trade-offs

- Run K3s with SQLite. The [network policy design](../network-policy-enforcement/design.md)
  covers networking and failure behavior for each guest type.
- In the container, use the standard overlayfs snapshotter. Native
  snapshot copying repeatedly exceeded containerd unpack deadlines in the
  x86 fixture. Keep filesystem compatibility and the unchanged isolation
  boundary covered by platform checks; this is not fleet policy.
- In the container, translate ownership to non-root host IDs. Check for
  collisions; do not recursively change existing data ownership.
- Keep the container unprivileged with explicit grants. Do not add broad
  syscall interception, host sockets, writable host-global trees, or disabled
  confinement to obtain startup. Cilium/BPF delegation and hardware access
  require compatibility evidence and remain outside this slice.
- Keep the guest OS and platform manifests as separate artifacts. Normal
  delivery follows the tracked Git ref through Argo; a later workload cut may
  add application images and manifests without changing the guest OS.
- Keep retained storage and disposable workload manifests under explicit,
  non-overlapping owners. Do not give a second controller the same objects.

## Storage, identity, and access

Retain host-managed state and guest identity outside guest root and cluster
state. Workload-specific retained data and access projections are declared by
the later workload cut; this platform boundary does not select an application
layout or media path.

The host attaches one persistent state root to the guest. Each workload's
retained directory lives beneath it and is created, with its declared owner
and mode, by cluster desired state rather than by the host. Adding or
removing a workload's retained state therefore changes neither the host nor
the Incus envelope. Every retained path is writable by the same guest, so a
per-workload attachment added no isolation; separation between workloads is
enforced inside the cluster. A read-only source needs its own attachment.

The safety goal applies to any guest holding retained data. **The current
container does not yet meet it.** Its directory check accepts a copied
marker and does not require approval when a claim is recreated. After
storage loss or claim deletion, keep writers stopped and verify the
source and intended owner manually. A disposable container test cannot
establish that a VM will enforce storage or network policy.

The VM mounts an exclusive ext4 data disk, independent of its operating
system. Before changing data, check the declared filesystem UUID and root
on the open mount. Check the actual workload mount against that filesystem
and the protected directory record.

For the VM, Git declares each retained volume and claim together. Argo
runs one short Job per pair. Each Job can read only its named claim. Grouping
Jobs couples failures and widens permissions. Dynamic directory creation
can replace missing state with an empty directory; it cannot establish
previous ownership. Keep unrelated disposable storage separate.

The VM renderer adds a read-only check before application containers start.
It checks the whole volume, directory receipt, protected history and live
binding. It does not run again on every container restart. A cached restart
may keep the original mount. It must not switch to a substitute. Stop writers
before any repair and recreate their Pods after verification.

Changing how a runtime Secret is delivered, such as moving decryption into
the cluster, must first give the new writer ownership of the same values and
only then retire the previous writer, so consumers never observe a missing
or emptied Secret.

Required host paths fail closed: validate actual source mounts, not directory
existence, and deny access without exposing a substitute directory. Reattach
must work without restarting the node when the declaration permits it. Probes
alone do not provide that storage guarantee.

Stage identity through existing agenix/rekey ownership, atomically under the
lifecycle lock. Derive the public key from the private key before trusting it.
Missing or mismatched keys block SSH, not trigger generation. Host management
stays independent; host and guest SSH trust are verified separately.

Keep the operator-private management tunnel authenticated and encrypted.
Public service exposure, route inventories, identity origins, and shared
TLS are separate decisions owned by later edge/workload cuts.

## Maintenance and recovery

Declared outages are acceptable. Shared compute does not imply shared workload
placement, portable storage, or a highly available control plane. More nodes
alone provide none of those properties; multi-node maintenance requires a
capacity, drain, and storage review.

Use standard commands, not an application manager, plugin framework, or
automatic rollback controller. Compute replacement is an explicit operation
that validates retained inputs before destruction and leaves application
release selection to the delivery owner.

On an intact disk, replacing a claim or cluster changes who may use it.
Stop writers, verify the old data and binding, then explicitly authorize
the new binding. A matching name is not authorization.

On a new disk, hold application reconciliation through allocation and
restore. Recover the application data, not old directory receipts. Check
expected records and current access before reopening the service. A disk
clone with the same UUID, or loss of both a directory and its history on
the right disk, cannot be diagnosed from the UUID. Keep the original
fenced and compare against independent recovery records. Preserve owns
backup evidence, not startup or an automatic restore.

## Verification and deployment gates

Platform checks cover evaluated compute configuration, guest artifact
boundaries, runtime identity delivery, Argo bootstrap, and lifecycle
preconditions. They do not establish target boot, physical storage behavior,
application behavior, or destructive replacement.

With separate authorization, inspect actual host mounts, capacity,
kernel/cgroups/confinement, ID and route collisions, existing Incus resources,
and independent management access. Stop for any required permission or
isolation expansion; configuration evaluation cannot settle these.

Deployment and destructive replacement require separate authorization. The
later workload cut owns application setup, representative service operations,
and target-runtime replacement evidence. Local evidence does not prove
recovery from physical-host loss.
