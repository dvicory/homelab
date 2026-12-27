{
  den,
  inputs,
  lib,
  ...
}:
let
  inherit (lib) mkOption types;
  sourceNamePattern = "^[A-Za-z0-9][A-Za-z0-9._-]*$";
  validSourceName =
    name: name != "." && name != ".." && builtins.match sourceNamePattern name != null;
  runtimeSecretsType = types.attrsOf (
    types.submodule {
      options = {
        namespace = mkOption { type = types.strMatching "[a-z0-9]([-a-z0-9]*[a-z0-9])?"; };
        name = mkOption { type = types.strMatching "[a-z0-9]([-a-z0-9.]*[a-z0-9])?"; };
        key = mkOption { type = types.strMatching "[a-zA-Z0-9._-]+"; };
        format = mkOption {
          type = types.enum [
            "verbatim"
            "single-line"
          ];
          default = "verbatim";
          description = "Preserve the input bytes or accept one nonempty line with an optional LF or CRLF ending.";
        };
        type = mkOption {
          type = types.enum [
            "Opaque"
            "kubernetes.io/tls"
          ];
          default = "Opaque";
        };
        validator = mkOption {
          type = types.nullOr (types.functionTo types.package);
          default = null;
          description = "Optional service check built with pkgs. It receives the staged file path and must exit zero to allow publication.";
        };
        generator = mkOption {
          type = types.nullOr (types.either types.str (types.functionTo types.str));
          default = null;
          description = "A named age.generators entry or inline agenix-rekey generator; null means the operator supplies the value with agenix edit.";
        };
      };
    }
  );
in
{
  den.aspects.virtualization.compute.settings.runtimeSecrets = mkOption {
    type = runtimeSecretsType;
    apply =
      value:
      let
        invalid = lib.filter (name: !(validSourceName name)) (builtins.attrNames value);
      in
      assert lib.assertMsg (invalid == [ ])
        "Runtime Secret source names must be basename-only identifiers: ${lib.concatStringsSep ", " invalid}";
      value;
    default = { };
    description = "Kubernetes runtime files keyed namespace--secret--key; encrypted inputs live under the guest's host secret directory.";
  };

  den.aspects.services."kubernetes-runtime-secrets" = {
    nixos =
      {
        host,
        pkgs,
        lib,
        ...
      }:
      let
        cfg = host.settings.virtualization.compute;
        secretPath = "/run/homelab-compute/secrets";
        secretNames = builtins.attrNames cfg.runtimeSecrets;
        runtimeSecretLabel = "homelab.danielvicory/runtime-secret=true";
        invalidSourceNames = lib.filter (name: !(validSourceName name)) secretNames;
        desiredNames = lib.sort builtins.lessThan (
          lib.mapAttrsToList (
            _: sources:
            let
              entry = cfg.runtimeSecrets.${builtins.head sources};
              keys = lib.sort builtins.lessThan (map (source: cfg.runtimeSecrets.${source}.key) sources);
            in
            "${entry.namespace}\t${entry.name}\t${entry.type}\t${lib.concatStringsSep "," keys}"
          ) secretGroups
        );
        targetTriples = map (
          source:
          let
            entry = cfg.runtimeSecrets.${source};
          in
          "${entry.namespace}/${entry.name}/${entry.key}"
        ) secretNames;
        secretGroups = lib.groupBy (
          source:
          let
            entry = cfg.runtimeSecrets.${source};
          in
          "${entry.namespace}/${entry.name}"
        ) secretNames;
        secretAge = name: inputs.self + "/.secrets/hosts/${cfg.instance}/${name}.age";
        generatorOf = name: cfg.runtimeSecrets.${name}.generator;
        delivered = name: builtins.pathExists (secretAge name) || generatorOf name != null;
        prepareRuntimeSecret = pkgs.writeShellScript "prepare-runtime-secret" ''
          set -eu
          export LC_ALL=C
          file=$2
          umask 077
          case "$3" in
            single-line)
              # GNU awk's RT distinguishes CRLF from a bare trailing CR.
              if ! ${pkgs.gawk}/bin/awk '
                NR == 1 {
                  if (RT == "\n") sub(/\r$/, "")
                  value = $0
                }
                END {
                  if (NR != 1 || value == "" || value ~ /[\r\0]/) exit 1
                  printf "%s", value
                }
              ' "$1" > "$file"; then
                echo "Expected one nonempty line for ''${1##*/}; refusing publication." >&2
                exit 1
              fi
              ;;
            verbatim) ${pkgs.coreutils}/bin/install -m 0600 -- "$1" "$file" ;;
            *) exit 1 ;;
          esac
          test -s "$file"
          ${pkgs.coreutils}/bin/chmod 0400 -- "$file"
          if [ "$#" -eq 4 ] && ! "$4" "$file" >/dev/null 2>&1; then
            echo "Invalid ''${1##*/}; refusing publication." >&2
            exit 1
          fi
        '';
        stageRuntimeSecrets = pkgs.writeShellScript "stage-kubernetes-runtime-secrets" ''
          set -eu
          exec 8>/run/lock/compute-${cfg.project}-${cfg.instance}-secrets.lock
          ${pkgs.util-linux}/bin/flock 8
          expectedNamesChecksum="''${1:-}"
          export LC_ALL=C
          umask 077
          root=${lib.escapeShellArg secretPath}
          mkdir -p "$root"
          if mountpoint -q "$root"; then
            test "$(findmnt -n -o FSTYPE -M "$root")" = tmpfs
          else
            mount -t tmpfs -o ro,uid=${toString cfg.idmapBase},gid=${toString cfg.idmapBase},mode=0700,size=1m tmpfs "$root"
          fi
          sourceSnapshot=
          cleanup() {
            [ -z "$sourceSnapshot" ] || rm -rf -- "$sourceSnapshot"
            rm -f -- "$root/runtime-secrets.yaml.new" "$root/runtime-secrets.names.new" "$root/runtime-secrets.commit.new"
            mount -o remount,ro "$root"
          }
          trap cleanup EXIT
          mount -o remount,rw "$root"
          sourceSnapshot="$(mktemp -d "$root/.agenix.XXXXXX")"
          ${lib.optionalString (secretNames != [ ]) ''
            agenixRoot="$(readlink -e /run/agenix)"
            test -d "$agenixRoot"
            ${lib.concatMapStringsSep "\n" (
              name:
              let
                entry = cfg.runtimeSecrets.${name};
              in
              ''
                ${prepareRuntimeSecret} "$agenixRoot/${name}" "$sourceSnapshot/${name}" \
                  ${lib.escapeShellArgs (
                    [ entry.format ] ++ lib.optional (entry.validator != null) (entry.validator pkgs)
                  )}
              ''
            ) secretNames}
          ''}
          {
            :
            ${lib.concatStringsSep "\n" (
              lib.mapAttrsToList (
                _: sources:
                let
                  entry = cfg.runtimeSecrets.${builtins.head sources};
                in
                assert lib.assertMsg (lib.all (
                  source: cfg.runtimeSecrets.${source}.type == entry.type
                ) sources) "Runtime keys for ${entry.namespace}/${entry.name} must share one Secret type";
                ''
                  kubectl create secret generic ${lib.escapeShellArg entry.name} \
                    --namespace ${lib.escapeShellArg entry.namespace} \
                    --type ${lib.escapeShellArg entry.type} \
                    ${
                      lib.concatMapStringsSep " " (
                        source:
                        "--from-file="
                        + lib.escapeShellArg cfg.runtimeSecrets.${source}.key
                        + "=\"$sourceSnapshot/${source}\""
                      ) sources
                    } --dry-run=client -o yaml \
                    | kubectl label --local -f - ${lib.escapeShellArg runtimeSecretLabel} -o yaml
                  printf '\n---\n'
                ''
              ) secretGroups
            )}
          } > "$root/runtime-secrets.yaml.new"
          : > "$root/runtime-secrets.names.new"
          ${lib.optionalString (desiredNames != [ ]) ''
            printf '%s\n' ${lib.escapeShellArg (lib.concatStringsSep "\n" desiredNames)} >> "$root/runtime-secrets.names.new"
          ''}
          yamlChecksum="$(${pkgs.coreutils}/bin/sha256sum "$root/runtime-secrets.yaml.new" | ${pkgs.coreutils}/bin/cut -d ' ' -f 1)"
          namesChecksum="$(${pkgs.coreutils}/bin/sha256sum "$root/runtime-secrets.names.new" | ${pkgs.coreutils}/bin/cut -d ' ' -f 1)"
          if [ -n "$expectedNamesChecksum" ] && [ "$namesChecksum" != "$expectedNamesChecksum" ]; then
            echo "Runtime Secret inventory does not match selected descriptor; refusing publication." >&2
            exit 1
          fi
          generationID="$(printf '%s\n%s\n' "$yamlChecksum" "$namesChecksum" | ${pkgs.coreutils}/bin/sha256sum | ${pkgs.coreutils}/bin/cut -d ' ' -f 1)"
          printf 'generation=%s yaml-sha256=%s names-sha256=%s\n' \
            "$generationID" "$yamlChecksum" "$namesChecksum" > "$root/runtime-secrets.commit.new"
          chown ${toString cfg.idmapBase}:${toString cfg.idmapBase} \
            "$root/runtime-secrets.yaml.new" "$root/runtime-secrets.names.new" "$root/runtime-secrets.commit.new"
          chmod 0400 \
            "$root/runtime-secrets.yaml.new" "$root/runtime-secrets.names.new" "$root/runtime-secrets.commit.new"
          mv -f -- "$root/runtime-secrets.yaml.new" "$root/runtime-secrets.yaml"
          mv -f -- "$root/runtime-secrets.names.new" "$root/runtime-secrets.names"
          mv -f -- "$root/runtime-secrets.commit.new" "$root/runtime-secrets.commit"
        '';
      in
      assert lib.assertMsg (
        lib.unique targetTriples == targetTriples
      ) "Runtime Secret declarations must not duplicate namespace/name/key targets.";
      assert lib.assertMsg (invalidSourceNames == [ ])
        "Runtime Secret source names must be basename-only identifiers: ${lib.concatStringsSep ", " invalidSourceNames}";
      {
        system.build.prepare-runtime-secret = prepareRuntimeSecret;

        secretRequests = lib.genAttrs (lib.filter delivered secretNames) (
          name:
          {
            provider = "agenix";
            ageFile = secretAge name;
            mode = "0400";
            restartUnits = [ "compute-stage-secrets.service" ];
          }
          // lib.optionalAttrs (generatorOf name != null) {
            generator.script = generatorOf name;
          }
        );

        systemd.services = {
          compute-stage-secrets = {
            description = "Stage declared Kubernetes runtime Secrets";
            wantedBy = [ "multi-user.target" ];
            after = [ "compute-stage-identity.service" ];
            before = [ "incus.service" ];
            path = [
              pkgs.coreutils
              pkgs.util-linux
              pkgs.kubectl
            ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              Restart = "on-failure";
              RestartSec = "15s";
            };
            script = ''
              set -eu
              exec 9>/run/lock/compute-${cfg.project}-${cfg.instance}.lock
              flock 9
              exec ${stageRuntimeSecrets}
            '';
          };

          "compute-stage-secrets-current@" = {
            description = "Stage the current declared Kubernetes runtime Secrets";
            path = [
              pkgs.coreutils
              pkgs.util-linux
              pkgs.kubectl
            ];
            serviceConfig = {
              Type = "oneshot";
              ExecStart = "${stageRuntimeSecrets} %i";
            };
          };
        };
      };
  };
}
