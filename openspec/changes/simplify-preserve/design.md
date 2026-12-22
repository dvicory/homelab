## Context

See `proposal.md` for the problem and `specs/state-protection/spec.md` for the proposed guarantees. Current `storage-foundations` covers recovery when durable storage survives. `management-boundaries` leaves application internals with the application. `jellyfin-lifecycle` assigns recovery policy to Preserve without transferring first-start or configuration ownership. None establishes that backups exist.

The unmerged PR #68 demonstrates real two-pool recovery. It also constructs the VM plan by hand, repeats the dataset in backend configuration, reports a missing pool as an empty list and copies capture time into completion time. Its separate Python fixture writes constant contents. Reuse the independent assertions, not these assumptions.

## Goals / Non-Goals

**Goals:** One declaration follows the data. One plan explains what is missing. Native tools keep working if the operator tool disappears. An operator can demonstrate recovery from the other end, including the application where promised.

**Non-goals:** A universal backup format, plugin manager, persistent Preserve catalog, scheduler, policy search engine, migration framework or active replacement. No real host or receiver changes. The examples below are disposable tests, not household policy.

## Decisions

### 1. Keep the vocabulary small

| Term | Decision it expresses |
| --- | --- |
| State | What must survive? Give each instance a durable name. |
| Source | Where does the authoritative data come from now? |
| Policy | What must be recoverable, how recently, and how often must we prove it? |
| Copy | Which named obligation must be met? A requirement is not evidence. |
| Target | Where is that copy kept, and what failures does it share? |
| Backend | Which native tool owns the job and retained data? |
| Point | Which immutable version can we restore from that copy? |

Keep only state, policy and target as independently named Den records. A reusable application provides source and recovery requirements, not another global registry. Name copies inside the policy. Put the backend and its shared settings on the target. Two backends at one site use distinct target names with the same failure domain. Use the existing gen identity and reference facilities; do not mint IDs from paths, packages or deployment names. Use ordinary module validation, not a provider search or a runtime claim graph.

A worked example, not Nix syntax: `household/home` uses the host's home dataset and a policy with `local` and `offsite` copies. A single native replication job can satisfy both. `identity/kanidm` requires a supported export; its retained volume tells us where the service stores data, not how to back it up. A private directory uses an explicitly selected relative subtree and repository. Privacy never implies permission to upload a parent dataset. Assignment is per instance; an explicit choice overrides a weak application suggestion. Conflicting peers fail. No default disposal or automatic union of policies.

### 2. Compile once, at the owner of the source

Use the root dataset map in `modules/den/aspects/disk/zfs/pool.nix` for both provisioning and inventory. Reuse `clusterResources.*.retainedPaths` from `modules/den/policies/clusters.nix` and its host mapping in `modules/den/hosts/hvn-hyp1/default.nix`. Join by typed declaration, not path strings, PVC names or runtime inspection. Attach recovery facts beside the application declaration. Do not add fields to the storage descriptor passed to compute merely to transport policy. Continue using the existing persistence collector for reboot persistence, not as a list of things to copy.

Compare retained boundaries against explicit decisions. Unassigned entries appear as gaps; an aggregate such as `kubernetes-volumes` is not evidence about every child. Inventory-only is a rollout state, never a policy. Enablement checks the entire selected scope, including newly discovered gaps within it, before emitting any job. An enabled policy has nonempty named copies or explicitly declares disposal, never both. Force validation at the output boundary even when a caller asks for just one job. Detect duplicate writers and overlapping sources; require an explicit scope relationship rather than deduplicating by pathname. Resolve paths, dataset children, mount boundaries, exclusions, user mappings and consistency against what the backend can actually preserve. Refuse a narrower or broader effective source.

Produce a redacted inventory and ordinary backend configurations from those same values. No second editable execution manifest. Configuration records requirements; probes report facts. In particular a requested interval is not a maximum acceptable age, and retention is neither. Reject policies the native configuration cannot express. No fleet selector language or generalized per-copy override registry.

### 3. Prove three different recovery paths

| Case | Backup path | Independent proof |
| --- | --- | --- |
| Synthetic home | Native ZFS snapshots and zrepl replication to another pool. Prefer receiver-initiated replication with receiver-controlled retention. | Restore the older of two points after losing the source. Check bytes, ownership, modes, links, ACLs, xattrs, sparse files and nested-dataset scope. |
| Selected private directory | NixOS Restic job into an isolated encrypted repository. Feed a read-only stable view of just the selected tree when a shared capture is required. | Change live bytes before the second reader runs. Recover the original bytes, relative layout and required metadata; a sibling sentinel must never enter the repository. |
| Kanidm | Supported same-version native export, then retain the completed export with Restic. | Restore an older export into an empty isolated instance; query a known synthetic account and group membership, and prove a later change is absent. No provisioning job may recreate the expected result. |

Start with the repository case to exercise the complete path cheaply, then ZFS and a shared-view test, then Kanidm. Use the pinned native modules, packages and server image. Check their actual snapshot selection, export, retention and restore semantics before advertising support. An unsupported combination is a plan error, not a reason to implement a second backup engine.

For shared copies, one native snapshot owner holds the exact snapshot for the reader's lifetime. Bind the reader to the immutable identity and a scoped read-only view, not a live directory or a second lookup of “latest”. Use a backend-supported hook or a fixed native service dependency; if the view cannot be held safely, reject the shared requirement. Record the native snapshot GUID with the repository point. Independent jobs otherwise have independent capture times. Do not make arbitrary backends participate in a common transaction.

For Kanidm, reuse `retainedPaths.identity-kanidm` and the pinned version in `modules/den/aspects/kubernetes/services/identity.nix`. Reuse the isolated identity test's read-only API checks where applicable, not its cluster provisioning lifecycle. Only a successfully finished export is eligible. Bind its time and producer version to the retained point. A failed export must not cause an old file to be presented as new. This preserves the non-operational identity handoff in the separate service-exposure proposal without changing its artifacts.

### 4. Keep Preserve out of the backup path

Generate fixed native services and timers. Native tools own transfer, retry, locking, schedules, retention and pruning. Configure exactly one writer for each operation. Use separate source-read, target-write, recovery-read and maintenance authority. Retention decisions belong to the receiver for independent history; a sender with remote prune authority fails that requirement. Receiver initiation alone proves nothing about deletion rights. Test the actual rights and failure modes in isolation. Never infer site independence from two pools in a VM.

Keep one small Rust `preserve` command. Nix binds a fixed executable per supported operation to each copy. A backend can come from another flake. Versioned JSON on standard input names the operation and copy and, when applicable, the exact point, scratch child and receipt. Standard output is one versioned result; fail closed on incompatible versions, malformed results, nonzero exits or timeouts. Bound input, output and execution, clean up descendants and keep diagnostics private. No discovery, negotiation, generic workflow or backend switch. Do not put Preserve, its CLI, its local files or an interactive login in a scheduled job's dependency chain.

| Command | Contract |
| --- | --- |
| `plan` | Offline inventory, effective sources, copy requirements, omissions and reasons. No backend or secret access. |
| `status` | Per-copy observations, age, limits, errors and last relevant rehearsal. Show inventory-only, disposable and unresolved states explicitly. |
| `points` | Full native identities by state, copy, target and backend, with times, scope and compatibility. Keep valid results when another catalog fails. |
| `backup` | Explicitly request one configured native job. Explain which copies it serves. A request accepted by a service is not a completed copy. |
| `restore` | Preflight by default. Explicit execution names an exact point, a new scratch child and a fresh receipt. |
| `verify` | Reauthorize the receipt, check the recovered result and report precisely what was checked. |
| `rehearse` | Run the same restore and independent checks in an authorized disposable environment. Never start recovered services against production. |

Human and JSON reports agree. An unavailable, invalid or failed required observation returns nonzero after printing usable results. An observed empty catalog is a successful listing, not an up-to-date copy. `status` also fails unmet enabled obligations. Planned gaps remain visible in `plan`; no data command accepts an inventory-only state. Use native catalogs and durable state labels or independently retained mappings, not ephemeral store paths. Keep old mappings readable across placement or backend changes; removing a job must not remove the location or safety boundary of surviving history.

Compute data age from capture or export time. Record target completion only when evidenced; otherwise show unknown. A future or missing capture time cannot establish freshness. Record rehearsal scope, point, time, backend and relevant application version separately from native checks. Missing records mean unproven. A version change makes prior application evidence historical until a matching rehearsal passes. Keep the last successful result and any newer failure visible. A synthetic proof is never a household rehearsal.

### 5. Treat restore as the dangerous operation

Resolve a full immutable ID within the selected copy. Reject incomplete, ambiguous or incompatible points. Reserve a new private receipt in an operator-owned directory outside protected data before mutation. Resolve current permissions and compare canonical paths and native identities against all live sources, retained targets and known aliases, including disabled ones. Unknown relevant boundaries block writes, not inspection. Recheck just before exclusive creation and before verification. Require a new isolated scratch child; refuse traversal, links, existing outputs, unsafe mounts or shares, root restore, rollback, force and live replacement. Use native tools only where they can enforce the boundary. A failed operation leaves identifiable incomplete output, never an excuse for broad cleanup.

Never execute commands from a point or receipt. Give the validator only the recovered output, synthetic credentials and isolated networking where needed. Keep runtime secret references in the existing secret flow; exclude private bytes, credentials and raw backend logs from the store, reports and CI artifacts. Rehearse with synthetic data only. Verify bytes or application behavior independently; a successful receive, repository check or unmodified snapshot alone is not application recovery.

Maintain a short native recovery procedure per supported path: locate independent configuration, compatible tools and separately held keys; identify the target and point; recover into isolated scratch; check the result. Exercise it without Preserve, without the source and without a coordinator cache. Do not rely on the failed identity service to obtain its own recovery materials.

## Risks / Trade-offs

- Wrapper output can drift from the common contract → exercise an independent implementation against the unchanged packaged CLI and require real native recovery for every supported backend.
- Whole-dataset replication can include unrelated secrets → show the effective boundary, require explicit approval, and use a selected repository subtree where narrowing matters.
- Unavailable targets and stale exports can look healthy → test empty, missing, stale, interrupted and partially successful operations separately. Keep valid historical points available.
- The service may work while its recovery instructions rot → exercise native-only recovery and repeat application rehearsals on version changes and policy deadlines.

## Migration Plan

Build on current main, not by rebasing the old implementation. Carry forward stable household names, the single dataset map, applicable safety regressions and independent VM checks. Do not port the public registries, protocol, hand-written execution plans, reference replication engine, unrelated CI changes or old completion claims. There is no deployed Preserve API to migrate. Keep PR #68 available until the replacement is reviewed; do not merge both.

Deliver the inventory first, then each disposable proof with only the commands it needs. Keep production jobs absent. Rollback at this stage removes the proposed configuration and tools without touching storage. Never erase retained points, credentials or native recovery instructions when retiring a job.

Production rollout is a separate operator decision. Start with one approved low-risk source and one target. Record scope, consistency, accepted loss window, schedule, retention, capacity, encryption, independent access and rehearsal cadence. Demonstrate recovery and deletion isolation before claiming protection or expanding. Household data, colo, cloud, cold media, key custody, live restore and emergency access require their own decisions; this plan grants none of them.
