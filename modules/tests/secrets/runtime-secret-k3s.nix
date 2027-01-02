{
  config,
  lib,
  self,
  ...
}:
{
  perSystem =
    { pkgs, ... }:
    {
      checks.runtime-secret-k3s =
        let
          configurations = import ../_compute-configurations.nix {
            inherit self lib;
            system = pkgs.stdenv.hostPlatform.system;
            hostName = config.den.clusters.prod-home.hostName;
          };
          guest = configurations.guest.config;
          service = guest.systemd.services.kubernetes-runtime-secrets;
          k3sPackage = guest.services.k3s.package;
          k3s = "${k3sPackage}/bin/k3s";
          test = pkgs.testers.runNixOSTest {
            name = "runtime-secret-k3s";
            requiredFeatures.kvm = true;
            nodes.machine = {
              system.stateVersion = "26.05";
              virtualisation.memorySize = 2048;
              virtualisation.cores = 2;
              virtualisation.diskSize = 8192;
              systemd.tmpfiles.rules = [ "d /srv/secrets 0700 root root -" ];
              services.k3s = {
                enable = true;
                role = "server";
                package = k3sPackage;
                disable = [ "traefik" ];
                images = [ k3sPackage.airgap-images ];
              };
              systemd.services.kubernetes-runtime-secrets = {
                # ExecStart is the evaluated production script, not a fixture
                # wrapper. Keep its dependencies, condition, retries and state.
                inherit (service)
                  description
                  wantedBy
                  after
                  requires
                  unitConfig
                  serviceConfig
                  environment
                  path
                  ;
                # The evaluated path already contains NixOS's default entries.
                enableDefaultPath = false;
              };
            };
            testScript = ''
              import hashlib
              import json
              import shlex

              start_all()
              kubectl = "${k3s} kubectl --kubeconfig /etc/rancher/k3s/k3s.yaml --context default --request-timeout=10s"
              machine.wait_until_succeeds(f"{kubectl} get --raw=/readyz", timeout=180)
              machine.succeed(f"{kubectl} create namespace media")
              unit = "kubernetes-runtime-secrets.service"
              state = "/var/lib/homelab-runtime-secrets"

              def write_file(path, content):
                  machine.succeed(f"printf %s {shlex.quote(content)} > {shlex.quote(path)}")

              def stage(resources, *, complete=True):
                  yaml = "\n---\n".join(json.dumps(resource, sort_keys=True) for resource in resources)
                  yaml = yaml + "\n" if yaml else ""
                  names = "".join(sorted(
                      f"media\t{item['metadata']['name']}\t{item['type']}\t{','.join(sorted(item['data']))}\n"
                      for item in resources
                  ))
                  yaml_hash = hashlib.sha256(yaml.encode()).hexdigest()
                  names_hash = hashlib.sha256(names.encode()).hexdigest()
                  generation = hashlib.sha256(f"{yaml_hash}\n{names_hash}\n".encode()).hexdigest()
                  write_file("/srv/secrets/runtime-secrets.yaml", yaml)
                  if complete:
                      write_file("/srv/secrets/runtime-secrets.names", names)
                  else:
                      machine.succeed("rm /srv/secrets/runtime-secrets.names")
                  # Publish last: consumption must refuse an incomplete delivery.
                  write_file("/srv/secrets/runtime-secrets.commit",
                             f"generation={generation} yaml-sha256={yaml_hash} names-sha256={names_hash}\n")
                  return generation

              def tls_secret(name, certificate="Y2VydA=="):
                  return {
                      "apiVersion": "v1",
                      "kind": "Secret",
                      "metadata": {
                          "name": name,
                          "namespace": "media",
                          "labels": {"homelab.danielvicory/runtime-secret": "true"},
                      },
                      "type": "kubernetes.io/tls",
                      "data": {"tls.crt": certificate, "tls.key": "a2V5"},
                  }

              def get_secret(name):
                  return json.loads(machine.succeed(f"{kubectl} get secret {name} --namespace media -o json"))

              def assert_ack(generation):
                  assert machine.succeed(f"cat {state}/applied-generation") == generation + "\n"

              # Real unit startup consumes the delivered files through its
              # production ExecStart/PATH and creates the systemd state directory.
              initial = stage([tls_secret("tls"), tls_secret("sole-tls")])
              machine.succeed("test ! -e /var/lib/homelab-runtime-secrets/applied-generation")
              machine.succeed(f"systemctl restart {unit}")
              assert_ack(initial)
              shared = get_secret("tls")
              sole = get_secret("sole-tls")
              for resource in (shared, sole):
                  assert resource["type"] == "kubernetes.io/tls"
                  assert resource["data"] == {"tls.crt": "Y2VydA==", "tls.key": "a2V5"}
              owned = machine.succeed(f"cat {state}/owned")
              assert sorted(owned.splitlines()) == sorted(
                  f"media\t{item['metadata']['name']}\t{item['metadata']['uid']}"
                  for item in (shared, sole)
              )
              machine.succeed(
                  f"test $(stat -c %a {state}) = 700 && "
                  f"test $(stat -c %a {state}/applied-generation) = 600"
              )

              incomplete = stage([tls_secret("tls", "bmV3")], complete=False)
              assert incomplete != initial
              machine.fail(f"systemctl restart {unit}")
              machine.succeed(
                  f"test $(systemctl show {unit} --property=ExecMainStatus --value) -ne 0 && "
                  f"test $(systemctl show {unit} --property=Result --value) = exit-code"
              )
              assert_ack(initial)
              assert machine.succeed(f"cat {state}/owned") == owned
              assert get_secret("tls") == shared and get_secret("sole-tls") == sole
              # Cancel the production on-failure retry while repairing delivery.
              machine.succeed(f"systemctl stop {unit}")

              # After repaired delivery, the same real unit succeeds again and
              # acknowledges the exact generation. Same-UID shared and sole-owner
              # TLS retirement API behavior is covered by the native
              # runtime-secret-matching-uid-* scenarios in verify-kubernetes-api.
              empty = stage([])
              machine.succeed(f"systemctl restart {unit}")
              assert_ack(empty)
            '';
          };
        in
        test
        // {
          meta = test.meta // {
            hestia.group = "runtime";
          };
        };
    };
}
