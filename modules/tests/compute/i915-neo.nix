{
  config,
  extendModules,
  lib,
  ...
}:
{
  perSystem =
    { pkgs, system, ... }:
    let
      supported = system == "x86_64-linux";
      fixture = import ./_compute-vm.nix {
        inherit config extendModules lib;
        extraAspects = den: [ den.aspects.virtualization.i915-native-guest.provides.neo ];
      };
      spec = fixture.vm.system.build.i915NeoK3sRuntimeSpec;
      # Immich v4.0.1-openvino, linux/amd64. Use the image's own linker, ICD
      # registration, GMM and compilers. No models, hardware or GPU fallback.
      image = "ghcr.io/immich-app/immich-machine-learning@sha256:d67059db8d03633cb411f478d82767de73dc8dd5aa2c7c8b3186c5c495e97a3b";
      name = "i915-neo-image";
      runner = pkgs.writeShellApplication {
        inherit name;
        runtimeInputs = [
          pkgs.docker-client
          pkgs.jq
        ];
        text = ''
          binds=$(jq -er --slurpfile base ${spec}/baseline.json '
            (.mounts - $base[0].mounts) |
            if length == 3 and all(.[]; .type == "bind" and (.options | index("ro")))
            then .[] | [.source, .destination] | @tsv
            else error("Expected only the three read-only driver files")
            end' ${spec}/config.json)
          mounts=()
          while IFS=$'\t' read -r source destination; do
            mounts+=(--mount "type=bind,src=$source,dst=$destination,readonly")
          done <<< "$binds"
          exec docker --host unix:///var/run/docker.sock run --rm -i --name "${name}-$$" \
            --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
            --user 1000:1000 --platform linux/amd64 "''${mounts[@]}" \
            --entrypoint python ${image} -IB - <<'PY'
          import ctypes
          from pathlib import Path

          # CDLL uses RTLD_NOW: an unresolved strong import fails immediately.
          driver = Path(Path('/etc/OpenCL/vendors/intel.icd').read_text().strip())
          neo = ctypes.CDLL(str(driver))
          neo.clIcdGetPlatformIDsKHR
          for name in ('libigc.so.2', 'libigdfcl.so.2'):
              ctypes.CDLL(name)
          loaded = {line.split()[-1] for line in Path('/proc/self/maps').read_text().splitlines()}
          for name in ('libintel_media_virtio.so', 'libdrm.so.2'):
              path = str(driver.with_name(name))
              assert path in loaded, f'Image did not load {path}'
          PY
        '';
      };
    in
    {
      packages = lib.optionalAttrs supported { ${name} = runner; };
      apps = lib.optionalAttrs supported {
        ${name} = {
          type = "app";
          program = lib.getExe runner;
        };
      };
      hostedNativeApplications = lib.optionals supported [
        {
          inherit name;
          arguments = [ ];
          timeoutSeconds = 600;
          requirements.docker = true;
          cleanupPrefix = "${name}-";
        }
      ];
    };
}
