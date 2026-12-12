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

        Commit the generated YAML and check `prod-home-manifests-fresh`
        against that Git revision before syncing.

        A child Application's `ComparisonError` blocks later parent sync waves,
        even when its existing workloads are Healthy. Inspect the child's
        conditions and repair its source; normal reconciliation resumes when
        the error clears and the child is healthy. This can delay unrelated
        later-wave applications. It does not stop running workloads or pause
        independently syncing child Applications.

        ## Software inventories and updates

        In GitHub Actions, open **Software vulnerability inventory** on
        `main`. Download `security-plan` and find the host, package or image
        in `security-plan.json`. Download `security-<id>` from the same run
        for the report and original inventory. Artifacts expire after 90 days.

        If a target is missing, check `unsupported`, discovery errors and the
        matching scan job. Missing evidence means unknown coverage. For a
        finding, check the exact image digest or Nix derivation, including
        backported fixes, and confirm what is actually running.

        Use **Dependency update PRs** with `dry-run` enabled to preview
        changes without write access. If an expected PR is missing, check
        preparation errors and existing updater branches first. The bot
        leaves existing work untouched. Review a leftover branch before
        deleting it to allow a fresh proposal.

        Publishing needs GitHub's combined **Allow GitHub Actions to create
        and approve pull requests** setting. Keep default token permissions
        read-only. Before merging, run Nix CI on the candidate and review the
        generated manifests against current `main`: Argo can roll them out
        on merge. Host activation is separate.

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

        ${requestsRouteNote}The `home` route is omitted from Gateway and edges until
        Homarr is `ready` and identity is `normal`. Complete private onboarding
        and audience checks in [the Homarr runbook](operations/homarr.md)
        before publishing it.

        For `direct` ingress, point each hostname at the host's LAN or Tailscale
        address. TCP 443 forwards to the guest's NodePort. For `trustedEdges`,
        point DNS at the edge.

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

        The guest bundle keeps the native LXC `metadata.tar.xz`, `rootfs.tar.xz`
        and `system` interface. Rootfs compression uses pixz level 0 to reduce
        preparation time at the cost of a larger archive; the decompressed
        guest payload and metadata are unchanged.
        The production guest remains an unprivileged container. Do not substitute
        a qcow2 disk or change its Incus instance type for this bundle; changing
        backends requires a separately validated retained-data handoff.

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

        Replace an existing guest (**destructive**):

        ```sh
        compute-guest replace --bundle ./guest-bundle --confirm ${computeInstance}
        ```

        Once the new or replacement guest is Running, bootstrap it as root:

        ```sh
        ./bootstrap-bundle/bin/household-bootstrap-host /etc/homelab/compute.json --confirm ${computeInstance}
        ```

        ## Private Dependency-Track

        ### Investigate a finding or a stale dashboard

        Open **Component Details → Properties** for Homelab inclusion paths.
        The chain-link menu opens pinned sources. Tracing covers host
        `environment.systemPackages` and `systemd.package`; a missing path
        does not rule out other sources. **Nix packages** identifies builds.
        **Contents scan** also finds dependency declarations. Neither proves
        a package is running.

        On the compute guest, check the last refresh before trusting counts:

        ```sh
        journalctl -u dependency-track-sync.service -n 50 --no-pager
        dependency-track-sync status --state-dir /srv/state/dependency-track-evidence
        ```

        A failed refresh leaves the last good inventory visible. Check the
        latest `main` inventory run, artifact expiry and the importer's
        credentials. Keep originals and the journal together. If findings
        exist but totals are zero, check the mirror, analysis and portfolio
        metrics workflows below.

        For an intentional removal or rename, verify the replacement first.
        Add the missing `source.id` to `retiredTargetIds` and remove it from
        `targetIds` if listed. Remove the approval once status shows `retired`.
        This deactivates projects without deleting their history.

        ### Enroll a new instance

        1. Confirm private networking, encrypted storage, feed capacity and
           tested recovery. Use a trusted node and network: readiness gates
           do not prevent direct Pod-IP access. Select a verified `main`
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
        4. Disable remote analyzers, package repositories, KEV and EPSS.
           Verify the advisory sources are NVD and OSV Go. For recovery,
           forward the API over loopback and use a mode-0600 administrator
           session file, not the import key. Run these in separate terminals:

           ```sh
           kubectl -n dependency-track port-forward --address 127.0.0.1 service/dependency-track-api 18080:8080
           dependency-track-sync configure --api-url http://127.0.0.1:18080 --admin-session-file "$DT_ADMIN_SESSION_FILE"
           ```

        5. Drain work and take a recovery point. Set `initialMirror=true`
           with `advisoryRefresh=false`. Wait for each mirror, including its
           metrics step, to reach `COMPLETED`. If NVD fails or its state is
           uncertain, stop and assess recovery before retrying. Do not edit
           its watermarks. Set `initialMirror=false` before importing.
        6. Give a dedicated team only `VIEW_PORTFOLIO`, `PORTFOLIO_MANAGEMENT`
           and `BOM_UPLOAD`. These grants cover the entire instance. Enroll
           its API key and a read-only GitHub token through agenix as
           `dependency-track--dependency-track-sync--api-key.age` and
           `dependency-track--dependency-track-sync--github-token.age`.
           Enable `automaticInventory` and start `dependency-track-sync.service`.
           The default scope includes desired hosts and referenced images;
           select exported packages separately.
        7. Run project analyses sequentially. Request
           `GET /api/v1/metrics/portfolio/refresh` and wait for completion.
           Verify counts before setting `advisoryRefresh=true` and restoring
           the daily importer timer. No manual `sync` is needed.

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
        4. With `restore` selected, start PostgreSQL before the API. Verify
           login and access policy. If the instance stores managed secrets,
           exercise one through its normal consumer. An API key alone only
           tests authentication. Verify an import and inclusion paths, then
           restore the recorded sync policies and timer.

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

        The enforcer fails closed: while it is down with its rules in place,
        every new Pod connection is refused, including allowed ones, until the
        kubelet restarts it. A deliberate stop (deleting or updating the
        DaemonSet) removes its rules first, leaving a gap until rules are
        installed again. Its readiness probe checks metrics, not packet
        enforcement. Connection verdict logging is off normally. To investigate
        a refusal, set its `--log-verdicts` argument to `all` in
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
