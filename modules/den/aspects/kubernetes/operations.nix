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

        ## Software inventories and updates

        In GitHub Actions, open **Software vulnerability inventory** on
        `main`. Download `security-plan` and find the host, package or image
        in `security-plan.json`. Match its ID to `security-inventory-v1-<id>-<key>`
        in the same run. The inventory is public for 14 days (one day on PRs).
        It describes builds and image references, not running software.

        If a target is missing, check `unsupported` in the plan and the
        target's inventory job. Check the deployed digest or derivation
        and any backported fixes before acting on a match.

        **Dependency update preview** produces patches, not branches or PRs.
        Review `dependency-update.patch` against the workflow revision.
        For individual updates, use the job summary to match each patch to
        its base revision. Run Nix CI and review generated manifests before
        merging: Argo can roll them out on merge. Host activation is separate.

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
        to the host over that LAN and run `incus --project compute list`.

        Tailscale no longer opens every host service. For a missing listener,
        check the service's interface rule in `den.quirks.firewall` and the
        tailnet policy. Do not add the interface to `trustedInterfaces`.

        For edge failures, correlate the request ID and upstream status in
        the access log. nginx request errors can contain OAuth credentials
        and are discarded; older logs may still contain them.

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

        ## Private Dependency-Track

        ### Trace a package or check stale counts

        In **Component Details → Properties**, look for `homelab` → `included-through`.
        The chain-link menu opens pinned sources for `environment.systemPackages`
        and `systemd.package`. **Nix packages** lists builds; **Contents scan**
        can include declarations for code that never runs.

        A failed refresh leaves the last good inventory visible. On the guest:

        ```sh
        journalctl -u dependency-track-sync.service -n 50 --no-pager
        dependency-track-sync status --state-dir /srv/state/dependency-track-evidence
        ```

        If the import failed, check the latest `main` inventory, artifact
        expiry and credentials. If individual findings appear but totals
        are zero, check feed completion, then refresh portfolio metrics.

        For an intentional removal or rename, verify the replacement first.
        Add the missing `source.id` to `retiredTargetIds` and remove it from
        `targetIds` if listed. Remove the approval once status shows `retired`.
        This deactivates projects without deleting their history.

        ### Enroll a new instance

        1. Use encrypted storage and a trusted network: readiness gates do
           not prevent direct Pod-IP access. Select a verified `main`
           release of `kanidm-provision` with public-client support.
        2. Select `kubernetes.services.dependency-track` with `privateAccess=true`
           and `workloads.dependency-track-sync.compute-guest` on the same guest.
           Set `apiUrl` to `http://127.0.0.1:1022` and `onCalendar=null`.
           Use `databasePhase=bootstrap` **only for an empty instance**.
           Keep the generated encrypted database and administrator credentials.
        3. Switch to `databasePhase=restore`. Private routes require
           `identity.phase=normal`. Confirm Kanidm administrator login and
           rejection of the default password. If the API has no ready endpoint,
           check `journalctl -u dependency-track-access-policy.service` on the guest.
           Group removal blocks new logins, not existing sessions.
        4. Keep only NVD and OSV Go enabled. To restore that policy,
           run these commands in separate terminals with a mode-0600
           administrator session file, not the import key:

           ```sh
           kubectl -n dependency-track port-forward --address 127.0.0.1 service/dependency-track-api 18080:8080
           dependency-track-sync configure --api-url http://127.0.0.1:18080 --admin-session-file "$DT_ADMIN_SESSION_FILE"
           ```

        5. Drain work and take a recovery point. Set `initialMirror=true`
           with `advisoryRefresh=false`. The scheduler is off; `configure`
           does not start mirrors. As administrator, send
           `POST /api/v2/vuln-data-sources/{name}/mirror-runs` once for
           `nvd`, then for `osv` (Go only), one source at a time.
           On `202 Accepted`, poll the returned `Location` with `GET`.
           Check that `started_at` belongs to this request, not an older run.
           Wait for `COMPLETED` including `refresh-vulnerability-metrics`
           before proceeding. If any NVD attempt fails, retries automatically
           or has uncertain state, stop and assess recovery before retrying.
           Do not edit its watermarks. Set `initialMirror=false` before importing.
        6. Give a dedicated team only `VIEW_PORTFOLIO`, `PORTFOLIO_MANAGEMENT`
           and `BOM_UPLOAD`. These grants cover the entire instance. Enroll
           its API key and a read-only GitHub token through agenix as
           `dependency-track--dependency-track-sync--api-key.age` and
           `dependency-track--dependency-track-sync--github-token.age`.
           Enable `automaticInventory` and start `dependency-track-sync.service`.
           The default scope includes desired hosts and referenced images;
           select exported packages separately.
        7. Send `POST /api/v1/finding/project/{uuid}/analyze` for one
           active leaf project at a time. Poll `GET /api/v1/event/token/{token}`
           until `processing=false` and `status=COMPLETED` before starting
           the next project. After all projects complete, request
           `GET /api/v1/metrics/portfolio/refresh` and wait for completion.
           Verify counts before enabling `advisoryRefresh` and the daily timer.

        ### Back up and restore

        1. Record and suspend automated Argo sync for **both** `apps` and
           `dependency-track` as in [Homarr recovery](operations/homarr.md#full-portable-capture).
           Stop the importer timer and service. Scale the API and PostgreSQL
           Deployments to zero, in that order. Wait for all writers to exit.
        2. Capture the encrypted credentials and all three retained directories
           together. Preserve mode `0700` and numeric ownership:
           `dependency-track-postgres` (70:70), `dependency-track-api` (1000:0)
           and `dependency-track-evidence` (705:705). Monitor space: evidence
           is not pruned automatically.
        3. For recovery, restore that set on encrypted storage before rebuilding
           compute. Reattach the existing claims. Never use `bootstrap` to
           repair missing state. Keep the PostgreSQL 18 data and the exact API
           keyset under `/data/.dependency-track/keys`. A different valid
           keyset can pass startup but fail to decrypt secrets.
        4. Start PostgreSQL before the API. Verify login, access policy,
           a fresh import and inclusion paths. Test any stored secret
           through its consumer before resuming Argo and the importer timer.

        Upgrade the API and frontend together. Treat PostgreSQL major or
        image-variant changes as migrations, not automatic image updates.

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
