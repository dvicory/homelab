{
  den,
  inputs,
  ...
}:
{
  den.aspects.services.kubernetes = {
    verification.x86_64-linux.k3s-security-upgrade = "vm";

    firewall = [
      {
        # Authenticated kubelet metrics stay on Flannel's local pod bridge.
        networking.firewall.interfaces.cni0.allowedTCPPorts = [ 10250 ];
      }
    ];

    nixos =
      {
        config,
        host,
        lib,
        pkgs,
        ...
      }:
      let
        agentDelivery = host.hasAspect den.aspects.virtualization.incus-guest.provides.virtual-machine;
      in
      {
        assertions = [
          {
            assertion =
              config.services.k3s.package.version
              == inputs.nixpkgs.legacyPackages.${config.nixpkgs.hostPlatform.system}.k3s.version;
            message = "The K3s runtime must match the pinned package used to render Kubernetes manifests.";
          }
        ];
        services.k3s = {
          enable = true;
          role = "server";
          # Keep the real overlay mount probe userns-compatible. Backport
          # cAdvisor's released ZFS-query fallback to real mountpoint statfs:
          # The nested guest has no ZFS CLI for those storage-specific queries.
          package = pkgs.k3s.override {
            overrideBundleAttrs = old: {
              goModules = pkgs.applyPatches {
                name = "k3s-userns-go-modules";
                src = old.goModules;
                patches = [
                  ./k3s-overlay-userxattr.patch
                  ./k3s-cadvisor-zfs-vfs.patch
                ];
              };
              postCheck = (old.postCheck or "") + ''
                go test -mod=vendor github.com/google/cadvisor/fs/zfs
              '';
            };
          };
          # SQLite, Flannel, CoreDNS, and kube-proxy remain the supported
          # single-node path. Only packaged components outside this slice are
          # disabled.
          disable = [
            "local-storage"
            "servicelb"
            "traefik"
          ];
          extraFlags = [
            "--snapshotter=overlayfs"
            # The embedded network-policy controller rewrites the whole
            # iptables filter table as one netlink batch, which an
            # unprivileged guest cannot size; it fails above about 14 Pods.
            # kube-network-policies (kubernetes.services.network-policy)
            # enforces NetworkPolicy instead.
            "--disable-network-policy"
          ];
          extraKubeletConfig = {
            featureGates.KubeletInUserNamespace = config.boot.isContainer;
          };
          extraKubeProxyConfig = {
            # iptables mode writes whole tables as one iptables-nft batch,
            # which in the unprivileged guest must fit the kernel's default
            # socket buffer; at the 110-Pod limit its nat table does not.
            # nftables mode updates incrementally and its nft client can
            # raise its buffer to net.core.wmem_max.
            mode = "nftables";
            clientConnection.kubeconfig = "/var/lib/rancher/k3s/agent/kubeproxy.kubeconfig";
            conntrack = {
              maxPerCore = 0;
              tcpEstablishedTimeout = "0s";
              tcpCloseWaitTimeout = "0s";
            };
          };
          # K3s's native template detects the outer user namespace and sets
          # disable_apparmor/restrict_oom_score_adj itself.
          images = [ config.services.k3s.package.airgap-images ];
        };
        systemd.services.kubernetes-runtime-secrets = {
          path = [
            pkgs.coreutils
            pkgs.diffutils
            pkgs.gawk
            pkgs.gnugrep
          ];
          description = "Apply the atomically staged Kubernetes runtime Secrets";
          # The VM manager starts this synchronously after publishing the commit.
          wantedBy = lib.optional (!agentDelivery) "multi-user.target";
          after = [ "k3s.service" ];
          # Timer-driven delivery must not undo a maintenance stop.
          requires = lib.optional (!agentDelivery) "k3s.service";
          unitConfig.Requisite = lib.mkIf agentDelivery "k3s.service";
          unitConfig.ConditionPathExists = "/srv/secrets/runtime-secrets.commit";
          serviceConfig = {
            Type = "oneshot";
            TimeoutStartSec = "5min";
            Restart = if agentDelivery then "no" else "on-failure";
            RestartSec = "15s";
            RuntimeDirectory = lib.mkIf agentDelivery "homelab-runtime-secrets";
            RuntimeDirectoryMode = lib.mkIf agentDelivery "0700";
            StateDirectory = "homelab-runtime-secrets";
            StateDirectoryMode = "0700";
          };
          script = ''
            set -euo pipefail
            export LC_ALL=C
            kubectl() {
              ${config.services.k3s.package}/bin/k3s kubectl --kubeconfig /etc/rancher/k3s/k3s.yaml "$@"
            }
            root=/srv/secrets
            state=/var/lib/homelab-runtime-secrets
            snapshot="${if agentDelivery then "$RUNTIME_DIRECTORY" else "$state"}/snapshot.$$"
            desired="$snapshot/runtime-secrets.names"
            yaml="$snapshot/runtime-secrets.yaml"
            marker="$snapshot/runtime-secrets.commit"
            owned="$snapshot/owned"
            inventory="$state/owned"
            inventoryNew="$state/owned.new.$$"
            appliedNew="$state/applied-generation.new.$$"
            cleanup() {
              rm -rf -- "$snapshot" "$inventoryNew" "$appliedNew"
            }
            trap cleanup EXIT
            mkdir "$snapshot"
            cp -- "$root/runtime-secrets.commit" "$marker"
            cp -- "$root/runtime-secrets.names" "$desired"
            cp -- "$root/runtime-secrets.yaml" "$yaml"
            if [ -e "$inventory" ]; then
              cp -- "$inventory" "$owned"
            else
              : > "$owned"
            fi
            chmod 0400 "$marker" "$desired" "$yaml" "$owned"

            if ! ${pkgs.gawk}/bin/awk '
              NR == 1 && $0 ~ /^generation=[0-9a-f]{64} yaml-sha256=[0-9a-f]{64} names-sha256=[0-9a-f]{64}$/ { valid = 1 }
              END { exit !(valid && NR == 1) }
            ' "$marker"; then
              echo "Runtime Secret generation marker is malformed; refusing reconciliation." >&2
              exit 1
            fi
            IFS=' ' read -r generationField yamlField namesField extra < "$marker"
            [ -z "''${extra:-}" ] || {
              echo "Runtime Secret generation marker is malformed; refusing reconciliation." >&2
              exit 1
            }
            generation="''${generationField#generation=}"
            expectedYaml="''${yamlField#yaml-sha256=}"
            expectedNames="''${namesField#names-sha256=}"
            actualYaml="$(sha256sum "$yaml" | cut -d ' ' -f 1)"
            actualNames="$(sha256sum "$desired" | cut -d ' ' -f 1)"
            [ "$actualYaml" = "$expectedYaml" ] || {
              echo "Runtime Secret YAML checksum does not match generation; refusing reconciliation." >&2
              exit 1
            }
            [ "$actualNames" = "$expectedNames" ] || {
              echo "Runtime Secret inventory checksum does not match generation; refusing reconciliation." >&2
              exit 1
            }
            actualGeneration="$(printf '%s\n%s\n' "$actualYaml" "$actualNames" | sha256sum | cut -d ' ' -f 1)"
            [ "$actualGeneration" = "$generation" ] || {
              echo "Runtime Secret generation ID does not match staged files; refusing reconciliation." >&2
              exit 1
            }

            LC_ALL=C sort "$desired" > "$snapshot/desired.sorted"
            cmp -s "$desired" "$snapshot/desired.sorted" || {
              echo "Runtime Secret desired inventory is not canonical; refusing reconciliation." >&2
              exit 1
            }
            if LC_ALL=C uniq -d "$desired" | grep -q .; then
              echo "Runtime Secret desired inventory contains duplicates; refusing reconciliation." >&2
              exit 1
            fi
            if ! ${pkgs.gawk}/bin/awk -F '\t' '
              NF != 4 ||
              length($1) > 63 || length($2) > 253 ||
              $1 !~ /^[a-z0-9]([-a-z0-9]*[a-z0-9])?$/ ||
              $2 !~ /^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$/ ||
              $3 !~ /^[A-Za-z0-9][A-Za-z0-9._\/-]*$/ ||
              $4 == "" { invalid = 1 }
              NF == 4 {
                keyCount = split($4, keys, ",")
                id = $1 "\t" $2
                if (seen[id]++) {
                  invalid = 1
                }
                for (i = 1; i <= keyCount; i++) {
                  if (keys[i] !~ /^[A-Za-z0-9._-]+$/ ||
                    (i > 1 && ("x" keys[i - 1]) >= ("x" keys[i]))) {
                    invalid = 1
                  }
                }
              }
              END { exit invalid }
            ' "$desired"; then
              echo "Runtime Secret desired inventory is malformed; refusing reconciliation." >&2
              exit 1
            fi
            if ! ${pkgs.gawk}/bin/awk -F '\t' '
              NF != 3 ||
              length($1) > 63 || length($2) > 253 ||
              $1 !~ /^[a-z0-9]([-a-z0-9]*[a-z0-9])?$/ ||
              $2 !~ /^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$/ ||
              $3 == "" || $3 ~ /[[:space:]]/ { invalid = 1 }
              END { exit invalid }
            ' "$owned"; then
              echo "Runtime Secret ownership inventory is malformed; refusing reconciliation." >&2
              exit 1
            fi
            if LC_ALL=C cut -f1,2 "$owned" | sort | uniq -d | grep -q .; then
              echo "Runtime Secret ownership inventory contains duplicates; refusing reconciliation." >&2
              exit 1
            fi

            ${lib.optionalString agentDelivery ''
              # Read back the API, not the apply response. Applications may
              # own additional data on the same object.
              verify_live() {
                if ! test -s "$yaml"; then
                  test ! -s "$1"
                  return
                fi
                ${pkgs.yq-go}/bin/yq -N -o=json 'select(. != null)' "$yaml" > "$snapshot/desired.json" &&
                kubectl get -f "$yaml" -o json |
                  ${pkgs.jq}/bin/jq -er --slurpfile desired "$snapshot/desired.json" '
                    (if .kind == "List" then .items else [.] end) as $live |
                    if ($desired | length) > 0 and
                      all($desired[]; . as $want |
                        any($live[]; . as $got |
                          $got.metadata.namespace == $want.metadata.namespace and
                          $got.metadata.name == $want.metadata.name and
                          $got.type == $want.type and
                          all($want.data | to_entries[]; $got.data[.key] == .value)))
                    then $live[].metadata | [.namespace, .name, .uid] | @tsv
                    else error("runtime Secret mismatch") end
                  ' | sort | cmp -s - "$1"
              }
              # Only skip mutation for the same confirmed generation, with
              # current values and the same live object UIDs as our inventory.
              if cmp -s "$marker" "$root/.previous" &&
                test "$(cat "$state/applied-generation")" = "$generation" &&
                verify_live "$owned" >/dev/null 2>&1; then
                mv -fT "$root/.previous" "$root/.applied"
                exit 0
              fi
            ''}
            if test -s "$yaml"; then
              # Reconcile source-owned keys after application bootstrap edits;
              # server-side apply preserves undeclared application-owned keys.
              if kubectl apply --server-side --force-conflicts \
                --field-manager=homelab-runtime-secrets \
                -f "$yaml" >/dev/null 2>&1; then
                :
              else
                status=$?
                echo "Runtime Secret reconciliation failed (exit $status); native output suppressed." >&2
                exit "$status"
              fi
            fi
            if [ ! -e "$inventory" ]; then
              : > "$inventory"
              chmod 0600 "$inventory"
            fi
            while IFS="$(printf '\t')" read -r namespace name uid extra; do
              found=false
              while IFS="$(printf '\t')" read -r desiredNamespace desiredName desiredType desiredKeys extra; do
                if [ "$namespace" = "$desiredNamespace" ] && [ "$name" = "$desiredName" ]; then
                  found=true
                  break
                fi
              done < "$desired"
              [ "$found" = false ] || continue
              if currentUID="$(kubectl get secret "$name" --namespace "$namespace" \
                --ignore-not-found -o jsonpath='{.metadata.uid}')"; then
                :
              else
                status=$?
                echo "Runtime Secret UID inspection failed (exit $status); native output suppressed." >&2
                exit "$status"
              fi
              [ -n "$currentUID" ] && [ "$currentUID" = "$uid" ] || continue
              if observed="$(kubectl get secret "$name" --namespace "$namespace" \
                -o jsonpath='{.type}{"\t"}{.metadata.managedFields[*].manager}')"; then
                :
              else
                status=$?
                echo "Runtime Secret ownership inspection failed (exit $status); native output suppressed." >&2
                exit "$status"
              fi
              observedType="''${observed%%$(printf '\t')*}"
              otherManagers="$(printf '%s\n' "''${observed#*$(printf '\t')}" | tr ' ' '\n' | grep -vx 'homelab-runtime-secrets' || true)"
              # Relinquishing a TLS Secret nothing else owns would drop its
              # immutable type and required keys, which the API rejects.
              if [ "$observedType" = kubernetes.io/tls ] && [ -z "$otherManagers" ]; then
                if kubectl delete secret "$name" --namespace "$namespace" \
                  --ignore-not-found >/dev/null 2>&1; then
                  continue
                else
                  status=$?
                  echo "Runtime Secret retirement failed (exit $status); native output suppressed." >&2
                  exit "$status"
                fi
              fi
              if printf '{"apiVersion":"v1","kind":"Secret","metadata":{"name":"%s","namespace":"%s","uid":"%s"}}\n' \
                "$name" "$namespace" "$uid" |
                kubectl apply --server-side \
                  --field-manager=homelab-runtime-secrets -f - >/dev/null 2>&1; then
                :
              else
                status=$?
                echo "Runtime Secret retirement failed (exit $status); native output suppressed." >&2
                exit "$status"
              fi
            done < "$owned"
            : > "$inventoryNew"
            while IFS="$(printf '\t')" read -r namespace name desiredType desiredKeys extra; do
              if uid="$(kubectl get secret "$name" --namespace "$namespace" \
                -o jsonpath='{.metadata.uid}')"; then
                :
              else
                status=$?
                echo "Runtime Secret UID recording failed (exit $status); native output suppressed." >&2
                exit "$status"
              fi
              [ -n "$uid" ] || {
                echo "Runtime Secret has no UID after reconciliation; refusing inventory update." >&2
                exit 1
              }
              printf '%s\t%s\t%s\n' "$namespace" "$name" "$uid" >> "$inventoryNew"
            done < "$desired"
            ${lib.optionalString agentDelivery ''
              if ! verify_live "$inventoryNew" >/dev/null 2>&1; then
                echo "Runtime Secret data did not match the live API; refusing acknowledgement." >&2
                exit 1
              fi
            ''}
            chmod 0600 "$inventoryNew"
            mv -f -- "$inventoryNew" "$inventory"
            printf '%s\n' "$generation" > "$appliedNew"
            chmod 0600 "$appliedNew"
            mv -f -- "$appliedNew" "$state/applied-generation"
            ${lib.optionalString agentDelivery ''
              cp -- "$marker" "$root/.applied.new"
              mv -fT -- "$root/.applied.new" "$root/.applied"
            ''}
            echo "Declared runtime Secrets reconciled."
          '';
        };
        systemd.paths.kubernetes-runtime-secrets = lib.mkIf (!agentDelivery) {
          wantedBy = [ "multi-user.target" ];
          pathConfig = {
            PathChanged = "/srv/secrets/runtime-secrets.commit";
            Unit = "kubernetes-runtime-secrets.service";
          };
        };
      };
  };
}
