{ config, lib, ... }:
let
  inherit (config.fleet) preserve;
  cluster = config.den.clusters.prod-home;
  compute =
    config.den.hosts.${cluster.hostSystem}.${cluster.hostName}.settings.virtualization.compute;
  retained = compute.retainedPaths.identity-kanidm;
in
{
  perSystem =
    {
      config,
      pkgs,
      system,
      ...
    }:
    lib.optionalAttrs (system == "x86_64-linux") (
      let
        credential = "/root/idm-admin";
        kanidm = preserve.kanidm { inherit pkgs retained credential; };
        restic = preserve.restic { inherit pkgs; };
        # Only the fixed-output fetch contacts the registry. Keep the VM offline.
        blobs =
          pkgs.runCommand "kanidm-${kanidm.version}-blobs"
            {
              nativeBuildInputs = [ pkgs.skopeo ];
              SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
              outputHashMode = "recursive";
              outputHash = "sha256-v6B5JbfnkEP+BV7fc4QO4X4wmQImvVAaJpRHDgZiVwY=";
            }
            ''
              skopeo --insecure-policy copy --src-no-creds --preserve-digests docker://${kanidm.image} oci:server
              mv server/blobs "$out"
            '';
        digest = lib.last (lib.splitString "@" kanidm.image);
        archive = pkgs.runCommand "kanidm-${kanidm.version}-oci" { } ''
          mkdir "$out"
          ln -s ${blobs} "$out/blobs"
          echo '{"imageLayoutVersion":"1.0.0"}' > "$out/oci-layout"
          size=$(stat -c %s "$out/blobs/${lib.replaceStrings [ ":" ] [ "/" ] digest}")
          echo '{"schemaVersion":2,"manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"${digest}","size":'"$size"'}]}' > "$out/index.json"
        '';
        state = "identity/kanidm";
        path = kanidm.exportPath job;
        plan = preserve.compile {
          states.${state} = {
            source = {
              path = "/exports/identity";
              export = "kanidm";
            };
            consistency = "application";
            inherit (kanidm) version;
            policy = "identity";
            enabled = true;
            rehearseAfter = 86400;
          };
          policies.identity.copies.daily = {
            target = "vault";
            maxAge = 86400;
          };
          targets.vault = {
            backend = "restic";
            domain = "lab";
            path = "/vault";
            passwordFile = "/root/repository-key";
            schedule = "daily";
          };
          inherit (kanidm) operations;
          protectedPaths = [ retained.guestPath ];
          scratch = "/restore";
          receipts = "/receipts";
        };
        job = lib.head plan.jobs;
        inventory = pkgs.writeText "identity-inventory.json" (builtins.toJSON plan.inventory);
        test = pkgs.testers.runNixOSTest {
          name = "preserve-kanidm";
          requiredFeatures.kvm = true;
          nodes.machine = {
            imports = [ (kanidm.module job) ];
            virtualisation = {
              cores = 2;
              memorySize = 3072;
              diskSize = 4096;
              podman.enable = true;
              vlans = [ ];
            };
            environment.systemPackages = [
              pkgs.restic
              pkgs.skopeo
              pkgs.jq
              pkgs.openssl
            ];
            systemd.tmpfiles.rules = [
              "d /exports/identity 0700 root root -"
              "d ${retained.guestPath} ${retained.mode} ${toString retained.uid} ${toString retained.gid} -"
            ];
          };
          testScript = ''
            import json

            cli = "${config.packages.preserve}/bin/preserve --inventory ${inventory} --json"
            data = "${retained.guestPath}"
            unit = "restic-backups-${restic.name job}.service"
            writer = "restic --no-cache -r /vault --password-file /root/repository-key"
            reader = "restic --no-cache -r /vault --password-file /root/recovery-key"
            tags = "state=${state},copy=daily,target=vault,consistency=application,complete"

            def points():
                result = json.loads(machine.succeed(f"{cli} points ${state}"))
                return result["copies"][0]["points"]

            machine.wait_for_unit("multi-user.target")
            machine.succeed(
                "skopeo --insecure-policy copy --preserve-digests oci:${archive} containers-storage:docker.io/kanidm/server:${kanidm.version}",
                "install -dm700 /vault /exports /restore /receipts",
                "umask 077; openssl rand -hex 32 > /root/repository-key && openssl rand -hex 32 > /root/recovery-key",
                f"{writer} init",
                f"{writer} key add --new-password-file /root/recovery-key",
                "umask 077; ${kanidm.fixture} seed > ${credential}",
            )
            with subtest("raw database and partial stream never count as exports"):
                machine.fail(f"${kanidm.validate} {data}/kanidm.db")
                machine.succeed(f"systemctl start {unit}")
                first, = points()
                files = machine.succeed(f"{reader} ls {first['id']}").splitlines()
                assert "${path}/backup.json.gz" in files and not any(p.endswith("/kanidm.db") for p in files)
                assert first["producerVersion"] == "${kanidm.version}"
                assert first["capturedAt"] == int(machine.succeed("cat ${path}/capturedAt"))
                machine.succeed("head -c 100 ${path}/backup.json.gz > /root/truncated")
                machine.fail("${kanidm.validate} /root/truncated")
                machine.succeed("echo '{\"entries\":[{}]}' | gzip > /root/unrelated.gz")
                machine.fail("${kanidm.validate} /root/unrelated.gz")

            with subtest("failed native export cannot relabel a previous backup"):
                machine.succeed(
                    f"mv {data}/kanidm.db {data}/saved && echo corrupt > {data}/kanidm.db",
                    "sha256sum ${path}/* > /root/prior",
                )
                machine.fail(f"systemctl start {unit}")
                machine.succeed("sha256sum --check /root/prior", f"mv -f {data}/saved {data}/kanidm.db")
                assert points() == [first]

            machine.succeed(
                "${kanidm.fixture} change < ${credential}",
                f"{cli} backup ${state} daily",
            )
            machine.wait_until_succeeds(f"{reader} snapshots --json --tag {tags} | jq -e 'length == 2'")
            second, = [p for p in points() if p["id"] != first["id"]]
            machine.succeed(f"rm -rf {data} /root/.cache/restic ${path} && install -dm700 ${path}")

            with subtest("restore the older account and membership, not the replacement"):
                machine.fail(f"{cli} status")
                machine.succeed(
                    f"{cli} restore ${state} daily {first['id']} historical --execute",
                    "${kanidm.verify} /restore/historical",
                    f"{cli} rehearse ${state} daily {first['id']} older --execute",
                    f"{cli} status",
                )
                failure = machine.fail(f"{cli} rehearse ${state} daily {second['id']} changed --execute 2>&1")
                assert json.loads(failure) == {"error": "verification failed"}, failure
                evidence = json.loads(machine.succeed("cat /receipts/changed.json"))
                assert evidence["dataVerified"] and not evidence["applicationVerified"] and not evidence["success"]
                assert "unexpected membership" in machine.fail("${kanidm.verify} /restore/changed 2>&1")
                machine.succeed(f"{cli} verify changed")
                machine.fail(f"{cli} status")

            with subtest("native-only discovery, independent key and clean scratch"):
                machine.succeed("rm -rf /root/repository-key /restore /receipts /root/.cache/restic")
                snapshots = json.loads(machine.succeed(f"{reader} snapshots --json --tag {tags}"))
                def captured_at(snapshot):
                    tag, = [t for t in snapshot["tags"] if t.startswith("capturedAt=")]
                    return int(tag.removeprefix("capturedAt="))

                old = min(snapshots, key=captured_at)
                assert old["id"] == first["id"] and "version=${kanidm.version}" in old["tags"]
                assert old["paths"] == ["${path}"]
                machine.succeed(
                    "mkdir -m700 /native",
                    f"{reader} restore {old['id']}:${path} --target /native",
                    "${kanidm.validate} /native/backup.json.gz",
                    "${kanidm.verify} /native",
                    "test -z \"$(podman ps -aq)\"",
                )
          '';
        };
      in
      {
        checks.preserve-kanidm = test // {
          meta = test.meta // {
            hestia.group = "${system}-preserve-kanidm-runtime";
          };
        };
      }
    );
}
