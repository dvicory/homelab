{ den, ... }:
let
  podCIDR = "10.42.0.0/16";
  binPath = "/opt/cni/bin";
  confPath = "/var/lib/rancher/k3s/agent/etc/cni/net.d";
  containerd = "/var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d";
in
{
  # Select only when creating a new guest; never change CNI in place.
  den.aspects.services.cilium = {
    firewall = [
      {
        networking.firewall.extraInputRules = ''
          iifname "lxc*" ip saddr ${podCIDR} tcp dport 10250 counter accept
        '';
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
        version = "1.20.3";
        chart = pkgs.fetchurl {
          url = "https://helm.cilium.io/cilium-${version}.tgz";
          sha256 = "0805a5273118c436c9772bb9566d87ec558d8b25cc2ce5dc32918ecdd36f2c7c";
        };
        values = pkgs.writeText "cilium-values.json" (
          builtins.toJSON {
            kubeProxyReplacement = false;
            policyEnforcementMode = "default";
            ipam.mode = "kubernetes";
            cni = { inherit binPath confPath; };
            operator = {
              replicas = 1;
              hostNetwork = true;
              prometheus.enabled = false;
            };
            hubble.enabled = false;
            l7Proxy = false;
            envoy.enabled = false;
            ingressController.enabled = false;
            gatewayAPI.enabled = false;
            bgpControlPlane.enabled = false;
            clustermesh.useAPIServer = false;
            securityContext.privileged = false;
            bpf.autoMount.enabled = false;
          }
        );
      in
      {
        assertions = [
          {
            assertion =
              host.hasAspect den.aspects.virtualization.incus-guest.provides.virtual-machine
              && !config.boot.isContainer
              && host.hasAspect den.aspects.services.kubernetes;
            message = "Cilium preparation requires an Incus Kubernetes VM.";
          }
        ];

        # Mount bpffs in the VM instead of using a privileged init container.
        fileSystems."/sys/fs/bpf" = {
          device = "bpf";
          fsType = "bpf";
        };
        boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
        boot.kernelModules = [
          "br_netfilter"
          "overlay"
          "iptable_nat"
          "ip_set"
          "xt_set"
          "xt_socket"
          "xt_mark"
          "xt_CT"
          "sch_fq"
        ];
        systemd.tmpfiles.rules = [
          "d ${binPath} 0755 root root -"
          "d ${confPath} 0755 root root -"
          "d ${containerd} 0755 root root -"
          "L+ ${containerd}/99-cni.toml - - - - /etc/cni.toml"
        ];
        environment.etc."cni.toml".text = ''
          [plugins.'io.containerd.cri.v1.runtime'.cni]
          bin_dirs = ["${binPath}"]
          conf_dir = "${confPath}"
        '';
        services.k3s = {
          extraFlags = [
            "--flannel-backend=none"
            "--cluster-cidr=${podCIDR}"
          ];
          # K3s stages this before startup. Neither Helm Jobs nor Argo nor
          # normal Pod networking participate in bringing up the CNI.
          manifests.cilium.source =
            pkgs.runCommand "cilium-${version}.yaml"
              {
                nativeBuildInputs = [ pkgs.kubernetes-helm ];
              }
              ''
                helm template cilium ${chart} --namespace kube-system \
                  --kube-version ${lib.head (lib.splitString "+" config.services.k3s.package.version)} \
                  --values ${values} > "$out"
              '';
        };
      };
  };
}
