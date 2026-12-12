# Behaviour test: who reaches the media apps before and after publication.
#
# Radarr, Sonarr, Prowlarr and SABnzbd trust the Gateway's central sign-in
# and ask for no login, so any pod that reaches their port can use the UI.
# A K3s node runs the deployed enforcer with the embedded controller off
# and applies every committed media NetworkPolicy. Stand-in pods
# carry the pod labels of the committed media workloads and listen on the
# app ports; a Gateway proxy stand-in carries the proxy's labels. The test
# shows that the Gateway proxy and each declared client reach their apps,
# that undeclared clients cannot reach loginless apps, and that a cluster
# administrator's port-forward still works for recovery. Seerr keeps local
# access when its Gateway policy is added and withdrawn.
{
  config,
  lib,
  self,
  ...
}:
let
  suite = "media-ingress";
  clusters = config.den.clusters;
  nodeAddress = "10.0.0.10";
  # App ports, as in the media aspects.
  apps = [
    "radarr"
    "sonarr"
    "prowlarr"
    "sabnzbd"
  ];
  exporters = map (app: "exportarr-${app}") apps;
  servers = {
    radarr = 7878;
    sonarr = 8989;
    prowlarr = 9696;
    sabnzbd = 8080;
    seerr = 5055;
  } // lib.genAttrs exporters (_: 9707);
  # Each app admits its own exporter; only VictoriaMetrics scrapes them.
  # media-contracts derives the same matrix from the media configuration.
  declared = {
    radarr = [
      "gateway-proxy"
      "exportarr-radarr"
      "media-configarr"
      "prowlarr"
      "seerr"
      "media-config-seerr"
    ];
    sonarr = [
      "gateway-proxy"
      "exportarr-sonarr"
      "media-configarr"
      "prowlarr"
      "seerr"
      "media-config-seerr"
    ];
    prowlarr = [
      "gateway-proxy"
      "exportarr-prowlarr"
      "media-configarr"
      "radarr"
      "sonarr"
    ];
    sabnzbd = [
      "gateway-proxy"
      "exportarr-sabnzbd"
      "radarr"
      "sonarr"
    ];
  } // lib.genAttrs exporters (_: [ "victoriametrics" ]);
in
{
  den.aspects.tests.${suite}.verification.clusterSuites = [ suite ];
  perSystem = { pkgs, system, ... }: {
    verificationSuites.${suite} = lib.mapAttrs (
      name: cluster:
      lib.optionalAttrs (system == "x86_64-linux") (
        let
          root = ../../generated/manifests + "/${name}";
          enforcer = root + "/network-policy";
          guest =
            config.den.hosts.${cluster.hostSystem}.${cluster.hostName}.settings.virtualization.compute.instance;
          k3s = self.nixosConfigurations.${guest}.config.services.k3s;
          image = pkgs.dockerTools.buildImage {
            name = "homelab/media-ingress-stand-in";
            tag = "1";
            copyToRoot = pkgs.buildEnv {
              name = "media-ingress-stand-in-root";
              paths = [
                pkgs.busybox
                (pkgs.runCommand "media-ingress-stand-in-www" { } ''
                  mkdir -p "$out/www"
                  echo stand-in > "$out/www/index.html"
                '')
              ];
            };
          };
          # Stand-in pods with the committed workload pod labels, and the
          # committed media NetworkPolicies, as kubectl Lists.
          fixture = import ./_network-runtime-inputs.nix {
            inherit
              lib
              pkgs
              mkInputs
              root
              ;
            name = "media-ingress-runtime";
            select =
              {
                kind,
                name,
                namespace,
                workload,
                ...
              }:
              ((workload || kind "NetworkPolicy" || kind "Service") && namespace "media")
              || (kind "Deployment" && namespace "monitoring" && name "victoriametrics");
          };
          inherit (fixture) inputs;
          mkInputs =
            manifests:
            pkgs.runCommand "media-ingress-inputs"
              {
                nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.pyyaml ])) ];
              }
              ''
                mkdir "$out"
                python - ${manifests} "$out" <<'PY'
                import json
                import pathlib
                import sys
                import yaml

                root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
                servers = json.loads('${builtins.toJSON servers}')
                image = "${image.imageName}:${image.imageTag}"
                resources = [
                    item
                    for path in sorted(root.rglob("*.yaml"))
                    for item in yaml.safe_load_all(path.read_text())
                    if item
                ]

                def pod(name, namespace, labels, port):
                    return {
                        "apiVersion": "v1",
                        "kind": "Pod",
                        "metadata": {"name": name, "namespace": namespace, "labels": labels},
                        "spec": {
                            "terminationGracePeriodSeconds": 0,
                            "containers": [{
                                "name": "stand-in",
                                "image": image,
                                "imagePullPolicy": "Never",
                                "command": ["httpd", "-f", "-p", str(port), "-h", "/www"],
                            }],
                        },
                    }

                pods = {}
                vm = next(item for item in resources if item["kind"] == "Deployment"
                          and item["metadata"]["name"] == "victoriametrics" and item["metadata"]["namespace"] == "monitoring")
                vm_labels = vm["spec"]["template"]["metadata"]["labels"]
                for item in resources:
                    if item["metadata"].get("namespace") != "media":
                        continue
                    spec = item.get("spec", {})
                    if item["kind"] == "CronJob":
                        spec = spec["jobTemplate"]["spec"]
                    elif item["kind"] not in ("Deployment", "StatefulSet", "Job"):
                        continue
                    name = item["metadata"]["name"]
                    labels = spec["template"]["metadata"]["labels"]
                    assert pods.get(name, labels) == labels, name
                    pods[name] = labels
                assert set(servers) | {"media-configarr", "media-config-seerr"} <= set(pods), sorted(pods)
                items = [pod(name, "media", labels, servers.get(name, 9999)) for name, labels in sorted(pods.items())]
                items += [
                    pod("stranger", "media", {"app.kubernetes.io/name": "stranger"}, 9999),
                    pod("victoriametrics", "monitoring", vm_labels, 9999),
                    pod("other-monitor", "monitoring", {"app.kubernetes.io/name": "other"}, 9999),
                    pod("wrong-owner", "monitoring", {"app.kubernetes.io/name": "victoriametrics"}, 9999),
                    pod("wrong-namespace", "default", vm_labels, 9999),
                    pod("outsider", "default", {"app.kubernetes.io/name": "outsider"}, 9999),
                    pod("gateway-proxy", "gateway", {
                        "gateway.envoyproxy.io/owning-gateway-name": "household",
                        "gateway.envoyproxy.io/owning-gateway-namespace": "gateway",
                    }, 9999),
                ]
                services = [
                    item for item in resources if item["kind"] == "Service"
                    and item["metadata"].get("namespace") == "media" and item["metadata"]["name"] in servers
                ]
                assert {s["metadata"]["name"] for s in services} == set(servers)
                (out / "stand-ins.json").write_text(json.dumps({"apiVersion": "v1", "kind": "List", "items": items + services}))
                (out / "names.json").write_text(json.dumps({item["metadata"]["name"]: item["metadata"]["namespace"] for item in items}))
                policies = [
                    item for item in resources
                    if item["kind"] == "NetworkPolicy" and item["metadata"]["namespace"] == "media"
                ]
                publication, = [p for p in policies if p["metadata"]["name"] == "gateway-requests-backend-ingress"]
                policies.remove(publication)
                (out / "publication.json").write_text(json.dumps(publication))
                (out / "policies.json").write_text(json.dumps({"apiVersion": "v1", "kind": "List", "items": policies}))
                print("policies:", sorted(item["metadata"]["name"] for item in policies))
                PY
              '';
          baseTest = pkgs.testers.runNixOSTest {
            name = "media-ingress-runtime";
            requiredFeatures.kvm = true;
            nodes.cluster = {
              networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
                {
                  address = nodeAddress;
                  prefixLength = 24;
                }
              ];
              networking.firewall.enable = false;
              environment.systemPackages = [ pkgs.nftables ];
              virtualisation = {
                cores = 4;
                memorySize = 4096;
                diskSize = 8192;
                # Only the digest-pinned enforcer needs registry access.
                restrictNetwork = false;
              };
              services.k3s = {
                enable = true;
                role = "server";
                inherit (k3s) package disable extraKubeProxyConfig;
                images = [
                  k3s.package.airgap-images
                  image
                ];
                extraFlags = k3s.extraFlags ++ [
                  "--node-ip=${nodeAddress}"
                  "--flannel-iface=eth1"
                ];
              };
            };
            testScript = ''
              import json

              kubectl = "${k3s.package}/bin/k3s kubectl --kubeconfig /etc/rancher/k3s/k3s.yaml"
              servers = json.loads('${builtins.toJSON servers}')
              declared = json.loads('${builtins.toJSON declared}')
              names = json.loads(open("${inputs}/names.json").read())

              start_all()
              cluster.wait_until_succeeds(f"{kubectl} get --raw=/readyz", timeout=300)
              cluster.succeed(f"{kubectl} apply -f ${enforcer}")
              cluster.succeed(f"{kubectl} create namespace media")
              cluster.succeed(f"{kubectl} create namespace gateway")
              cluster.succeed(f"{kubectl} create namespace monitoring")
              cluster.wait_until_succeeds(f"{kubectl} get serviceaccount default --namespace monitoring", timeout=60)
              cluster.wait_until_succeeds(f"{kubectl} get serviceaccount default --namespace media", timeout=60)
              cluster.wait_until_succeeds(
                  f"{kubectl} get serviceaccount default --namespace gateway && "
                  f"{kubectl} -n kube-system rollout status daemonset/kube-network-policies --timeout=10s && "
                  "nft list table inet kube-network-policies",
                  timeout=60,
              )
              cluster.succeed(f"{kubectl} apply -f ${inputs}/stand-ins.json")
              for namespace in sorted(set(names.values())):
                  cluster.wait_until_succeeds(
                      f"{kubectl} wait --for=condition=Ready pod --all --namespace {namespace} --timeout=10s",
                      timeout=300,
                  )
              address = {
                  server: cluster.succeed(
                      f"{kubectl} get pod {server} --namespace media -o jsonpath='{{.status.podIP}}'"
                  ).strip()
                  for server in servers
              }

              def probe(client, server, *, refused=False, service=False):
                  host = f"{server}.media.svc" if service else address[server]
                  # Require a successful exec and the expected BusyBox wget exit.
                  return (
                      f"result=$({kubectl} exec {client} --namespace {names[client]} -- "
                      "sh -c 'command -v wget >/dev/null || exit 127; "
                      'wget -q -O /dev/null -T 3 "$1"; echo "wget-exit:$?"'
                      f"' probe http://{host}:{servers[server]}/) && "
                      f'test "$result" = wget-exit:{int(refused)}'
                  )

              with subtest("before media policies, both strangers reach every app under the enforcer"):
                  for server in servers:
                      cluster.wait_until_succeeds(probe("stranger", server), timeout=120)
                      cluster.succeed(probe("outsider", server))

              with subtest("before isolation each exporter reaches Seerr"):
                  for app in ${builtins.toJSON apps}:
                      cluster.succeed(probe(f"exportarr-{app}", "seerr"))

              cluster.succeed(f"{kubectl} apply -f ${inputs}/policies.json")

              with subtest("only publication lets the Gateway reach Seerr"):
                  for action in (None, "apply", "delete"):
                      if action:
                          cluster.succeed(f"{kubectl} {action} -f ${inputs}/publication.json")
                      cluster.wait_until_succeeds(probe("gateway-proxy", "seerr", refused=action != "apply"), timeout=120)
                      cluster.succeed(probe("radarr", "seerr"))
                      cluster.succeed(probe("stranger", "seerr"))
                      cluster.succeed(probe("outsider", "seerr", refused=True))

              with subtest("VictoriaMetrics resolves exporters and exporters resolve their designated APIs"):
                  for app in ${builtins.toJSON apps}:
                      exporter = f"exportarr-{app}"
                      cluster.wait_until_succeeds(probe(exporter, app, service=True), timeout=120)
                      cluster.wait_until_succeeds(probe("victoriametrics", exporter, service=True), timeout=120)
                      # Seerr accepts media clients, so only exporter egress can block this.
                      cluster.succeed(probe(exporter, "seerr", refused=True))

              with subtest("an undeclared media client is refused at each loginless app port"):
                  for server in declared:
                      cluster.wait_until_succeeds(probe("stranger", server, refused=True), timeout=120)

              with subtest("the Gateway proxy and each declared client reach their apps"):
                  for server, clients in declared.items():
                      for client in clients:
                          cluster.wait_until_succeeds(probe(client, server), timeout=60)
                          print(f"EVIDENCE admitted {client} -> {server}:{servers[server]}")

              with subtest("every other pod, in media or elsewhere, is refused"):
                  for server, clients in declared.items():
                      for client in sorted(set(names) - set(clients) - {server}):
                          cluster.succeed(probe(client, server, refused=True))
                          print(f"EVIDENCE refused {client} -> {server}:{servers[server]}")

              # The recovery path when the Gateway or Kanidm is down: a cluster
              # administrator's port-forward enters the pod's own network
              # namespace, so the policies do not block it.
              with subtest("a cluster administrator's port-forward still reaches each app"):
                  for offset, (server, port) in enumerate(sorted(servers.items())):
                      local = 18000 + offset
                      cluster.succeed(
                          f"systemd-run --unit=forward-{server} "
                          f"{kubectl} port-forward --address 127.0.0.1 --namespace media pod/{server} {local}:{port}"
                      )
                      cluster.wait_until_succeeds(f"${pkgs.curl}/bin/curl -sSf http://127.0.0.1:{local}/", timeout=60)
                      print(f"EVIDENCE port-forward reaches {server}:{port}")
            '';
          };
          test =
            assert lib.assertMsg (builtins.elem "--disable-network-policy" k3s.extraFlags)
              "${guest} must disable K3s's embedded policy controller";
            baseTest.overrideTestDerivation (_: {
              __noChroot = true;
            });
        in
        {
          media-ingress-runtime-inputs = fixture.check // {
            verificationKind = "fast";
          };
          media-ingress-runtime = test // {
            verificationKind = "vm";
            meta = test.meta // {
              hestia.group = "${system}-media-ingress-runtime";
            };
          };
        }
      )
    ) clusters;
  };
}
