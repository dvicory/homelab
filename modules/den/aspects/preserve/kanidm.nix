{ config, lib, ... }:
let
  inherit (config.den.lib.homelab) kanidmImage;
  pin = builtins.match "(.+):([0-9.]+)@(sha256:[a-f0-9]{64})" kanidmImage;
  image = "${builtins.elemAt pin 0}@${builtins.elemAt pin 2}";
  version = builtins.elemAt pin 1;
in
{
  options.fleet.preserve.kanidm = lib.mkOption {
    type = lib.types.raw;
    readOnly = true;
  };

  # Only the disposable instance; the real service is not quiesced or provisioned here.
  config.fleet.preserve.kanidm =
    {
      pkgs,
      retained,
      credential,
    }:
    let
      restic = config.fleet.preserve.restic { inherit pkgs; };
      server = pkgs.writeText "server.toml" ''
        version = "2"
        bindaddress = "127.0.0.1:8443"
        db_path = "/data/kanidm.db"
        tls_chain = "/data/chain.pem"
        tls_key = "/data/key.pem"
        domain = "identity.example.test"
        origin = "https://identity.example.test:8443"
      '';
      run = ''
        ${pkgs.podman}/bin/podman run --rm --pull=never --timeout 150 --network none --log-driver=none \
          --read-only --cap-drop=all --security-opt=no-new-privileges \
          --user ${toString retained.uid}:${toString retained.gid} \
          -v ${server}:/server.toml:ro'';
      probe = ''
        ${run} --add-host identity.example.test:127.0.0.1 -i \
          -v /nix/store:/nix/store:ro --entrypoint ${pkgs.python3}/bin/python3'';
      # Some native error paths return success without writing a backup. Require a
      # complete, parseable stream from this invocation, not just an exit code.
      validate = pkgs.writeShellScript "check-kanidm-export" ''
        set -euo pipefail
        test -f "$1" && test ! -L "$1" || exit 1
        ${pkgs.gzip}/bin/gzip -dc -- "$1" | ${pkgs.jq}/bin/jq -es '
          length == 1 and (.[0] |
            (.version | type == "string") and
            (.db_s_uuid | type == "string") and (.db_d_uuid | type == "string") and
            has("db_ts_max") and has("repl_meta") and has("keyhandles") and
            (.entries | type == "array" and length > 0 and all(.[]; has("ent")))
          )' >/dev/null
      '';
      prepare =
        job:
        pkgs.writeShellScript "kanidm-offline-export" ''
          set -euo pipefail
          umask 077
          export PATH=${lib.makeBinPath [ pkgs.coreutils ]}:$PATH
          data=${lib.escapeShellArg retained.guestPath}
          out=${lib.escapeShellArg job.source.path}
          test -s "$data/kanidm.db"
          test ! -L "$out"
          fresh=$(mktemp -d "$out.partial.XXXXXXXX")
          trap 'rm -rf -- "$fresh"' EXIT
          chown ${toString retained.uid}:${toString retained.gid} "$fresh"
          date +%s > "$fresh/capturedAt"
          ${run} -v "$data:/data" -v "$fresh:/export" --entrypoint /sbin/kanidmd \
            ${image} database backup /export/backup.json.gz -c /server.toml >/dev/null 2>&1
          chown root:root "$fresh"
          ${validate} "$fresh/backup.json.gz"
          rm -f -- "$out/backup.json.gz" "$out/capturedAt"
          if test -d "$out"; then rmdir -- "$out"; fi
          mv -T -- "$fresh" "$out"
        '';
      verify = pkgs.writeShellScript "verify-kanidm-recovery" ''
        set -euo pipefail
        file="$1/backup.json.gz"
        test -f "$file" && test ! -L "$file" || exit 1
        fresh=$(mktemp -d /run/kanidm-recovery.XXXXXXXX)
        trap 'rm -rf -- "$fresh"' EXIT
        chown ${toString retained.uid}:${toString retained.gid} "$fresh"
        ${probe} -v "$fresh:/data" \
          -v "$file:/backup.json.gz:ro" ${image} ${./kanidm.py} verify < ${lib.escapeShellArg credential}
      '';
      rehearse = pkgs.writeShellScript "rehearse-kanidm" ''
        set -euo pipefail
        dest=$(${pkgs.jq}/bin/jq -er 'select(.point.producerVersion == "${version}") | .destination | strings')
        # Only the probe's explicit membership mismatch is negative evidence.
        # Container startup, restore and teardown errors are operation failures.
        if ${verify} "$dest" >/dev/null; then
          echo '{"version":1,"verified":true}'
        else
          test "$?" = 42
          echo '{"version":1,"verified":false}'
        fi
      '';
      exportPath = job: "${job.source.path}/${job.copy}";
      bind =
        job:
        assert lib.assertMsg (
          job.source.export == "kanidm" && job.consistency == "application" && job.version == version
        ) "${job.state}/${job.copy}: require a Kanidm ${version} application export";
        let
          source = job.source // {
            path = exportPath job;
          };
        in
        job
        // {
          inherit source;
          settings = job.settings // {
            prepare = "${prepare (job // { inherit source; })} || exit 1";
          };
        };
    in
    {
      inherit
        exportPath
        image
        version
        validate
        verify
        ;
      module = job: restic.module (bind job);
      operations = job: restic.operations (bind job) // { rehearse = toString rehearse; };
      fixture = pkgs.writeShellScript "kanidm-fixture" ''
        set -euo pipefail
        ${probe} -v ${lib.escapeShellArg "${retained.guestPath}:/data"} ${image} ${./kanidm.py} "$@"
      '';
    };
}
