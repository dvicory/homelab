# Preserve

**Household inventory only.** No household backup, recovery point or remote receiver is configured by this change. The working backup examples use disposable machines and synthetic data. Do not run their recovery commands against live storage.

## Find missing protection

```sh
inventory=$(nix build --no-link --print-out-paths .#preserve-inventory)
nix run .#preserve -- --inventory "$inventory" plan
nix run .#preserve -- --inventory "$inventory" --json status
```

State names the data. The source is where it lives now. A policy names each required copy, its target and maximum data age. A target identifies the backend and failure domain. A point is a particular retained version. Two copies in one failure domain do not survive loss of that domain.

`unresolved` means a decision or requirement is missing. `planned` is not enabled; `disposable` is an explicit choice. A guest mount isn't another copy. Home and persist cover individual datasets, not nested datasets, separate media, or application consistency. Review every unassigned retained path, including any volumes inside aggregate boundaries.

## Operating a configured copy

Only use an inventory generated from trusted Nix configuration: it selects executables. Never run an inventory found in a backup. The following examples use the disposable Restic check's names, not household jobs. Set `inv` to the generated fixture inventory and `id` to a full listed ID.

```sh
preserve --inventory "$inv" backup private/files repository
preserve --inventory "$inv" points private/files
preserve --inventory "$inv" restore private/files repository "$id" first
preserve --inventory "$inv" restore private/files repository "$id" first --execute
preserve --inventory "$inv" verify first
preserve --inventory "$inv" rehearse private/files repository "$id" second --execute
```

`backup` requests the configured job. It does not certify a copy. One ZFS capture can serve local, receiver and selected directory copies. Read `status` after dispatch. Empty means observed but no point; unavailable means the catalog couldn't be read. `points` can exit nonzero while still returning usable sibling copies. `status` also fails for unmet enabled obligations. Age measures the source snapshot or export, not when it arrived. Unknown timestamps and future captures do not prove freshness. An integrity check is not a rehearsal. Run a new rehearsal when the producer version changes, after a failure or when the policy deadline passes.

Rehearsing a historical selection does not prove a new selection. When replacing storage, use a new target name and rehearse a new capture. Restic repository IDs and ZFS dataset GUIDs distinguish replacement storage under the same path. An unavailable catalog can show prior evidence but cannot certify current protection. An interrupted rehearsal counts from its start; a later completed success supersedes it.

Restore without `--execute` checks the selection and local paths only. Use separate private scratch and receipt directories, outside all live sources and retained targets. Use a new child name each time. Native checks repeat on execution. Keep the receipt private. If interrupted, inspect both paths before retrying; a partial receipt grants no authority. Never roll back or force a receive, mount over active state or execute recovered programs. Cleanup only disposable outputs whose ownership you established. Disabling a job does not retire its data or authorize deletion.

Use Linux for native rehearsals. Preserve waits briefly for helpers to finish after a successful operation, then stops remaining helpers and fails the operation. On other platforms it can stop the original process group but cannot supervise helpers that start a separate session.

## Recover without Preserve

Keep the state-to-target mapping, native configuration, compatible binaries, recovery keys and this procedure available independently of the source and its identity service. Work offline on isolated recovery storage. Confirm the source is unavailable, no production credentials or networks are accessible and the destination is new. Choose by full identity, not `latest`. Compare against independently known contents and metadata. Rehearsing these examples proves neither off-site durability nor protection against a compromised sender.

### Selected directory (Restic)

Use the separately held recovery key and surviving repository. Inspect the snapshot's recorded path, which may predate a move. Only use complete snapshots with matching labels. In the fixture the first path is `/source/selected`.

```sh
restic --no-cache --no-lock -r /repository -p /run/recovery-key snapshots --json \
  --tag state=private/files,copy=repository,target=vault,consistency=live,complete
mkdir -m700 /scratch && \
  restic --no-cache --no-lock -r /repository -p /run/recovery-key \
    restore "$id:/source/selected" --target /scratch --verify
```

Check the selected files, layout, modes, ownership and symlink targets. Confirm no sibling data entered the repository. Repository access in this fixture is not append-only.

### Replicated dataset (ZFS)

On the surviving receiver, identify the exact snapshot by its GUID. Confirm that the scratch parent is a separate, private, unshared dataset, and that both the new path and dataset are absent. The example uses the test pools. Set `snapshot` to the selected full snapshot name, not a name read from a receipt.

```sh
zfs list -Hpd 1 -t snapshot -o name,guid,creation receiver/copies/source/home
set -o pipefail
zfs send "$snapshot" | zfs receive -u -o mountpoint=/restore/native \
  -o canmount=noauto -o sharenfs=off -o sharesmb=off -o exec=off \
  -o devices=off -o setuid=off -o acltype=posix -o xattr=sa -o atime=off \
  receiver/scratch/native && zfs mount receiver/scratch/native
```

Check the received GUID and mount properties before inspecting files. Compare the historical contents, IDs, modes, links, ACLs, xattrs and sparse allocation. Child datasets are not included. The second pool shares administrative authority with the first; the source can destroy retained history in this fixture. It does not qualify as deletion-isolated.

After a power loss, check `zfs holds -H "$snapshot"` for reader holds. Stop new captures first, identify the reader service and confirm its invocation is no longer running and its view is unmounted. Match the `reader-` suffix to the recorded systemd invocation ID for that snapshot. Only then release that exact hold with `zfs release "$tag" "$snapshot"`. If ownership is uncertain, leave it in place. Never release independent holds or replication bookmarks to unblock pruning.

### Kanidm export

List Restic snapshots in `/vault` with the independent recovery key and tags `state=identity/kanidm,copy=daily,target=vault,consistency=application,complete`. Match the `version` tag to the pinned server and select the export time, not the transfer time. Restore the full ID with the recorded copy-specific path `:/exports/identity/daily` into fresh scratch as above. Validate the entire gzip stream and JSON before using it. Never copy a running database as a substitute.

Mount only the selected export read-only at `/backup.json.gz` inside an isolated same-version server with an empty private data volume. Use the original test domain, fresh TLS and no outbound network. Run `kanidmd database restore /backup.json.gz -c /server.toml`, then start the server without provisioning. Authenticate using the separately held fixture credential. Confirm Alice's display name and exact readers membership and the absence of the later Bob account. Successful extraction alone proves none of that.

## Rehearse and roll back

Run `checks.x86_64-linux.preserve-restic`, `preserve-zrepl` and `preserve-kanidm` individually on disposable KVM builders. `preserve-inventory` and `preserve-operations` are fast checks. Production enablement needs a separate scope, retention, destination, deletion-authority and access review. Removing this inventory-only change requires no storage migration; never delete history, keys or native recovery procedures with a job.
