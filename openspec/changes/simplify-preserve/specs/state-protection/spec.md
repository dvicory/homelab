## Purpose

Define how Homelab accounts for durable state and demonstrates that a chosen version can be recovered, even after loss of the source and Preserve itself.

## ADDED Requirements

### Requirement: State identity survives a move

Each instance's state SHALL have a stable identity independent of source, host, deployment, software version, policy and backend. Its source SHALL come from the declaration that owns the data. Multiple ways to access that source SHALL NOT create additional live sources or independent copies.

#### Scenario: An application moves
- **WHEN** its host path and guest mount change together
- **THEN** the plan follows the new source without a second path edit and older points remain identifiable under the same state identity

#### Scenario: Two instances use one application
- **WHEN** a test instance uses the same application as production
- **THEN** each instance retains its own state identity and policy even if one began with data from the other

### Requirement: Unprotected data stays visible

The inventory SHALL account for every declared retained application boundary and every explicitly registered host source. Each SHALL show its policy, an explicit decision to treat it as disposable, or an unresolved gap. A parent filesystem copy SHALL NOT silently settle a child's recovery requirements. Inventory-only declarations SHALL NOT authorize data operations.

#### Scenario: A new retained path appears
- **WHEN** a workload declares retained data with no recovery decision beneath a planned host snapshot
- **THEN** the plan names the uncovered boundary and neither schedules a backup nor calls it disposable

### Requirement: Enabled policies fail closed

Before emitting runnable configuration, every enabled non-disposable state SHALL resolve to one authoritative source and at least one named copy. Each copy SHALL specify one target and one compatible backend. Conflicting policies, missing references, incomplete scope, unsafe destination changes and unsupported guarantees SHALL prevent enablement with state and affected copy identified. Disposable state SHALL have no required copies.

#### Scenario: A policy accidentally loses its last copy
- **WHEN** an enabled policy has no copies and does not explicitly permit disposal
- **THEN** configuration fails rather than emitting an apparently valid empty job set

#### Scenario: A source includes a required mounted child
- **WHEN** the selected operation skips that child, excludes required data or cannot enforce the requested subset
- **THEN** the copy is unresolved and enabling it fails rather than broadening or narrowing the source silently

### Requirement: Native backups and recovery survive loss of Preserve

Once configured, scheduled backups, maintenance and retention SHALL NOT require a running Preserve process or its local records. A retained copy SHALL be discoverable and recoverable using documented native tools, surviving configuration and separately available credentials, without the source machine, its compute environment or Preserve.

#### Scenario: The operator tool is unavailable
- **WHEN** Preserve is absent through a scheduled backup and the source is subsequently lost
- **THEN** an operator can identify the state and restore an exact older point from the surviving target using the native procedure alone

### Requirement: Operators can add a backend independently

An independently packaged backend SHALL be usable without rebuilding the operator tool. Only trusted configuration SHALL select operations. Missing or incompatible operations SHALL fail explicitly, never dispatch commands selected by recovery data or silently weaken verification.

#### Scenario: A new backend supplies point discovery
- **WHEN** configuration selects its packaged operation for a copy
- **THEN** the unchanged operator tool lists that copy's points and refuses unsupported operations

### Requirement: Copies reflect their actual failure domains and authority

Each required copy SHALL remain separately accountable. Copies sharing a failure domain SHALL NOT count as independent against its loss. An off-site copy SHALL NOT be presented as safe against source compromise unless the target enforces independent retention and the source cannot erase, replace or administer retained history. Backup, recovery and verification SHALL NOT implicitly grant target administration.

#### Scenario: Two copies share one site
- **WHEN** two different backends store copies in the same site
- **THEN** both obligations remain visible but neither is credited as surviving loss of that site

#### Scenario: The sender can delete history
- **WHEN** the sender can cause retained points to be pruned or overwritten on the receiver
- **THEN** that copy cannot satisfy a policy requiring survival of source compromise

### Requirement: A point describes what was actually captured

Points SHALL identify state, copy, target, backend, immutable native identity, scope, consistency and fidelity. Capture time SHALL be distinguished from target completion time. Unknown evidence SHALL remain unknown. A shared capture claim SHALL require proof that each copy consumed the same stable view. Unsupported or incomplete points SHALL NOT be offered as satisfying the requested recovery.

#### Scenario: Data changes between copies
- **WHEN** a second consumer needs the same capture after live data changes
- **THEN** it reads the original stable view or reports that the shared copy failed; it never substitutes a fresh live read

#### Scenario: A filesystem contains a live database
- **WHEN** a storage snapshot includes database files without application-level evidence
- **THEN** it reports filesystem scope only, not a valid application export or a recovered service

### Requirement: Reports distinguish missing evidence from success

Reports SHALL distinguish intent, observation, complete points, freshness, content verification and application rehearsal for each copy. A failed, stale or unavailable copy SHALL remain visible alongside usable copies. An unavailable catalog SHALL NOT appear as an observed empty catalog. Freshness SHALL use the age of the captured data, not the most recent job or transfer time.

#### Scenario: The source pool disappears
- **WHEN** local discovery fails but the receiver has valid points
- **THEN** the report marks local discovery unavailable, still lists the receiver's points and permits recovery from a compatible receiver point

#### Scenario: An old export is copied today
- **WHEN** a transfer succeeds but its export predates the allowed recovery window
- **THEN** the copy is stale even if the transfer and repository integrity check succeeded

### Requirement: Restore is explicit and confined to scratch

Routine activation SHALL NOT restore data. Restore SHALL require an explicitly selected point and a fresh authorized destination. It SHALL reject ambiguity, incompatible data, traversal, existing outputs and overlap with live or retained data, including data no longer enabled for backup. The restoring tool SHALL recheck authority and native destination safety immediately before writing. Neither a receipt nor recovered metadata SHALL grant authority, select an executable or permit active replacement.

#### Scenario: Conditions change after preflight
- **WHEN** the destination appears, aliases protected data or loses authorization before execution
- **THEN** restore refuses without changing existing data or choosing another destination

#### Scenario: A scratch rehearsal is repeated
- **WHEN** an operator requests the same historical point twice
- **THEN** both restores use that exact point in separate new destinations and leave source and retained history unchanged

### Requirement: Recovery evidence is scoped and independently checked

Verification SHALL check the restored result against the selected point and current authorization. Rehearsal SHALL test the promised recovery outcome independently of backup success. Evidence SHALL identify the tested scope and relevant versions. Incompatible changes or overdue rehearsals SHALL remain visible. Credentials and private contents SHALL stay out of generated configuration, ordinary diagnostics and public evidence. Scratch and validation SHALL be isolated from production data and authority.

#### Scenario: The recovered service is wrong
- **WHEN** files extract successfully but expected application data is absent in the recovered instance
- **THEN** the rehearsal fails and the extraction or native check is not counted as a successful application recovery

#### Scenario: A receipt outlives its authorization
- **WHEN** a receipt refers to changed scratch contents or a destination that is no longer authorized
- **THEN** verification cannot report success based on the earlier restore
