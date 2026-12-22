## Purpose

Protect selected workloads from undeclared callers and make failures and pending access changes visible.

## ADDED Requirements

### Requirement: Declared NetworkPolicies apply to every running Pod

The application-compute cluster SHALL enforce declared NetworkPolicies for selected Pods, including after guest restart, host reboot or guest replacement. Enforcement SHALL NOT depend on restarting application Pods after the cluster starts.

On a VM with integrated enforcement, an ordinary workload SHALL NOT receive unrestricted network access while waiting for enforcement. In the unprivileged container, a startup window is permitted until the enforcer is ready. That window SHALL end without operator action and the post-reboot check SHALL report readiness.

#### Scenario: The guest restarts and every Pod gets a new address

- **WHEN** the compute guest restarts and its Pods come back with new addresses
- **THEN** each policy-selected Pod is protected by its NetworkPolicies at its new address, and a Pod that is not a declared caller is refused

#### Scenario: A Pod starts after the cluster settled

- **WHEN** a Pod starts in a running cluster and immediately opens a connection
- **THEN** that first connection is admitted or refused according to the declared policies, without any other Pod being restarted

#### Scenario: A VM starts before application delivery is available

- **WHEN** a new or restarted VM has not established enforcement
- **THEN** ordinary workloads cannot use an unprotected network, including workloads already assigned to the node

#### Scenario: The container restarts

- **WHEN** the container starts its workloads before the enforcer
- **THEN** the startup window ends without operator intervention and selected workloads are protected at their current addresses

### Requirement: An agent crash preserves existing denials

After enforcement is established, losing the agent SHALL NOT allow a previously denied connection. The agent SHALL recover without operator action. The container SHALL refuse all new policy-controlled connections during a crash. A VM with integrated enforcement MAY continue to apply the last enforced permissions to existing endpoints. It SHALL NOT give a new endpoint unrestricted access.

#### Scenario: The container enforcer crashes with rules installed

- **WHEN** the enforcer is killed
- **THEN** neither a declared caller nor an outsider can open a new connection until recovery

#### Scenario: The VM agent crashes

- **WHEN** the agent is unavailable and an existing outsider retries while another workload requests a network
- **THEN** the outsider remains denied and the new workload waits for protection or starts protected

### Requirement: Revocation is complete only after enforcement

Access removed during an outage SHALL be treated as pending until a fresh connection from the former caller is denied while the target remains reachable by an authorized caller. Neither acceptance of a policy update nor agent readiness alone SHALL count as evidence.

#### Scenario: An operator revokes access during an outage

- **WHEN** the agent recovers but an old permission is still effective
- **THEN** the operator cannot declare the revocation complete until the traffic check confirms both denial and continued service

### Requirement: The enforcer does not depend on what it enforces

The enforcer SHALL start and recover without traffic passing through its own enforcement. A VM with integrated enforcement SHALL establish networking before seeding application delivery. In the container, the delivery controller SHALL wait for the enforcer before delivering ordinary workloads; its own seed may start first.

#### Scenario: The enforcer restarts while it is failing closed

- **WHEN** the enforcer is restarted while new Pod connections are being refused
- **THEN** it reaches its API and becomes ready without passing its own enforcement, and enforcement resumes

### Requirement: A failure to enforce NetworkPolicy is visible

Operators SHALL receive an alert when the expected enforcer is absent or unavailable. The post-reboot check SHALL distinguish an unavailable agent from a working one. A running agent alone SHALL NOT establish that traffic obeys policy. Acceptance testing SHALL fail if an undeclared caller reaches a protected workload.

#### Scenario: The VM agent stops reporting

- **WHEN** the agent is unavailable or its expected workload disappears while monitoring is operating
- **THEN** the operator receives a warning that changes may not have taken effect even if applications remain reachable

#### Scenario: Enforcement is absent in acceptance testing

- **WHEN** the acceptance fixture runs without a working enforcer
- **THEN** a Pod that must be refused reaches its target and the acceptance check fails

#### Scenario: An operator checks enforcement after a reboot

- **WHEN** an operator follows the post-reboot runbook check after a host reboot, guest restart or guest replacement
- **THEN** the check shows whether the enforcer is ready and any failed firewall update since the guest started, and shows nothing amiss when enforcement is working

### Requirement: Enforcement capacity covers the node's Pod limit

Policy enforcement, and the node's other firewall updates, SHALL succeed with all declared NetworkPolicies and Services when the compute node runs as many Pods as its Pod limit admits, without depending on host-wide tuning beyond the kernel's defaults.

#### Scenario: The node is full

- **WHEN** the compute node runs Pods up to its Pod limit, with every additional Pod selected by a declared NetworkPolicy and behind a declared Service, on a host with the kernel's default socket buffers
- **THEN** every firewall update succeeds and every policy-selected Pod is protected
