{
  config,
  lib,
  ...
}:
let
  cluster = config.den.clusters.prod-home;
  identityPhase = cluster.settings.kubernetes.services.identity.phase;
  seerrPhase = cluster.settings.kubernetes.services.seerr.phase;
  homarrPhase = cluster.settings.kubernetes.services.homarr.phase;
  requestsRouteNote = lib.optionalString (seerrPhase == "initial") ''
    The `requests` route is declared public but is omitted from Gateway and
    edge configuration while Seerr remains in the `initial` phase.

  '';
  compute = config.den.hosts.${cluster.hostSystem}.${cluster.hostName}.settings.virtualization.compute;
  computeInstance = compute.instance;
  inherit (compute) retainedPaths;
  enforcer = config.flake.clusterResources.prod-home.networkPolicyEnforcer;
  execGuest = "incus --project ${compute.project} exec ${computeInstance} --";
  kubectl = "k3s kubectl -n ${enforcer.namespace}";
  firewallCheck = lib.removeSuffix "\n" ''
    ${execGuest} \
      journalctl -u k3s -b --no-pager -o cat |
      grep -E 'Failed to execute iptables-restore|Failed to run iptables-restore|nftables sync failed|Message too long'
  '';
  verifyNetwork =
    if enforcer.k3sManaged then
      ''
        After a guest restart, replacement or `NetworkPolicyEnforcerUnavailable`
        alert, check on the host as root:

        ```sh
        ${execGuest} \
          ${kubectl} rollout status ds/${enforcer.name} --timeout=2m
        ${execGuest} \
          ${kubectl} wait --for='jsonpath={.status.numberReady}=1' ds/${enforcer.name} --timeout=2m
        ${execGuest} \
          ${kubectl} exec ds/${enforcer.name} -c cilium-agent -- cilium-dbg status --brief
        ${execGuest} \
          k3s kubectl -n argocd wait --for=condition=Ready pod/argocd-application-controller-0 --timeout=3m
        ${execGuest} \
          k3s kubectl -n argocd get applications apps identity \
          -o custom-columns=NAME:.metadata.name,REVISION:.status.sync.revision,SYNC:.status.sync.status,HEALTH:.status.health.status
        ${execGuest} \
          k3s kubectl -n identity get networkpolicy kanidm-private
        ${execGuest} \
          k3s kubectl -n identity get endpointslices -l kubernetes.io/service-name=kanidm \
          -o jsonpath='{range .items[*].endpoints[*]}{.addresses}{" ready="}{.conditions.ready}{"\n"}{end}'
        ${firewallCheck}
        ```

        Require one ready agent, a successful status check and an empty
        journal search. A match means a firewall update failed, even if the
        agent itself is healthy. Confirm both Argo applications are Synced
        and Healthy at the intended Git revision and the policy exists.
        Cilium cannot enforce a policy Argo has not delivered. After a
        restart, Argo can still show the previous boot's Healthy status
        before its controller or the backend has an IP. Check for a ready
        Kanidm endpoint before interpreting any connection failure.

        While the agent is down, new Pods can wait for networking and
        existing Pods can still use their previous permissions. If the agent
        is healthy but the alert persists, check kube-state-metrics.

        Before reopening ingress, verify ordinary management access and
        test fresh connections to the same listening Service. For example,
        the household Gateway must reach `kanidm.identity.svc:443`, but
        an unrelated media Pod must not. Match the refused flow to a policy
        drop; a DNS error or unreachable backend is not proof. If you revoked
        access, also test the former caller. A successful rollout does not
        prove the revocation took effect. Keep the affected workload isolated
        until both the allowed and denied checks pass.
      ''
    else
      ''
        `${enforcer.namespace}/${enforcer.name}` enforces NetworkPolicy.
        After a reboot, guest replacement or `NetworkPolicyEnforcerUnavailable`
        alert, check on the host as root:

        ```sh
        ${execGuest} \
          ${kubectl} rollout status daemonset/${enforcer.name} --timeout=2m
        ${firewallCheck}
        ```

        The first command must report the DaemonSet rolled out. The second
        must print nothing; a line means kube-proxy (in either its iptables or
        its nftables mode) or another component failed to update the guest's
        firewall. If the agent is ready but the alert persists, check kube-state-metrics.

        A Ready enforcer reports metrics, not packet enforcement. Verify
        both an allowed and a denied connection before opening ingress.
        On startup or a DaemonSet update, traffic may pass before rules are
        installed. A crash with rules still installed blocks **all** new Pod
        connections until the enforcer returns.

        To investigate a refusal, temporarily enable verdict logging:
        set `--log-verdicts` to `all` in
        `kubernetes.services.network-policy`; Argo reverts edits made only in
        the cluster.

        ### Remove kube-router's leftover rules

        When K3s stops running its embedded controller, its iptables rules and
        ipsets stay behind (k3s-io/k3s#7244) and keep applying stale
        decisions to whatever Pod now holds an old address. From the
        repository checkout on the host, as root:

        ```sh
        ${execGuest} \
          sh -s < modules/den/aspects/kubernetes/_kube-router-cleanup.sh
        ```

        It must end with `kube-router rules left: 0`. It is safe to repeat.
      '';
  runtimeSecrets = config.flake.clusterResources.prod-home.runtimeSecrets;
  routeRows = lib.mapAttrsToList (
    name: route:
    let
      url =
        hostname:
        "https://${hostname}${
          lib.optionalString (route.pathPrefix != "/") (lib.removeSuffix "/" route.pathPrefix)
        }";
      secondary =
        if builtins.length route.hostnames > 1 then
          url (builtins.elemAt route.hostnames 1)
        else
          "not declared";
    in
    "| `${name}` | `${route.exposure}` | `${url (builtins.head route.hostnames)}` | `${secondary}` | `${route.namespace}/${route.service}:${toString route.port}` | `${route.auth}` |"
  ) config.flake.clusterRoutes.prod-home.routes;
  stateRows = lib.mapAttrsToList (
    name: entry:
    let
      access = if entry.readOnly then "read-only" else "writable";
    in
    "| `${name}` | `${
      if compute.vmState == null then entry.path else compute.vmState.volume
    }` | `${entry.guestPath}` | `${toString entry.uid}:${toString entry.gid}` | `${entry.mode}` | ${access} |"
  ) retainedPaths;
  runbooks = lib.attrNames (
    lib.filterAttrs (name: type: type == "regular" && lib.hasSuffix ".md" name) (
      builtins.readDir ../../../../docs/operations
    )
  );
  secretRows = lib.mapAttrsToList (
    source: entry:
    "| `${entry.namespace}/${entry.name}` | `${source}` | `${entry.key}` | `${entry.format}` | `${entry.type}` |"
  ) runtimeSecrets;
in
{
  perSystem =
    { ... }:
    {
      files.file."docs/operations.md".text = ''
        <!-- provenance: generated from evaluated Den/Nix declarations by modules/den/aspects/kubernetes/operations.nix; keep the committed copy in sync. -->
        # Household operations

        ## Current stack

        - **Environment:** `${cluster.environment}`
        - **Cluster:** `prod-home`
        - **Host:** `${cluster.hostName}` (`${cluster.hostSystem}`)
        - **Compute guest:** `${computeInstance}`
        - **Ingress:** `${cluster.ingress.mode}` on NodePort `${toString cluster.ingress.nodePort}`
        - **Identity phase:** `${identityPhase}`
        - **Seerr publication phase:** `${seerrPhase}`
        - **Homarr publication phase:** `${homarrPhase}`

        ## Deploy configuration

        Argo tracks `${cluster.branch}` from `${cluster.repository}`.
        Publishing to that ref can change running services.

        ```sh
        nix run .#sync-prod-home-manifests
        jj file track generated/manifests/prod-home
        ```

        Commit the generated YAML. Before syncing, confirm that Argo will
        use the revision that passed [Required CI](../CI.md).

        A child Application's `ComparisonError` blocks later parent sync waves,
        even when its existing workloads are Healthy. Inspect the child's
        conditions and repair its source; normal reconciliation resumes when
        the error clears and the child is healthy. This can delay unrelated
        later-wave applications. It does not stop running workloads or pause
        independently syncing child Applications.

        Using `--test` with deploy-rs changes the running system and profile, not the
        boot selection. Before relying on automatic rollback, check that the
        previous generation has `deploy-rs-activate`. If not, wrap the exact
        current system first.

        ## Before a fleet upgrade

        - **Incus:** Allow 330 seconds for graceful shutdown. Back up the
          stopped instance manager's full state and every external storage
          pool. A NixOS profile rollback cannot undo a database migration.
          For the 7.7 transition below, stop before activation if another
          container or subordinate-ID owner needs the compute allocation.
        - **CrowdSec:** Stop the engine, setup, bouncer and registration
          units. Back up `/persist/crowdsec` and
          `/var/lib/crowdsec-firewall-bouncer-register` together. Never reset
          the data directory during migration: it holds decisions, API
          credentials and console settings. After reboot, verify bouncer
          registration and enforcement; its registration directory is ephemeral.
        - **K3s:** Replace the guest only from a revision that passed Required CI.
          After replacement, check node filesystem capacity and inodes. Do not
          grant the guest host ZFS access to fix missing statistics.

        To investigate an Incus or Tailscale advisory on x86-64 Linux, run
        `nix run path:.#stock-go-audit` and open the report directory it prints.
        Check `extract.json` before relying on symbol matches in
        `govulncheck-summary.json`. A module match alone does not show whether
        the affected function is present or reachable.

        ### Existing compute profile on Incus 7.7

        Build maintenance generations for both the current and upgraded host
        with `instanceConfig."boot.autostart" = "false"` in the compute declaration.
        Apply the current one first. Verify the profile, expanded guest config
        and `/etc/homelab/compute.json` all say `false`. A guest-only override
        fails inspection. Stop `${computeInstance}` and shut down Incus, including
        `incus-startup.service` and the socket. Check the pool bind mounts are
        gone before taking the cold backup. Activate the upgraded maintenance
        generation and confirm the guest remains stopped.

        The old profile sets the host interface name and maps guest root
        explicitly. Incus 7.7 rejects both. Native preseed cannot remove
        stale keys, so expect it to refuse the old profile. Under the compute
        lifecycle lock, compare the stopped guest's profile and project with
        `/etc/homelab/compute.json`. Stop on unrelated differences.
        Update the profile **in one edit**: remove `eth0.host_name` and
        replace `raw.idmap` with the declared group grant. Then remove
        `restricted.idmap.uid`, narrow `restricted.idmap.gid` and require
        isolated containers. Never allow low-level configuration.

        Release the lock, restart `incus-preseed.service` and compare
        `volatile.idmap.next` with the descriptor's UID and GID rows.
        Run `compute-guest inspect` before and after starting the guest manually.
        Verify retained ownership, media access and K3s readiness. Only then
        apply the normal generation and repeat inspection with autostart enabled.
        On mismatch, stop the guest and keep the hold. Do not chown retained data.

        ## Declared routes

        | Service | Exposure | Canonical URL | Secondary URL | Backend | Gateway sign-in |
        | --- | --- | --- | --- | --- | --- |
        ${lib.concatStringsSep "\n" routeRows}

        `app-managed` adds no Gateway sign-in. The app can still use OIDC or
        another sign-in method. `admin-gateway` requires Kanidm administrator
        sign-in in addition to any checks the app makes.

        Public edges publish only `public` routes. The `idm` canonical hostname
        remains the identity issuer across direct and secondary-edge access;
        failover changes DNS, not the issuer or certificate identity.

        ${requestsRouteNote}The household Gateway serves `home` only when Homarr is `ready`
        and identity is `normal`. Use the [Homarr runbook](operations/homarr.md)
        for onboarding and access checks. A `private` route stays off both public
        edges even when ready.

        For `direct` ingress, point each hostname at the host's LAN or Tailscale
        address. TCP 443 forwards to the guest's NodePort. For `trustedEdges`,
        point only public hostnames at the edge.

        **Do not forward the direct listener to the Internet.** It also
        serves private routes, even without public DNS records. If you switch
        to `trustedEdges`, arrange separate access to private routes first.

        ### Recover management access

        Incus UI/API (TCP 8443) requires Tailscale and permission under the
        tailnet policy. Before changing firewall rules, verify a second SSH
        session from the management LAN. If Tailscale or sign-in fails, SSH
        to the host over that LAN and run `incus --project ${compute.project} list`.

        Tailscale no longer opens every host service. For a missing listener,
        check the service's interface rule in `den.quirks.firewall` and the
        tailnet policy. Do not add the interface to `trustedInterfaces`.

        For edge failures, correlate the request ID and upstream status in
        the access log. nginx request errors can contain OAuth credentials
        and are discarded; older logs may still contain them.

        ## Retained state

        | Retained key | ${
          if compute.vmState == null then "Host path" else "Incus volume"
        } | Guest path | Guest UID:GID | Mode | Access |
        | --- | --- | --- | --- | --- | --- |
        ${lib.concatStringsSep "\n" stateRows}

        Retained state is not a backup. Stop writers before restoring a source.
        Recreate affected Pods only after verification so they mount the restored data.

        ${
          if compute.vmState == null then
            ''
              After storage loss or claim deletion, keep writers stopped until
              you verify the host mount and the application entitled to use the
              data. This container accepts a copied marker and does not require
              approval for a recreated claim. A successful Job proves neither.

              Verify the restored directories against the table before syncing.
              If a directory is missing or its ownership or mode differs, keep
              writers stopped. Do not create empty substitutes or change ownership
              recursively. Sync `retained-storage` at the intended revision and
              verify a new `retained-directories` Job succeeded. A previous
              Healthy status does not cover files restored outside Argo.
            ''
          else
            ''
              Check the filesystem visible at `/srv/state` against the declared
              UUID `${compute.vmState.filesystemUUID}`. If it differs, keep
              writers stopped and correct the attachment. Never copy a marker
              or change a disk's UUID to bypass a refusal.

              **Start with an empty cluster.** Fence the old writers. For a
              fresh disk, verify the backup and prepare the marker as described
              below before allocating anything. Run the host bootstrap once.
              On a VM it installs Argo and its projects, not the root Application.
              This does not pause a running cluster. With `KUBECONFIG` pointing
              at the replacement, check
              `kubectl get applications.argoproj.io,applicationsets.argoproj.io -A`.
              Stop if either list has entries.

              From a clean checkout of the reviewed recovery commit, apply only
              the network enforcer if Argo manages it, then `retained-storage`,
              then each required storage Application in sync-wave order. Check
              each source directory for writers before applying it. Set `name`
              to one reviewed Application at a time:

              ```sh
              set -eo pipefail
              REV=$(git rev-parse HEAD)
              export REV
              yq -e '.spec.source.targetRevision = strenv(REV)' \
                "generated/manifests/${cluster.name}/apps/Application-$name.yaml" |
                kubectl apply --server-side --field-manager=argocd-controller -f -
              ```

              Verify the network agent is ready before allocating storage.
              Check each sync revision and allocation Job. Do not apply `apps`
              or any writer during recovery.

              **Reattach an intact disk.** A recreated claim or a changed
              cluster CA needs approval, even if the names match. Keep all
              writers stopped. If the volume is still `Released` against
              the old claim UID, stop. Verify the retained path and old owner
              before clearing that reservation. Never delete the data.

              1. Verify the application data and check that the claim is `Bound`
                 to the intended volume. Record its `metadata.uid`. Compare the
                 directory's `.homelab-receipt.json` with the protected record
                 `/srv/state/.homelab-history/<directory>`. If they differ, stop
                 unless you are resuming an interrupted approval. In that case,
                 the record must match `.approving-<directory>` in the same
                 history directory, name the current `claimUID` and differ from
                 the old receipt only in `claimUID` or `caSha256` (or both).
                 If all three checks pass, repeat step 2 using the **old receipt
                 from the application directory**. Never edit the records.
              2. Create a one-time Pod in the allocation Job's namespace using
                 its **reviewed** `spec.template.spec`. Change the first argument
                 from `guard` to `approve`. Append the verified old receipt as
                 one JSON argument, then the current claim UID. Do not commit
                 the Pod or change the Job in Git.
              3. Require `Succeeded`, remove the Pod and sync the storage
                 Application again. Require a new successful allocation before
                 recreating the writers. Restarting a container in the same Pod
                 does not repeat its startup check.

              **Recover onto a fresh disk.** Keep application reconciliation
              and writers stopped. Verify the backup and the list of affected
              applications. Declare the new exclusive volume and its actual
              ext4 UUID in `vmState`. Use the matching guest bundle and manifests.
              After checking the mounted volume, create only the empty marker
              `/srv/state/${compute.stateMarker}` on that filesystem.

              Let the storage Applications allocate directories. Restore application
              data into them without replacing the directories or their new
              receipts. Do not import the old disk's history. Check ownership,
              database consistency and expected records before releasing writers.
              Check current access grants before reopening sign-in.

              **Release applications.** Require the intended claims to be Bound
              and the allocation Jobs to have succeeded. Verify any restored data
              first. Confirm `${cluster.branch}` still points at `REV`. Apply the
              matching bundle's root, not the host bootstrap a second time:

              ```sh
              kubectl apply --server-side --force-conflicts --field-manager=argocd-controller \
                -f ./bootstrap-bundle/manifests/root.yaml
              ```

              Check the child Applications and verify fresh writes before
              reopening access.

              **Return to the previous runtime.** Once the restored application
              has accepted writes, its old copy is stale. Stop writers again,
              transfer the latest consistent state and verify the new records
              on the destination. Do not start both copies.
            ''
        }

        ## Runtime-secret references

        Manage operator secrets with `agenix edit` and rekey under
        `.secrets/hosts/`; use `agenix generate` for generated secrets.
        Never put plaintext credentials or recovery output in Git, Nix
        outputs, images, documentation, or logs.

        For `single-line` inputs, enter one nonempty line. Your editor may
        add a final newline. Spaces are preserved. For `verbatim` inputs,
        every byte counts, including a final newline.

        Argo CD requires a bcrypt hash in `admin.password` and an RFC 3339
        timestamp in `admin.passwordMtime`. If staging rejects any input,
        the previous set of runtime Secrets stays in place.

        Track new encrypted sources with `jj file track` before running
        `agenix rekey`, so the Git-backed flake includes their conditional
        declarations. Track any new encrypted host rekeys too, then commit
        the sources and rekeys before following the deployment procedure.
        Do not commit plaintext or invent replacement values for unavailable secrets.

        | Kubernetes Secret | Source | Key | Input format | Type |
        | --- | --- | --- | --- | --- |
        ${lib.concatStringsSep "\n" secretRows}

        ## Certificates

        cert-manager issues TLS in the cluster: the `letsencrypt-prod`
        ClusterIssuer does Cloudflare DNS-01 (the `cloudflare-api-token` runtime
        Secret) and writes `gateway-tls` in `gateway` and `kanidm-tls` in
        `identity`.
        The token must cover each certificate zone, including the canonical
        identity zone; see [identity operations](operations/identity.md#canonical-name-and-certificate-renewal).
        Gateway reads that identity certificate through its name-scoped grant;
        application wildcard certificates remain separate.

        Check issuance inside the guest:

        ```sh
        kubectl get clusterissuer letsencrypt-prod
        kubectl get certificate -A
        ```

        For `READY=False`, inspect the Certificate's `status.conditions` and
        run `kubectl -n cert-manager describe challenge`. Avoid repeated
        issuance attempts: Let's Encrypt production rate limits can block
        recovery.

        ## Lifecycle and bootstrap

        Build both bundles from the same commit on the physical Linux Incus host:

        ```sh
        nix build .#nixosConfigurations.${computeInstance}.config.system.build.computeBundle --out-link guest-bundle
        nix build .#packages.x86_64-linux.household-bootstrap-bundle --out-link bootstrap-bundle
        ```

        The immutable guest bundle carries a `backend` type, `metadata.tar.xz`,
        `system`, and either `rootfs.tar.xz` (container) or `rootfs.qcow2` (VM).
        The lifecycle checks that type before importing or deleting an instance;
        neither a mismatched bundle nor a backend change in place is a migration.

        Keep the guest backend and its retained state together. Containers
        use the host paths above; VMs require an exclusive Incus volume and
        the ext4 UUID declared in `vmState`. The Incus agent delivers VM
        credentials into memory. A backend change requires a separate data
        handoff with the old guest stopped. Do not use `replace` to switch
        backends or assume a VM inherits the host media or GPU grants.

        Run guest lifecycle commands as root.

        Adopt and inspect an existing guest:

        ```sh
        compute-guest adopt
        compute-guest inspect
        ```

        If the instance is absent, create it:

        ```sh
        compute-guest create --bundle ./guest-bundle
        ```

        Retry `create` with the same bundle only if initialization stopped
        before first start. For a previously used, stopped guest, verify its
        mounts and start it through Incus instead.

        Neither host activation nor a restart updates the guest OS or K3s.
        Before deleting a guest, verify the recovery bundles independently.
        `inspect` checks the instance, not whether its recorded bundle can
        be imported. Bundles without a `backend` file are not accepted.

        Replace an existing guest (**destructive**):

        ```sh
        compute-guest replace --bundle ./guest-bundle --confirm ${computeInstance}
        ```

        ${
          if compute.vmState == null then
            "Container bootstrap starts application sync. Before recovering an existing service, [verify retained state](#retained-state). Once the guest is Running, bootstrap it as root:"
          else
            "As root, seed the running VM. This stops before application sync. Follow the storage recovery steps above before applying the root Application:"
        }

        ```sh
        ./bootstrap-bundle/bin/household-bootstrap-host /etc/homelab/compute.json --confirm ${computeInstance}
        ```

        ## Verify

        With `KUBECONFIG` selecting the guest's cluster:

        ```sh
        ./bootstrap-bundle/bin/household-bootstrap --status
        ./bootstrap-bundle/bin/household-bootstrap --check-ready
        ```

        `--check-ready` covers the node, Argo seed, and bootstrap Jobs.
        Also verify service routes, TLS, and native login.

        ### NetworkPolicy enforcement after a reboot

        ${lib.removeSuffix "\n" verifyNetwork}

        ## Failure and retry

        Fix the reported preflight prerequisite and start a new explicit
        operation. Retry only declared terminal failed hook Jobs:

        ```sh
        ./bootstrap-bundle/bin/household-bootstrap --retry-jobs
        ```

        Missing, active, unknown, or non-terminal Jobs are refused.

        ## Compute-loss recovery

        If the guest is gone, use `create`. Use `replace` only to discard an
        existing root. Verify the retained mounts and identity before seeding
        Argo with the matching bootstrap bundle. Let Argo reconcile Git into
        the new cluster; never restore the old K3s datastore over it.

        ## Service runbooks

        ${lib.concatMapStringsSep "\n" (
          name: "- [`${lib.removeSuffix ".md" name}`](operations/${name})"
        ) runbooks}

      '';
    };
}
