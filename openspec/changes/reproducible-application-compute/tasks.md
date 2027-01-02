## 2. Host and guest configuration

- [x] 2.1 Add the Den compute entity and NixOS-owned Incus envelope using
  existing aspect, settings, persistence, and access-resolution conventions.
  Supply native preseed with Nix attrsets; instance operations only verify its
  resources. Declare isolated non-root host ID translation, resource limits,
  private networking, retained directories, and node-essential startup
  prerequisites. Application-only storage must not gate node boot. Verify
  exact evaluated option leaves, host-specific inclusion, safe expanded
  settings, and a conflict check before first preseed adoption.
- [x] 2.2 Add the standalone secret-free guest image and K3s configuration
  against the unchanged pinned nixpkgs: current user-namespace runtime
  settings, overlayfs snapshotter, bundled networking, and disabled unused
  ingress/dynamic storage components. Verify kubelet, kube-proxy, and
  containerd configuration parses under the pinned tools, the guest
  derivation evaluates without decryption, and the built artifact contains
  no runtime private key. Record builder limitations rather than claiming an
  unbuilt image passed.
- [x] 2.3 Integrate host-managed runtime guest identity using existing
  secretRequests/agenix-rekey conventions, atomic staging, translated
  ownership, read-only attachment, and separate pinned host/guest SSH trust.
  Support re-staging and explicit identity rotation under the lifecycle lock.
  Verify a matching staged identity starts the dependent path, while missing
  or mismatched keys block it without generating a replacement. Use disposable
  test keys locally; production generation and rekeying require authorization.

## 3. Downstream workload integration

The later workload cuts own application manifests, service-specific routes,
retained claim bindings, and application runtime acceptance. They must consume
this compute boundary without widening its isolation or lifecycle interface.

- [ ] 3.1 Add workload resources and independently pinned application artifacts
  without coupling their release to the guest operating-system generation.
- [ ] 3.2 Use stable Nix-delivered manifest names and one Argo reconciliation
  owner with retained-resource protection; do not introduce a second inventory
  or pruning controller.
- [ ] 3.3 Add operator-private workload access and any service-specific
  network policy without public listeners or broad trusted interfaces.

## 4. Lifecycle and recovery tooling

- [x] 4.1 Provide thin application-neutral inspection, creation, and
  acknowledged replacement operations over Incus. Preserve host serialization,
  structured absence handling, effective-envelope verification, declared
  retained-path and identity preflight, artifact acquisition before
  destruction, and bounded management readiness. Use standard NixOS commands
  and explicit SSH trust rather than a deployment frontend or workload
  framework.

## 5. Local integration and operator evidence

- [x] 5.1 Run focused local evaluation/build checks for the host, guest,
  platform images, and lifecycle packages. Verify unrelated fleet outputs still
  evaluate without changing the lockfile. Report evaluated derivations
  separately from built outputs.

## 6. Runtime acceptance and production gates

The platform revision does not claim target-runtime replacement acceptance.
Production inspection, credential provisioning, deployment, and destructive
operations remain separately authorized. A later workload cut must supply the
representative service operation and replacement evidence before claiming
application recovery.

- [ ] 6.1 Obtain permission for read-only host inspection, then check actual
  encryption/mounts, free space, kernel/cgroups, Incus resources,
  subordinate-ID collisions, route collisions, and independent management
  access. Record observed prerequisites; stop before any required storage-
  permission or isolation expansion rather than inventing a workaround.
- [ ] 6.2 Obtain permission for secret provisioning and host/guest deployment;
  check conflicts before first preseed adoption, create only approved
  resources, and verify effective unprivileged maps and management restrictions
  against routed and same-bridge peers. Prove node boot without application-
  only storage. Incompatible kernel, filesystem, or nesting support fails the
  gate; do not enable privileged fallback.
- [ ] 6.3 Execute a later cut's target-runtime replacement scenario on an
  appropriate Linux/KVM runner. Record artifact preparation, fixture-host
  startup, guest creation, registry pulls, and both reconciliations. Verify
  source loss and return without node restart or loss of unrelated workload
  and management access. Only successful target evidence closes that gate.
- [ ] 6.4 Before routine replacement begins, add an operator-invoked retirement
  flow for superseded compute bundle GC roots and matching Incus images.
  Require an explicit target, preserve a verified rollback point, refuse
  resources referenced by an instance, and check host capacity before deletion.
  Exercise retirement without affecting the active guest or retained data.

## 7. Persistent state root

- [x] 7.1 Attach one persistent state root to the guest instead of one Incus
  device per retained path; keep the project's disk allowlist independent of
  workloads. Verify the rendered envelope contains no workload paths.
- [x] 7.2 Create declared retained directories from cluster desired state,
  only when the persistent-side marker is present, never recursively, and
  report rather than repair a wrong owner or mode. Verify creation, a
  matching existing directory, a mismatched one, a symlink, and a missing
  marker.
- [x] 7.3 Mark the declared project as owned; refuse an unmarked differing
  project, apply the declaration to an owned one, and keep instance
  operations refusing an envelope that has not been applied. Verify each case.
- [ ] 7.4 Before claiming container support for retained data meets the
  storage contract, prove a copied marker cannot authorize a substitute
  and a recreated claim needs explicit approval. VM evidence and tests
  with disposable data do not satisfy this gate.

## 8. Disposable VM storage and recovery

- [x] 8.1 Exercise a missing mount, a copied marker on another filesystem,
  a subtree on the correct disk and a substituted history file. Require
  refusal before initialization and verify access after reattachment.
- [x] 8.2 Replace a claim. Reject its new binding until explicit approval,
  reject replay and verify the original records remain accessible.
- [x] 8.3 Replace a mounted source and restart a container in the same Pod.
  Verify writes reach only the original filesystem, a new consumer refuses
  the substitute and an unrelated Pod completes.
- [x] 8.4 Remove both the VM and data disk. Recover an older independent
  copy onto a fresh disk, verify application records and new writes, and
  prove the return path carries those writes. Keep this exercise separate
  from household backup custody, migration and production acceptance.
