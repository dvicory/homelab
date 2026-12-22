## 1. Account for state without touching data

- [x] 1.1 Add Den records for state, policy and target with named copies inside policies. Evaluate a production and test instance; move a source and change the package, policy and backend without changing state identity or merging instances.
- [x] 1.2 Derive home and persist from the provisioning dataset map and compare the application inventory with retained-path declarations. Check that a new unclassified path appears as a gap, a guest mount is not another source, and neither separate media nor a child dataset gains implied coverage.
- [x] 1.3 Validate the selected scope before emitting even one job. Exercise missing and duplicate sources, conflicting assignments, zero copies, disposal with copies, missing targets, overlapping writers, unsafe narrowing and unsupported consistency. Force just one output leaf as well as the full result; require state and copy context for failures.
- [x] 1.4 Package `preserve plan` using the generated inventory. Compare text and JSON for classified, unresolved and disposable examples. Evaluate the real inventory with no production jobs, timers, credentials, backend probes or activation-time restore.
- [x] 1.5 Bind fixed packaged operations through Nix. Exercise an independent executable against the unchanged Rust CLI and reject incompatible versions, unconfigured operations and invalid results without runtime discovery.

## 2. Recover a selected directory with Restic

- [ ] 2.1 Generate one native NixOS Restic job from a disposable Den declaration. Exercise its timer without Preserve installed; inspect the repository to prove only the selected subtree was captured. Move the declared source and verify new content follows it while older points remain identifiable.
- [ ] 2.2 Implement `backup`, `points` and `status` for that job using the native service and catalog. Exercise an accepted but failed job, an empty repository, unavailable credentials, stale and future captures, delayed completion and mixed copy results. Verify truthful output and exit codes, retaining valid sibling results.
- [ ] 2.3 Implement exact-point `restore` preflight and explicit execution with a private receipt. Test wrong target, ambiguous and incomplete points, changed authorization, unavailable boundaries, path traversal, symlink and mount aliases, occupied receipts and an output created after preflight. Verify no live or retained data changes on refusal.
- [ ] 2.4 Add `verify` and `rehearse` on the same restore path. Recover the older of two versions twice to fresh scratch, compare contents and required metadata independently, then reject altered output, redirected receipts and newly protected destinations. Check incomplete writes are not valid receipts.
- [ ] 2.5 Remove access to the source, Preserve and local cache. Follow the repository recovery guide from a clean environment using only surviving configuration, native tools and a separately supplied test key; recover the older bytes and confirm the excluded sibling is absent.

## 3. Prove snapshot replication and shared capture

- [ ] 3.1 Generate zrepl settings from a synthetic home declaration using the pinned native module. Validate the effective dataset filter, source and receiver roles, schedule and retention; incompatible source or subset requirements must fail before job creation. Do not hand-build a second VM plan.
- [ ] 3.2 Run the generated jobs on disposable source and receiver pools without the CLI. Correlate two versions by native identity, show local and receiver results separately, and prove that a second copy in one site does not count as a second site.
- [ ] 3.3 Interrupt replication before completion. Check the successful local point and earlier receiver history survive, partial data is not offered for recovery, and the backend can resume or refuse safely. Test source credentials cannot administer or delete receiver history before crediting deletion isolation.
- [ ] 3.4 Extend the operator commands to ZFS. Remove the source pool, require a visible unavailable local catalog and usable receiver points, and restore the exact older point via both Preserve and documented native-only procedures. Independently check bytes, modes, IDs, links, ACLs, xattrs, sparse files, excluded child dataset, divergence detection and unchanged retained history. Reject unsafe native mount/share settings and dataset aliases.
- [ ] 3.5 Give Restic a scoped read-only view of the same held snapshot used for replication. Change the live tree before Restic reads it. Compare the recorded GUID and restored old bytes on both targets, then withdraw the view and verify refusal rather than live fallback. Check cancellation releases only resources owned by that operation.

## 4. Prove application recovery with Kanidm

- [ ] 4.1 Bind a synthetic identity instance to the existing retained-state declaration and pinned Kanidm version. Use its supported native export and the Restic path from section 2. Demonstrate that a raw database copy, incomplete export and failed export with a prior file cannot satisfy the new application backup.
- [ ] 4.2 Create two versions of synthetic account and group data. With the original service and storage absent, restore the older export to a fresh isolated same-version instance without provisioning. Query the account and membership independently and verify the newer change is absent. Repeat using only the native guide and independent test credentials.
- [ ] 4.3 Record rehearsal scope, point, time, version and outcome separately from repository checks. Exercise incorrect recovered membership, missing evidence, a newer failed rehearsal, an overdue rehearsal and an incompatible version change. Confirm none reports current application recovery success.

## 5. Establish the release boundary

- [ ] 5.1 Exercise packaged command failure paths with synthetic sensitive inputs. Verify fixed operation selection, bounded output and timeout, descendant cleanup, no execution from retained metadata, no secret or content disclosure, and no validator access to live data or target administration.
- [ ] 5.2 Register fast evaluation and CLI checks separately from disposable native recovery checks using existing CI discovery. Run each focused check on a supported platform, with ZFS independent of cluster boot. Record actual outcomes and cleanup; an evaluation alone cannot pass a recovery rehearsal.
- [ ] 5.3 Publish the tested native procedures and explain report meanings, effective scope, independent recovery dependencies, rollback and unsupported cases. Verify the current household plan still shows its gaps and no automatic rollout. Compare the replacement with PR #68's applicable recovery and refusal cases; keep production activation and PR disposition outside this change.
