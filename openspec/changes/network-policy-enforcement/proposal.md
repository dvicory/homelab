## Why

K3s's embedded controller rewrote the whole firewall in one operation. In the unprivileged compute container, that operation outgrew the socket buffer. New Pods could run without the declared access restrictions and only the journal showed the failure. Some media services rely on those restrictions to accept requests only from the authenticated Gateway.

The container now uses a separate enforcer. A fresh VM can instead make enforcement part of setting up Pod networking, closing the gap before Argo starts. The two approaches behave differently when their agents crash.

## What Changes

- Keep the unprivileged container on Flannel, kube-network-policies and nftables kube-proxy. A crash with the queue rules installed blocks even permitted new connections. The container still has a startup window.
- Allow a fresh compute VM to use Cilium instead. Start networking before Argo. Do not give a new workload unrestricted connectivity while the agent is unavailable.
- Preserve existing denials during agent failure. The VM may continue to allow traffic under the last enforced rules. Alert on lost enforcement health and verify revocations with fresh traffic after recovery.
- Check both allowed and denied callers, guest restarts, enforcement loss and recovery on disposable guests.

## Capabilities

### New Capabilities

- `network-policy-enforcement`: Protect selected workloads through startup and recovery, preserve denials during an outage, expose enforcement failures and sustain the node's Pod limit.

### Modified Capabilities

None.

## Impact

- Guest networking, cluster bootstrap and Argo must agree on a single policy enforcer. Application authors continue to declare Kubernetes NetworkPolicies.
- Operators need to distinguish agent recovery from policy convergence. Monitoring and acceptance checks cover different parts of that decision.

Non-goals: changing the live cluster's networking in place, making the container privileged, tuning host-wide socket buffers or introducing a cluster-wide default policy.
