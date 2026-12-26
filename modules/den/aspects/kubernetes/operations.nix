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
    The `requests` route is declared public but is omitted from both Gateway
    entries while Seerr remains in the `initial` phase.

  '';
  computeInstance =
    config.den.hosts.${cluster.hostSystem}.${cluster.hostName}.settings.virtualization.compute.instance;
  retainedPaths =
    config.den.hosts.${cluster.hostSystem}.${cluster.hostName}.settings.virtualization.compute.retainedPaths;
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
    "| `${name}` | `${entry.path}` | `${entry.guestPath}` | `${toString entry.uid}:${toString entry.gid}` | `${entry.mode}` | ${access} |"
  ) retainedPaths;
  secretGroups = lib.groupBy (
    source:
    let
      entry = runtimeSecrets.${source};
    in
    "${entry.namespace}/${entry.name}"
  ) (builtins.attrNames runtimeSecrets);
  runbooks = lib.attrNames (
    lib.filterAttrs (name: type: type == "regular" && lib.hasSuffix ".md" name) (
      builtins.readDir ../../../../docs/operations
    )
  );
  secretRows = lib.mapAttrsToList (
    target: sources:
    let
      refs = map (source: "`${source}` → `${runtimeSecrets.${source}.key}`") sources;
      entry = runtimeSecrets.${builtins.head sources};
    in
    "| `${target}` | ${lib.concatStringsSep ", " refs} | `${entry.type}` |"
  ) secretGroups;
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
        - **Private Gateway:** NodePort `${toString cluster.ingress.nodePort}`
        - **Public Gateway:** ${
          if cluster.ingress.public == null then
            "not configured"
          else
            "NodePort `${toString cluster.ingress.public.nodePort}`"
        }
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

        The public Gateway serves only eligible `public` routes; the private
        Gateway serves all eligible routes. The `idm` canonical hostname remains
        the identity issuer across both paths; failover changes DNS, not the
        issuer or certificate identity.

        ${requestsRouteNote}The private Gateway serves `home` only when Homarr is `ready`
        and identity is `normal`. See the [Homarr runbook](operations/homarr.md)
        for onboarding and access checks.

        For private access, point each hostname at the host's LAN or approved
        private-network address. TCP 443 forwards to the private Gateway NodePort.
        A configured public relay passes TLS over its private link to the separate
        public receiver. Only that receiver accepts trusted transport metadata;
        application TLS and sign-in remain at the Gateway.
        **Never forward the private listener to the Internet.** It also serves
        private routes, even without public DNS records.

        Public transport uses the guest's Tailnet IPv4 address, the relay's
        Tailnet IPv4 and IPv6 addresses, and the receiver port in
        `cluster.ingress.public`. Obtain and retain each endpoint's own enrolled
        node identity before selecting its assigned addresses. Do not use the
        hypervisor's state or a guessed address. For temporary enrollment, use
        userspace networking, separate state and socket paths, and
        `--accept-dns=false`. Stop that daemon before the endpoint uses its state.
        The guest's state directory and files must use the host owner and group
        declared by `idmapBase` in `/etc/homelab/compute.json`.

        The compute guest selects `services.public-origin` when public transport
        is configured. Include `den.aspects.services.public-relay` on the edge
        host and enable its matching setting. Neither endpoint needs application
        TLS keys. The guest does not advertise subnets or accept Tailnet DNS,
        and its Tailnet interface admits only the declared public receiver.
        Guest source NAT is disabled so Pod admission sees the relay address;
        the hypervisor's existing private source NAT remains unchanged.

        Use separate enrollment keys that assign `tag:public-origin` and
        `tag:public-relay`. Encrypt the guest input at
        `.secrets/hosts/${computeInstance}/tailscale-auth-key.age` and the relay
        input at `.secrets/hosts/<relay>/public-tailscale-auth-key.age`, then
        use the existing agenix/rekey flow. Do not use the shared fleet key.
        Host staging delivers the guest key read-only at
        `/srv/secrets/tailscale-auth-key`, outside the Kubernetes Secret inventory.
        The guest's writable `/var/lib/tailscale` is retained separately on the
        hypervisor at `/var/lib/homelab/${computeInstance}/tailscale`; never run
        concurrent instances with the same node state. Relay node state is
        retained through its normal host persistence declarations.

        Before activation, verify the effective Tailnet grants, including broad
        overlapping grants: the relay may reach only this guest receiver, never
        private ingress, SSH, Kubernetes, Incus or other nodes. Local restrictions
        also deny relay IPv6/alternate paths and prevent guest-initiated traffic
        from borrowing the hypervisor's Tailnet identity. Management and private
        access remain independent of the public link.

        Stopping `nftables.service` leaves the approved kernel rules and table
        ownership record intact. Start and reload replace owned rules atomically;
        a failed reload keeps the previous rules. Deliberately removing protection
        requires explicit decommissioning, not a service stop.

        ### Recover management access

        Incus UI/API (TCP 8443) requires Tailscale and permission under the
        tailnet policy. Before changing firewall rules, verify a second SSH
        session from the management LAN. If Tailscale or sign-in fails, SSH
        to the host over that LAN and run `incus --project compute list`.

        Tailscale no longer opens every host service. For a missing listener,
        check the service's interface rule in `den.quirks.firewall` and the
        tailnet policy. Do not add the interface to `trustedInterfaces`.

        For edge failures, correlate the request ID and upstream in the
        Gateway access log. Older nginx error logs can contain OAuth credentials.

        ## Retained state

        | Retained key | Host path | Guest path | Guest UID:GID | Mode | Access |
        | --- | --- | --- | --- | --- | --- |
        ${lib.concatStringsSep "\n" stateRows}

        A retained path is not a backup. Incus propagates host mounts one way;
        after restoring a source, recreate affected pods to refresh child
        mounts.

        Wait for `retained-storage` to become Healthy before syncing stateful
        applications. Its `retained-directories` hook creates the declared
        directories and refuses, rather than creating substitute data, when the
        persistent state root is missing. The hook survives pruning and
        Application deletion.

        ## Runtime-secret references

        Manage operator secrets with `agenix edit` and rekey under
        `.secrets/hosts/`; use `agenix generate` for generated secrets.
        Never put plaintext credentials or recovery output in Git, Nix
        outputs, images, documentation, or logs.

        For a single-line credential that must not end in a newline, run this
        in Bash at the repository root, replacing `<source>` with its table
        entry. Input is hidden and kept out of command arguments; the temporary
        editor contains only commands, never the credential:

        ```sh
        (
          set +x
          umask 077
          editor=$(mktemp)
          trap 'rm -f "$editor"' EXIT
          cat >"$editor" <<'BASH'
        IFS= read -rsp 'Secret: ' value || exit 1
        printf '\n'
        printf '%s' "$value" > "$1"
        BASH
          EDITOR="bash $editor" agenix edit ".secrets/hosts/${computeInstance}/<source>.age"
        )
        ```

        Track new encrypted sources with `jj file track` before running
        `agenix rekey`, so the Git-backed flake includes their conditional
        declarations. Track any new encrypted host rekeys too, then commit
        the sources and rekeys before following the deployment procedure.
        Do not commit plaintext or invent replacement values for unavailable secrets.

        | Kubernetes Secret | Source -> key | Type |
        | --- | --- | --- |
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

        The guest entity selects `den.aspects.virtualization.incus-guest.provides.container`
        alongside its node-role aspect in `den.hosts.<system>.<instance>.aspect.includes`.
        Keep the container selected. The restricted Incus project rejects the
        guest root mapping needed for VM filesystem shares. A storage group
        grant cannot replace it. Host activation therefore rejects the VM.

        To evaluate the VM image separately, select
        `incus-guest.provides.virtual-machine` there instead; do not set the host's
        read-only `settings.virtualization.compute.backend` or override `boot.isContainer`.
        The hosting descriptor resolves its declared instance to that guest entity,
        so the same platform choice drives both the envelope and `computeBundle`.
        The VM uses NixOS's native Incus EFI image and agent,
        the same K3s/bootstrap/identity flow, and virtiofs for the host-owned
        shared filesystem. Its unsigned EFI image requires VM-only
        `security.secureboot=false`; no host firmware setting changes. Accelerator
        delivery is not qualified for this backend, so its grant must be absent.

        Before using a VM, verify that the selected Incus/virtiofsd build
        preserves shifted ownership, named/default POSIX ACLs, setgid and
        read-only identity/secret exports. Do not work around mapping failures
        by changing existing ownership, dropping ACLs or disabling confinement.
        Changing backend or filesystem cache policy requires a separately
        approved, fenced retained-data handoff; it is not an in-place replace.

        Run guest lifecycle commands as root.

        Adopt and inspect an existing guest:

        ```sh
        compute-guest adopt
        compute-guest inspect
        ```

        Create a new guest:

        ```sh
        compute-guest create --bundle ./guest-bundle
        ```

        If creation or replacement initialized the guest but inspection failed
        before first start, retry `create` with the same bundle. It verifies the
        image and pending ID map without deleting or recreating the guest.

        Neither host activation nor a restart updates the guest OS or K3s.
        Replace the guest, then bootstrap against retained data and identity.
        Do not restore the old K3s datastore.

        Replace an existing guest (**destructive**):

        ```sh
        compute-guest replace --bundle ./guest-bundle --confirm ${computeInstance}
        ```

        Once the new or replacement guest is Running, bootstrap it as root:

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

        kube-network-policies (`kube-system/kube-network-policies`) enforces
        NetworkPolicy; K3s's embedded controller is disabled. After every host
        reboot, guest restart or guest replacement, check on the host, as root:

        ```sh
        incus --project compute exec ${computeInstance} -- \
          k3s kubectl -n kube-system rollout status daemonset/kube-network-policies --timeout=2m
        incus --project compute exec ${computeInstance} -- \
          journalctl -u k3s -b --no-pager -o cat |
          grep -E 'Failed to execute iptables-restore|Failed to run iptables-restore|nftables sync failed|Message too long'
        ```

        The first command must report the DaemonSet rolled out. The second
        must print nothing; a line means kube-proxy (in either its iptables or
        its nftables mode) or another component failed to update the guest's
        firewall.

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
        incus --project compute exec ${computeInstance} -- \
          sh -s < modules/den/aspects/kubernetes/_kube-router-cleanup.sh
        ```

        It must end with `kube-router rules left: 0`. It is safe to repeat.

        ## Failure and retry

        Fix the reported preflight prerequisite and start a new explicit
        operation. Retry only declared terminal failed hook Jobs:

        ```sh
        ./bootstrap-bundle/bin/household-bootstrap --retry-jobs
        ```

        Missing, active, unknown, or non-terminal Jobs are refused.

        ## Compute-loss recovery

        ```text
        replace guest (attach retained state) -> verify retained mounts ->
        stage runtime Secrets -> seed Argo -> apply root Application ->
        Argo reconciles Git
        ```

        Replace the disposable guest root, K3s datastore, cache, and object
        identities from declared inputs; never restore the old K3s datastore
        over the replacement.

        ## Service runbooks

        ${lib.concatMapStringsSep "\n" (
          name: "- [`${lib.removeSuffix ".md" name}`](operations/${name})"
        ) runbooks}

      '';
    };
}
