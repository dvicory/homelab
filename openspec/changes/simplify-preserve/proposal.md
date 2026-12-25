## Why

Homelab can rebuild disposable compute around surviving storage. If that storage disappears, we need to know what we can recover, how old each surviving copy is, and whether we have actually restored it. A failure in Preserve itself must not stop backups or prevent recovery.

## What Changes

- Make Preserve a Den policy compiler and a small operator tool. Declare state once, derive its source from the system that owns it, and assign a policy per instance. Report unclassified retained data rather than silently ignoring it.
- Give each required copy an explicit target and backend. Reject incomplete or incompatible protection before emitting runnable jobs. Let the application and native backup tools own exports, snapshots, transfer, retry, pruning and retention.
- Let independently packaged backends provide fixed inspection and recovery commands through Nix without changing or rebuilding the operator tool.
- Show planned coverage, observed points, missed deadlines and the last successful rehearsal separately. Recover an exact point only into fresh, authorized scratch. Provide a tested recovery procedure that needs neither Preserve nor the source machine.
- Prove the design with three disposable cases: a replicated home dataset, a Kanidm export and a selected private directory in a repository. Exercise the generated configuration and native tools, including recovery after source loss.
- Leave household data in inventory only. This proposal does not activate backups, select a real receiver or cloud account, authorize private data access, replace live state, design key custody or promise failover.

## Capabilities

### New Capabilities

- `state-protection`: Account for durable state, compile explicit copy requirements, report independent evidence and rehearse safe recovery without making Preserve a runtime dependency of backups.

### Modified Capabilities

None. Storage ownership, application internals, secret delivery and compute replacement retain their current contracts.

## Impact

Affects Den dataset and retained-path contributions, native service configuration, operator commands and recovery guides, and focused Nix and disposable Linux checks. No new always-on service, catalog or runtime plugin discovery. This replaces the design direction of the unmerged `first-class-state-protection` proposal, not an installed API. Reuse its proven safety checks and recovery cases selectively; do not integrate both designs.
