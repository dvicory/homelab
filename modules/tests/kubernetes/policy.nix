{
  config,
  extendModules,
  lib,
  rootPath,
  self,
  ...
}:
{
  perSystem =
    { pkgs, system, ... }:
    let
      cluster = config.den.clusters.prod-home // {
        routes = config.flake.clusterRoutes.prod-home.routes;
      };
      environment = config.den.environments.${cluster.environment};
      compute =
        config.den.hosts.${cluster.hostSystem}.${cluster.hostName}.settings.virtualization.compute;
      resources = config.flake.clusterResources.prod-home;
      original = self.nixidyEnvs.${system}.prod-home;
      directories =
        (builtins.fromJSON (builtins.readFile (rootPath + "/assets/helper-release/verified.json")))
        .artifacts.retained-directories-image;
      verifierPayload =
        child: claim:
        builtins.toJSON {
          ${child} = {
            inherit (compute.retainedPaths.${child}) uid gid mode;
            inherit claim;
            namespace = "media";
            pv = claim;
          };
        };
      python = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
      policySource = ./_kubernetes-policy;
      canonicalManifests = rootPath + "/generated/manifests/prod-home";
      helper = "${policySource}/transport.py";
      # Kyverno 1.20 refuses kyverno.io/v1 ClusterPolicy in `test` (kyverno/kyverno#17553).
      # Keep the offline CLI on 1.19 until the policies and native Tests migrate.
      kyverno = pkgs.kyverno.overrideAttrs (
        final: _: {
          version = "1.19.2";
          src = pkgs.fetchFromGitHub {
            owner = "kyverno";
            repo = "kyverno";
            rev = "v${final.version}";
            hash = "sha256-Q94qvOTrGl/82cooREqFAw+G7lY/tnpmaOb1JA2ZYOQ=";
          };
          vendorHash = "sha256-boLJoLF6eNYy1anNiQ+aGy5/hY23t4WULdEjFLTUrCk=";
        }
      );
      schemaRunner = self.packages.${system}.prod-home-manifests-schema;
      schemas = self.packages.${system}.prod-home-kubernetes-schemas;
      variants = lib.cartesianProduct {
        identity = [
          "initial"
          "provisioning"
          "normal"
        ];
        seerr = [
          "initial"
          "ready"
        ];
        mode = [
          "direct"
          "trustedEdges"
        ];
      };
      mkVariant =
        item:
        let
          fixture = extendModules {
            modules = [
              {
                den.clusters.prod-home = {
                  settings.kubernetes.services.identity.phase = lib.mkForce item.identity;
                  settings.kubernetes.services.seerr.phase = lib.mkForce item.seerr;
                  # Cover every Homarr/identity pair by reusing Seerr's two states.
                  settings.kubernetes.services.homarr.phase = lib.mkForce item.seerr;
                  # Exercise Jellyfin's proxy-only and namespace-plus-proxy
                  # policies without adding another axis to the render matrix.
                  routes.jellyfin.sameNamespaceIngress = lib.mkForce (item.seerr == "ready");
                  ingress.mode = lib.mkForce item.mode;
                  ingress.trustedProxyCIDRs = lib.mkForce (
                    lib.optionals (item.mode == "trustedEdges") [
                      "10.0.0.11/32"
                      "10.0.0.12/32"
                    ]
                  );
                };
              }
            ];
          };
          inventory = fixture.config.den.clusters.prod-home // {
            routes = fixture.config.flake.clusterRoutes.prod-home.routes;
          };
          rendered = fixture.config.flake.nixidyEnvs.${system}.prod-home;
        in
        {
          name = "${item.identity}-${item.seerr}-${item.mode}";
          cluster = inventory;
          inherit rendered;
          manifests = rendered.config.build.environmentPackage;
          bootstrap = rendered.config.build.bootstrapPackage;
        };
      renders = map mkVariant variants;
      # Run the real VM transform, including the two-claim bootstrap and the
      # tokenless periodic writer, without switching prod-home to a VM.
      initial = lib.findFirst (v: v.name == "normal-initial-direct") null renders;
      currentUUID = if compute.vmState == null then null else compute.vmState.filesystemUUID;
      guardedUUID =
        if compute.vmState == null then "12345678-1234-1234-1234-123456789abc" else currentUUID;
      guardedRender =
        if compute.vmState != null then
          initial.rendered
        else
          initial.rendered.override (args: {
            extraSpecialArgs = lib.recursiveUpdate args.extraSpecialArgs {
              computeResources.stateRoot.filesystemUUID = guardedUUID;
            };
            modules = args.modules ++ [
              config.den.aspects.kubernetes.retained-pods.k8s-manifests
              { applications.retained-storage.annotations."argocd.argoproj.io/sync-wave" = lib.mkForce "-3"; }
            ];
          });
      guarded = guardedRender.config.applications;
      guardedSample = pkgs.writeText "guarded-policy-sample.json" (
        builtins.toJSON {
          apps = guarded.apps.objects;
          acquisition = lib.filter (o: o.kind == "Deployment") (
            guarded.sabnzbd.objects ++ guarded.sonarr-4k.objects
          );
          media = lib.filter (
            o:
            lib.elem o.kind [
              "Job"
              "CronJob"
              "ServiceAccount"
            ]
          ) guarded.media-configuration.objects;
        }
      );
      expectedFor =
        rendered: inventory: filesystemUUID:
        pkgs.writeText "policy-expected.json" (
          builtins.toJSON {
            environment = { inherit (environment) domain backupDomain; };
            computeResources = {
              inherit filesystemUUID;
              guarded = filesystemUUID != null;
              retainedHelper = "${directories.repository}@${directories.digest}";
              historyRoot = "${compute.stateGuestPath}/.homelab-history";
              coordinationPayload = verifierPayload "media-seerr-configuration" "media-seerr-configuration";
              seerrPayload = verifierPayload "seerr" "media-seerr";
              inherit (compute) instance;
              mediaPaths = { inherit (resources.mediaPaths) data library; };
              retainedPaths.identity-kanidm = { inherit (compute.retainedPaths.identity-kanidm) guestPath; };
              runtimeSecrets.jellyfin--jellyfin-admin--password = {
                inherit (resources.runtimeSecrets.jellyfin--jellyfin-admin--password) namespace name key;
              };
            };
            cluster = {
              settings.kubernetes.services = {
                identity.phase = inventory.settings.kubernetes.services.identity.phase;
                identity.directory.port = inventory.settings.kubernetes.services.identity.directory.port;
                seerr.phase = inventory.settings.kubernetes.services.seerr.phase;
                homarr.phase = inventory.settings.kubernetes.services.homarr.phase;
                media = lib.genAttrs [ "radarr" "sonarr" ] (
                  family:
                  lib.mapAttrs (_: instance: {
                    inherit (instance) state;
                  }) inventory.settings.kubernetes.services.media.${family}
                );
              };
              ingress = { inherit (inventory.ingress) mode trustedProxyCIDRs nodePort; };
              routes = lib.mapAttrs (_: route: {
                inherit (route)
                  namespace
                  service
                  port
                  auth
                  exposure
                  hostnames
                  pathPrefix
                  backendTLS
                  backendPodSelector
                  backendPodPort
                  sameNamespaceIngress
                  manageBackendIngress
                  ;
                backendHostname = route.backendHostname or null;
                timeouts = route.timeouts or null;
              }) inventory.routes;
            };
            gpuRenderGid = config.den.groups.gpu-render.gid;
            retainedPaths = lib.genAttrs [ "jellyfin-config" "sabnzbd" ] (name: {
              inherit (compute.retainedPaths.${name}) uid gid;
            });
            repository = rendered.config.nixidy.target.repository;
            revision = rendered.config.nixidy.target.branch;
            prefix = rendered.config.nixidy.target.rootPath + "/";
            project = rendered.config.nixidy.env;
            appendNameWithEnv = rendered.config.nixidy.appendNameWithEnv;
            destination = rendered.config.nixidy.defaults.destination.server;
          }
        );
      inputsPackage =
        pkgs.runCommand "prod-home-manifests-policy-inputs"
          {
            nativeBuildInputs = [
              python
              pkgs.yq-go
            ];
          }
          ''
            mkdir -p "$out"
            cp -R ${policySource} "$out/policies"
            chmod -R u+w "$out/policies"
            pack() {
              name=$1
              manifests=$2
              bootstrap=$3
              expected=$4
              mkdir -p "$out/$name/manifests" "$out/$name/bootstrap"
              cp -aL "$manifests/." "$out/$name/manifests/"
              cp -aL "$bootstrap/." "$out/$name/bootstrap/"
              cp "$expected" "$out/$name/expected.json"
              ${lib.getExe schemaRunner} "$out/$name/manifests" ${schemas} "$out/$name/schema-report.json"
              python ${helper} bind-crds --manifests "$out/$name/manifests" \
                --reference ${canonicalManifests}
              python ${helper} bundle --manifests "$out/$name/manifests" \
                --bootstrap "$out/$name/bootstrap" --expected "$out/$name/expected.json" \
                --variant "$name" --output "$out/$name"
            }
            pack canonical ${canonicalManifests} \
              ${original.config.build.bootstrapPackage} ${expectedFor original cluster currentUUID}
            ${lib.concatMapStringsSep "\n" (variant: ''
              pack ${variant.name} ${variant.manifests} ${variant.bootstrap} \
                ${expectedFor variant.rendered variant.cluster currentUUID}
            '') renders}
            python ${policySource}/test_transport.py
            # Fixtures derive from the genuine variant renders above; expectations derive from the
            # explicit complete-population positives in each family declaration.
            python ${helper} generate --inputs "$out" --yq ${lib.getExe pkgs.yq-go}
            # Cache a content binding only after all consumed inputs exist. The
            # marker excludes itself; mutable copies must recompute the digest.
            python ${helper} prepare --inputs "$out" \
              --schema-runner ${lib.getExe schemaRunner} --schemas ${schemas} \
              --schema-manifests ${canonicalManifests}
          '';
      schemaArgs = "--schema-runner ${lib.getExe schemaRunner} --schemas ${schemas} --schema-manifests ${canonicalManifests} --prepared-inputs ${inputsPackage}";
      policyTools = builtins.toJSON {
        kyverno = kyverno.version;
        yq = pkgs.yq-go.version;
        jq = pkgs.jq.version;
        python = pkgs.python3.version;
        pyyaml = pkgs.python3Packages.pyyaml.version;
        kubeconform = pkgs.kubeconform.version;
        schemaHelper = builtins.hashFile "sha256" ./_kubernetes-schema.py;
        schemaRecipe = builtins.hashFile "sha256" ./schema.nix;
      };
      runner = pkgs.writeShellApplication {
        name = "check-prod-home-manifests-policy";
        runtimeInputs = [
          python
          kyverno
          pkgs.yq-go
          pkgs.jq
        ];
        text = ''
          if [ "$#" -gt 2 ]; then
            echo 'usage: check-prod-home-manifests-policy [immutable-inputs [report-directory]]' >&2
            exit 2
          fi
          source="''${1:-${inputsPackage}}"
          reports="''${2:-policy-report}"
          python ${helper} run --inputs "$source" --output "$reports" \
            --kyverno ${lib.getExe kyverno} --yq ${lib.getExe pkgs.yq-go} ${schemaArgs}
          python ${policySource}/test_transport.py "$reports"
          bash ${policySource}/schema-counterfactuals.sh "$source" ${schemas} \
            ${lib.getExe schemaRunner} "$reports/schema-counterfactuals"
        '';
      };
      # Each part batches compatible native Tests by family/variant. Workloads
      # retain the existing two round-robin halves; the aggregate requires every
      # declared scenario exactly once and consumes the bound schema evidence.
      parts = [
        {
          family = "transport";
          shard = 1;
          shards = 1;
        }
        {
          family = "gitops";
          shard = 1;
          shards = 1;
        }
        {
          family = "edge-identity";
          shard = 1;
          shards = 1;
        }
        {
          family = "workloads";
          shard = 1;
          shards = 2;
        }
        {
          family = "workloads";
          shard = 2;
          shards = 2;
        }
      ];
      partName =
        part:
        "prod-home-manifests-policy-${part.family}"
        + lib.optionalString (part.shards > 1) "-${toString part.shard}";
      partCheck =
        part:
        pkgs.runCommand (partName part)
          {
            passthru.hostedSharedPolicy = "prod-home-policy-binding";
            nativeBuildInputs = [
              python
              kyverno
            ];
          }
          ''
            python ${helper} run --inputs ${inputsPackage} --output "$out" \
              --kyverno ${lib.getExe kyverno} --yq ${lib.getExe pkgs.yq-go} ${schemaArgs} \
              --family ${part.family} --shard ${toString part.shard} --shards ${toString part.shards}
            python ${policySource}/test_transport.py "$out"
          '';
      partChecks = lib.listToAttrs (map (part: lib.nameValuePair (partName part) (partCheck part)) parts);
    in
    {
      checks = partChecks // {
        prod-home-policy-binding =
          pkgs.runCommand "prod-home-policy-binding" { nativeBuildInputs = [ python ]; }
            ''
              python ${helper} binding --inputs ${inputsPackage} ${schemaArgs} \
                --tools ${lib.escapeShellArg policyTools} > "$out"
            '';
        prod-home-guarded-policy = pkgs.runCommand "prod-home-guarded-policy" { } ''
          ${lib.getExe python} ${policySource}/test_guarded.py ${lib.getExe kyverno} \
            ${guardedSample} ${expectedFor guardedRender initial.cluster guardedUUID}
          touch "$out"
        '';
        prod-home-manifests-policy =
          pkgs.runCommand "prod-home-manifests-policy"
            {
              passthru.hostedSharedPolicy = "prod-home-policy-binding";
              nativeBuildInputs = [
                python
                pkgs.jq
                pkgs.yq-go
              ];
            }
            ''
              python ${helper} aggregate --inputs ${inputsPackage} --output "$out" ${schemaArgs} \
                ${lib.concatStringsSep " " (lib.attrValues partChecks)}
              python ${policySource}/test_transport.py \
                ${lib.concatStringsSep " " (lib.attrValues partChecks)} \
                --inputs ${inputsPackage} ${schemaArgs} \
                --kyverno ${lib.getExe kyverno} --yq ${lib.getExe pkgs.yq-go}
              bash ${policySource}/schema-counterfactuals.sh ${inputsPackage} ${schemas} \
                ${lib.getExe schemaRunner} "$out/schema-counterfactuals"
              ${lib.concatStringsSep "\n" (
                lib.mapAttrsToList (name: check: "ln -s ${check} \"$out/${name}\"") partChecks
              )}
            '';
      };
      packages.prod-home-manifests-policy-inputs = inputsPackage;
      packages.prod-home-manifests-policy-runner = runner;
      hostedPublicPackages.prod-home-manifests-policy-cli = kyverno;
    };
}
