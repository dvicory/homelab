{ config, lib, ... }:
let
  inherit (config.fleet) preserve;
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
        restic = preserve.restic { inherit pkgs; };
        plan =
          path:
          preserve.compile {
            states."private/files" = {
              source = {
                inherit path;
                subpath = "selected";
              };
              policy = "daily";
              enabled = true;
              consistency = "live";
            };
            policies.daily.copies.repository = {
              target = "vault";
              maxAge = 86400;
            };
            targets.vault = {
              backend = "restic";
              domain = "lab";
              path = "/repository";
              passwordFile = "/run/key";
              schedule = "*-*-* *:*:00/15";
            };
            inherit (restic) operations;
            scratch = "/restore";
            receipts = "/receipts";
          };
        original = plan "/source";
        moved = plan "/moved";
        module = compiled: restic.module (lib.head compiled.jobs);
        unit = "restic-backups-${restic.name (lib.head original.jobs)}";
        inventory = pkgs.writeText "restic-inventory.json" (builtins.toJSON moved.inventory);
        cli = config.packages.preserve;
        common = {
          system.stateVersion = "26.05";
          virtualisation = {
            cores = 2;
            memorySize = 2048;
            restrictNetwork = true;
          };
          environment.systemPackages = [
            pkgs.restic
            pkgs.jq
          ];
        };
        test = pkgs.testers.runNixOSTest {
          name = "preserve-restic";
          requiredFeatures.kvm = true;
          nodes.recovery = common;
          nodes.machine = { config, ... }: {
            imports = [ common ];
            config = lib.mkMerge [
              (lib.mkIf (!config.isSpecialisation) (module original))
              (lib.mkIf config.isSpecialisation (module moved))
              {
                specialisation.moved.configuration = { };
                virtualisation.additionalPaths = [
                  inventory
                  cli
                ];
                # Arm the generated timer only after creating the disposable repository.
                systemd.timers.${unit} = {
                  wantedBy = lib.mkForce [ ];
                  timerConfig.AccuracySec = "1s";
                };
              }
            ];
          };
          testScript = ''
            import json

            machine.wait_for_unit("multi-user.target")
            cli = "${cli}/bin/preserve --inventory ${inventory} --json "
            native = "restic --no-cache -r /repository -p /run/key "
            unit = "${unit}"
            labels = "state=private/files,copy=repository,target=vault,consistency=live"

            def points():
                return json.loads(machine.succeed(cli + "points private/files"))["copies"][0]["points"]

            def check_tree(node, dest):
                node.succeed(
                    f"test $(cat {dest}/docs/data) = first",
                    f"test $(stat -c %u:%g:%a {dest}/docs/data) = 1234:2345:640",
                    f"test $(stat -c %a {dest}/docs) = 750",
                    f"test $(readlink {dest}/link) = docs/data",
                    f"test -p {dest}/docs/pipe",
                    f"test -p {dest}/pipe",
                    f"test $(find {dest} -mindepth 1 | wc -l) = 5",
                )

            machine.fail("command -v preserve")
            machine.succeed(
                "umask 077; head -c32 /dev/urandom | base64 >/run/key",
                "mkdir -m700 /restore /receipts /moved",
                "mkdir -p /source/selected/docs; chmod 750 /source/selected/docs",
                "echo first >/source/selected/docs/data; chmod 640 /source/selected/docs/data; chown 1234:2345 /source/selected/docs/data",
                "mkfifo -m 600 /source/selected/pipe /source/selected/docs/pipe",
                "ln -s docs/data /source/selected/link; echo excluded >/source/sibling",
                native + "init",
            )
            assert points() == []
            assert json.loads(machine.fail(cli + "status"))["copies"][0]["status"] == "empty"
            machine.succeed("mv /run/key /run/hidden")
            assert json.loads(machine.fail(cli + "points private/files"))["copies"][0]["status"] == "unavailable"
            machine.succeed("mv /run/hidden /run/key")

            # Exercise old data delivered now and a clock-skewed capture using
            # native timestamps, in a catalog separate from the timer proof.
            machine.succeed("mkdir /moved/selected")
            for year in (2001, 2099):
                machine.succeed(native + f"backup --time '{year}-01-01 00:00:00' --tag {labels},complete,scope=${(lib.head moved.jobs).recoveryScope},completedAt=$(date +%s) /moved/selected >/dev/null")
                report = json.loads(machine.fail(cli + "status 2>/dev/null"))["copies"][0]
                if year == 2001:
                    assert report["status"] == "stale"
                    delayed, = report["points"]
                    assert delayed["completedAt"] - delayed["capturedAt"] > 86400
                else:
                    assert report["status"] == "unknown" and report["age"] is None
                    assert any(p["capturedAt"] > p["completedAt"] for p in report["points"])
            machine.succeed("rmdir /moved/selected; mv /repository /clock-fixture", native + "init")

            # A failed run may have left an ordinary snapshot without the success tag.
            machine.succeed(native + f"backup --tag {labels} /source/selected >/dev/null")
            assert points() == []
            machine.succeed(f"systemctl start {unit}.timer")
            machine.wait_until_succeeds(f"systemctl is-failed -q {unit} || " + native + f"snapshots --json --tag {labels},complete | jq -e 'length == 1' >/dev/null", timeout=90)
            machine.succeed(f"test $(systemctl show -p Result --value {unit}) = success")
            machine.succeed(f"systemctl stop {unit}.timer")
            old, = points()
            first = old["id"]
            assert old["scope"] == "/source/selected" and old["completedAt"] >= old["capturedAt"]
            contents = machine.succeed(native + f"ls {first}").splitlines()
            assert "/source/selected/docs/data" in contents and "/source/sibling" not in contents
            machine.succeed("/run/current-system/specialisation/moved/bin/switch-to-configuration test")
            machine.succeed("mv /source/selected /moved; echo second >/moved/selected/docs/data")
            machine.succeed("mkdir /moved/selected/child; mount --bind /source /moved/selected/child")
            machine.fail(cli + "backup private/files repository")
            failed = json.loads(machine.fail(cli + "status"))["copies"][0]
            assert failed["status"] == "failed" and failed["points"] == [old]
            machine.succeed("umount /moved/selected/child; rmdir /moved/selected/child")
            machine.succeed(cli + "backup private/files repository", cli + "status")
            versions = {p["scope"]: p for p in points()}
            assert versions["/source/selected"] == old
            second = versions["/moved/selected"]["id"]
            assert machine.succeed(native + f"dump {second} /moved/selected/docs/data").strip() == "second"

            restore = cli + f"restore private/files repository {first} "
            machine.succeed(restore + "one", "test ! -e /restore/one && test ! -e /receipts/one.json")
            machine.succeed(restore + "raced", "mkdir /restore/raced; echo retained >/restore/raced/file")
            machine.fail(restore + "raced --execute", restore + "../source --execute")
            machine.succeed("test $(cat /restore/raced/file) = retained")
            # A bind of a *child* is invisible to canonical path checks alone.
            machine.succeed("mkdir -m700 /moved/private; mount --bind /moved/private /restore")
            machine.fail(restore + "alias --execute")
            machine.succeed("test ! -e /moved/private/alias && test ! -e /receipts/alias.json", "umount /restore")
            machine.succeed(restore + "one --execute", cli + "verify one")
            machine.succeed("test $(stat -c %a /receipts/one.json) = 600")
            machine.succeed(cli + f"rehearse private/files repository {first} two --execute")
            def last_success():
                return json.loads(machine.succeed(cli + "status"))["copies"][0]["rehearsal"]["lastSuccess"]

            assert last_success() is None  # Historical recovery did not exercise /moved.
            machine.succeed(cli + f"rehearse private/files repository {second} current --execute")
            assert last_success()
            machine.succeed("mv /repository /saved", native + "init")
            empty = json.loads(machine.fail(cli + "status"))["copies"][0]
            assert empty["status"] == "empty" and empty["rehearsal"]["lastSuccess"] is None
            machine.succeed(cli + "backup private/files repository")
            assert last_success() is None  # Same path, new repository.
            machine.succeed("mv /repository /replacement", "mv /saved /repository")
            check_tree(machine, "/restore/one")
            check_tree(machine, "/restore/two")
            machine.succeed("chmod 1600 /restore/current/docs/pipe")
            machine.fail(cli + "verify current")
            machine.succeed("rm /restore/current/docs/pipe")
            machine.fail(cli + "verify current")
            machine.succeed("touch /restore/current/docs/pipe")
            machine.fail(cli + "verify current")
            machine.succeed("rm /restore/current/docs/pipe; mkfifo -m 600 /restore/current/docs/pipe",
                            cli + "verify current")
            machine.succeed("chmod 644 /restore/one/docs/data; echo third >/restore/two/docs/data")
            machine.fail(cli + "verify one", cli + "verify two")
            machine.succeed("test $(cat /moved/selected/docs/data) = second && test $(cat /source/sibling) = excluded")
            assert {p["id"] for p in points()} == {first, second}

            # Supply a separate recovery key and the encrypted repository, not the writer's environment.
            machine.succeed(
                "umask 077; head -c32 /dev/urandom | base64 >/tmp/shared/recovery-key",
                native + "key add --new-password-file /tmp/shared/recovery-key",
                "tar -C / -cf /tmp/shared/repository.tar repository",
            )
            machine.shutdown()
            recovery.wait_for_unit("multi-user.target")
            recovery.fail("command -v preserve")
            recovery.succeed(
                "test ! -e /source && test ! -e /moved && test ! -e /run/key",
                "tar -C / -xf /tmp/shared/repository.tar; install -m600 /tmp/shared/recovery-key /run/recovery-key",
                "mkdir -m700 /scratch",
                "mount --bind /repository /repository && mount -o remount,bind,ro /repository",
            )
            recovery.fail("touch /repository/unauthorized-write")
            read = "restic --no-cache --no-lock -r /repository -p /run/recovery-key "
            snapshots = json.loads(recovery.succeed(read + f"snapshots --json --tag {labels},complete"))
            prior, = [s for s in snapshots if s["paths"] == ["/source/selected"]]
            assert prior["id"] == first
            recovery.succeed(read + f"restore {prior['id']}:{prior['paths'][0]} --target /scratch --verify")
            check_tree(recovery, "/scratch")
          '';
        };
      in
      {
        checks.preserve-restic = test // {
          meta = test.meta // {
            hestia.group = "${system}-preserve-restic";
          };
        };
      }
    );
}
