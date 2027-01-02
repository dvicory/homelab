{
  config,
  den,
  lib,
  self,
  ...
}:
let
  inherit (builtins) attrNames elem hasAttr;

  acl = config.fleet.acl;
  resolveOn = host: groups: acl.get "host:${host}" "resolveGroups" groups;
  resolve = resolveOn "hvn-hyp1";

  adminServer = resolve [
    "admins"
    "server-access"
  ];
  serverUser = resolve [ "server-access" ];
  workstationUser = resolve [ "workstation-access" ];
  systemUser = resolve [ "system-access" ];
  adminOnly = resolve [ "admins" ];
  noGrant = resolve [ ];
  workloadOnServer = resolve [ "workload-access" ];
  workloadOnBuilder = resolveOn "builder" [ "workload-access" ];
  workstationOnWorkstation = resolveOn "daniels-2021-mbp" [ "workstation-access" ];
  serverOnWorkstation = resolveOn "daniels-2021-mbp" [ "server-access" ];

  builderConfig = self.nixosConfigurations.builder.config;
  builderUsers = builderConfig.users.users;
  hvnConfig = self.nixosConfigurations.hvn-hyp1.config;
  hvnUsers = hvnConfig.users.users;
  darwinConfig = self.darwinConfigurations.daniels-2021-mbp.config;
  darwinUsers = darwinConfig.home-manager.users;
  runtimeSecretsOption = den.aspects.virtualization.compute.settings.runtimeSecrets;
  runtimeSecretFixture = {
    namespace = "test";
    name = "credentials";
    key = "TOKEN";
  };
  runtimeSecretSourceRejected =
    name:
    !(builtins.tryEval (
      runtimeSecretsOption.apply {
        ${name} = runtimeSecretFixture;
      }
    )).success;
  runtimeSecretSourceNames =
    (builtins.tryEval (runtimeSecretsOption.apply { valid_name = runtimeSecretFixture; })).success
    && builtins.all runtimeSecretSourceRejected [
      "../escape"
      "nested/name"
      "."
      ".."
      "has space"
      "has\tcontrol"
    ];
  registry = config.den.users.registry;
  registryNames = attrNames registry;
  placementMatches =
    host: users:
    builtins.all (
      name: hasAttr name users == (acl.get "host:${host}" "resolveUser" name).enable
    ) registryNames;

  accessAssertions = {
    admin-server = adminServer.enable && elem "wheel" adminServer.systemGroups;
    non-admin-server =
      serverUser.enable
      && !(elem "wheel" serverUser.systemGroups)
      && !(elem "admins" serverUser.systemGroups);
    narrow-machine-access =
      !workstationUser.enable && workstationOnWorkstation.enable && !serverOnWorkstation.enable;
    broad-system-access =
      systemUser.enable
      && elem "server-access" systemUser.systemGroups
      && elem "workstation-access" systemUser.systemGroups
      && !(elem "wheel" systemUser.systemGroups);
    admin-does-not-grant-login = !adminOnly.enable && elem "wheel" adminOnly.systemGroups;
    host-environment-restrictions =
      workloadOnServer.enable
      && elem "workload-access" workloadOnServer.systemGroups
      && !(elem "wheel" workloadOnServer.systemGroups)
      && !workloadOnBuilder.enable;
    missing-grant-omits-identity = !noGrant.enable;
    materialized-accounts-match-acl =
      placementMatches "builder" builderUsers
      && placementMatches "hvn-hyp1" hvnUsers
      && builtins.all (
        name:
        let
          isEnabledAdmin =
            elem "admins" (registry.${name}.groups or [ ])
            && (acl.get "host:hvn-hyp1" "resolveUser" name).enable;
        in
        !isEnabledAdmin || elem "wheel" hvnUsers.${name}.extraGroups
      ) registryNames;
  };

  integrationAssertions.settings-collisions =
    let
      discover =
        aspects:
        (import ../den/schema/_settings-type.nix {
          inherit lib;
          den = den // {
            inherit aspects;
          };
        }).getSubOptions
          [ ];
      declaration.options.flag = lib.mkEnableOption "test flag";
      imported.imports = [ ({ lib, ... }: { options.flag = lib.mkEnableOption "imported flag"; }) ];
      rejected =
        settings:
        !(builtins.tryEval (
          attrNames (discover {
            demo.nixos = { inherit settings; };
          })
        )).success;
    in
    # The same name is legal at the root. Ordinary NixOS data is not an option.
    ((discover { nixos.settings = [ declaration ]; }).nixos.type.getSubOptions [ ]) ? flag
    && ((discover { demo.settings = imported; }).demo.type.getSubOptions [ ]) ? flag
    && !((discover { demo.nixos.settings = [ { format = x: x; } ]; }) ? demo)
    && rejected imported
    && rejected [ declaration ]
    && rejected { __contentValues = [ { value = declaration; } ]; };

  integrationAssertions.secret-requests-resolve =
    let
      requests = attrNames hvnConfig.secretRequests;
    in
    requests != [ ] && builtins.all (name: hasAttr name hvnConfig.age.secrets) requests;
  # Restarting a storage unit on a secret change would close or unmount a live
  # volume; unlock secrets apply on the next unlock.
  integrationAssertions.secret-restarts-spare-storage =
    let
      isStorageUnit =
        unit:
        lib.hasPrefix "gocryptfs-" unit
        || lib.hasPrefix "systemd-cryptsetup@" unit
        || lib.hasPrefix "mergerfs-" unit
        || lib.hasSuffix ".mount" unit;
      restartTargets = lib.concatMap (
        host:
        lib.concatMap (req: req.restartUnits) (builtins.attrValues (host.config.secretRequests or { }))
      ) (builtins.attrValues self.nixosConfigurations);
    in
    !(builtins.any isStorageUnit restartTargets);
  integrationAssertions.darwin-account =
    hasAttr "daniel.vicory" darwinUsers
    && !(hasAttr "daniel" darwinUsers)
    && darwinUsers."daniel.vicory".home.homeDirectory == "/Users/daniel.vicory"
    && darwinConfig.age.secrets."user-identity-daniel".owner == "daniel.vicory"
    && darwinConfig.age.secrets."user-identity-daniel".group == "staff";
  integrationAssertions.media-pool-requires-backing-mount =
    let
      mediaPath = "/mnt/storage-clear/media4";
      mergerfs = import ../den/aspects/services/_mergerfs.nix { inherit lib; };
      pool = hvnConfig.systemd.services.${mergerfs.serviceNameFor "/srv/media/data"};
      # The unit systemd's fstab generator creates for the mountpoint, computed
      # here with the NixOS escaping helper rather than copied from the host.
      mediaMountUnit = "${self.nixosConfigurations.hvn-hyp1._module.args.utils.escapeSystemdPath mediaPath}.mount";
    in
    elem mediaMountUnit pool.requires
    && elem mediaMountUnit pool.bindsTo
    && hasAttr mediaPath hvnConfig.fileSystems;
  integrationAssertions.hermes-secure-terminal =
    hasAttr "hermes-qa-broker" hvnConfig.systemd.services
    && hasAttr "hermes-qa-broker-execution" hvnConfig.systemd.sockets
    && hasAttr "hermes-qa-broker-control" hvnConfig.systemd.sockets
    && !(hasAttr "hermes-prod-broker" hvnConfig.systemd.services);
  securityAssertions.runtime-secret-source-names = runtimeSecretSourceNames;
  # cert-manager is the sole writer of the TLS Secrets; no runtime Secret may
  # stage them and the Cloudflare token must be operator-supplied (agenix edit,
  # not generated).
  securityAssertions.runtime-secret-certificate-ownership =
    let
      runtimeSecrets = config.flake.clusterResources.prod-home.runtimeSecrets;
      tlsSecrets = [
        {
          namespace = "gateway";
          name = "gateway-tls";
        }
        {
          namespace = "identity";
          name = "kanidm-tls";
        }
      ];
      token = runtimeSecrets."cert-manager--cloudflare-api-token--api-token" or null;
    in
    builtins.all (entry: entry.type != "kubernetes.io/tls") (builtins.attrValues runtimeSecrets)
    && builtins.all (
      tls:
      builtins.all (entry: !(entry.namespace == tls.namespace && entry.name == tls.name)) (
        builtins.attrValues runtimeSecrets
      )
    ) tlsSecrets
    && token != null
    && token.namespace == "cert-manager"
    && token.name == "cloudflare-api-token"
    && token.key == "api-token"
    && (token.generator or null) == null;

  failures = attrNames (
    lib.filterAttrs (_: passed: !passed) (
      accessAssertions // integrationAssertions // securityAssertions
    )
  );
in
{
  perSystem =
    { pkgs, ... }:
    {
      checks.den-semantics =
        assert lib.assertMsg (
          failures == [ ]
        ) "Den semantic assertions failed: ${builtins.concatStringsSep ", " failures}";
        pkgs.writeText "den-semantics" "ok\n";
    };
}
