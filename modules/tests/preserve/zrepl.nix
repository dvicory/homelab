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
        state = "household/home";
        source = {
          path = "/source";
          dataset = "source/home";
        };
        scratch = "/restore";
        scratchDataset = "receiver/scratch";
        domain = "lab";
        declaration = {
          inherit scratch;
          receipts = "/receipts";
          states.${state} = {
            inherit source;
            enabled = true;
            policy = "critical";
            consistency = "filesystem";
          };
          policies.critical.copies = {
            local = {
              target = "here";
              maxAge = 86400;
            };
            replica = {
              target = "vault";
              maxAge = 86400;
            };
            private = {
              target = "repository";
              maxAge = 86400;
              subpath = "private";
            };
          };
          targets = {
            here = source // {
              inherit domain;
              backend = "zrepl";
              schedule = "daily";
              keep = 4;
            };
            vault = {
              inherit domain;
              backend = "zrepl";
              path = "/archive";
              dataset = "receiver/copies";
              keep = 8;
              bandwidth = "4 MiB";
            };
            repository = {
              inherit domain;
              backend = "restic";
              path = "/repo";
              passwordFile = "/run/key";
              schedule = "daily";
            };
          };
        };
        plan = preserve.compile (declaration // { inherit (zrepl) operations; });
        renderer =
          inventory:
          preserve.zrepl {
            inherit pkgs scratch scratchDataset;
            inherit (inventory) protectedDatasets;
          };
        zrepl = renderer plan.inventory;
        module = zrepl.module plan.jobs;
        rejected =
          delta:
          let
            changed = preserve.compile (lib.recursiveUpdate declaration delta);
          in
          !(builtins.tryEval ((renderer changed.inventory).module changed.jobs)).success;
        inventory = pkgs.writeText "home.json" (builtins.toJSON plan.inventory);
        capture = zrepl.name (builtins.head plan.jobs);
        reader = zrepl.reader (lib.findFirst (job: job.copy == "private") null plan.jobs);
        package = config.packages.preserve;
        cli = "${package}/bin/preserve --inventory ${inventory} --json";
        test = pkgs.testers.runNixOSTest {
          name = "preserve-zrepl";
          nodes.machine =
            { config, ... }:
            {
              imports = [ module ];
              networking.hostId = "7a3f9c21";
              boot.supportedFilesystems = [ "zfs" ];
              boot.kernelModules = [ "zfs" ];
              boot.zfs.forceImportRoot = false;
              virtualisation = {
                cores = 2;
                memorySize = 4096;
                emptyDiskImages = [
                  4096
                  4096
                ];
                additionalPaths = [
                  inventory
                  package
                ];
              };
              environment.systemPackages = [
                config.boot.zfs.package
                pkgs.acl
                pkgs.attr
                pkgs.restic
                pkgs.util-linux
                pkgs.procps
              ];
              # Pause precisely between the real native prepare and backup commands.
              systemd.services.${reader}.preStart = lib.mkAfter ''
                if test -f /run/pause; then
                  touch /run/held
                  while test -f /run/pause; do sleep 0.1; done
                fi
              '';
            };
          testScript = ''
            import json

            machine.start()
            machine.wait_for_unit("multi-user.target")
            sh = machine.succeed
            wait = machine.wait_until_succeeds
            cli = "${cli} "
            unit = "${capture}"
            reader = "${reader}"
            view = "/run/" + reader + "/view"
            src = "source/home"
            dst = "receiver/copies/source/home"
            repo = "restic --no-cache -r /repo -p /run/key "

            def listing(fs):
                rows = sh(f"zfs list -Hpd 1 -t snapshot -o name,guid {fs}")
                return dict(row.split() for row in rows.splitlines())

            def report(command="points ${state}", failed=False):
                rc, out = machine.execute(cli + command + " 2>/dev/null")
                assert (rc != 0) == failed, (rc, out)
                return {c["copy"]: c for c in json.loads(out)["copies"]}

            def restart_pull():
                sh("systemctl restart zrepl")
                wait("zrepl signal wakeup ${capture}-pull")

            def oracle(path):
                return sh(f"set -e; cd {path}; sha256sum private/file sparse; "
                          "stat -c '%u:%g:%a:%h:%s' private private/file; "
                          "test private/file -ef hard; readlink relative; "
                          "getfacl -cn private/file; getfattr -n user.fixture --only-values private/file; "
                          "test $(stat -c %b sparse) -lt 1024; test ! -e child/secret; test ! -e added")

            sh("! command -v preserve", "zrepl configcheck", "modprobe zfs",
               "zpool create -O mountpoint=none source /dev/vdb",
               "zpool create -O mountpoint=none receiver /dev/vdc",
               "zfs create -o mountpoint=/source -o xattr=sa -o acltype=posix source/home",
               "zfs create -o canmount=off receiver/copies",
               "zfs create -o mountpoint=/restore receiver/scratch",
               "mkdir /archive /receipts; chmod 700 /restore /receipts",
               "umask 077; head -c 32 /dev/urandom | base64 > /run/key", repo + "init",
               "set -e; cd /source; mkdir -m750 private; echo old > private/file; echo excluded > sibling; "
               "ln -s private/file relative; ln private/file hard; chown 1234:1234 private/file; "
               "chmod 640 private/file; setfacl -m u:2345:r private/file; "
               "setfattr -n user.fixture -v preserved private/file; truncate -s 32M sparse; "
               "dd if=/dev/urandom of=sparse bs=4k count=8 conv=notrunc status=none")
            expected = oracle("/source")
            sh("zfs create source/home/child", "echo hidden > /source/child/secret")
            wait("zrepl status --mode raw >/dev/null")
            with subtest("A native timer, one snapshot and a narrowed read-only consumer"):
                sh("touch /run/pause", f"systemctl stop {unit}.timer",
                   f"mkdir /run/systemd/system/{unit}.timer.d",
                   f"printf '[Timer]\\nOnActiveSec=1s\\n' > /run/systemd/system/{unit}.timer.d/once.conf",
                   "systemctl daemon-reload", f"systemctl start {unit}.timer")
                wait("test -e /run/held")
                old, = listing(src).keys()
                guid = listing(src)[old]
                suffix = old.split('@')[1]
                sh(f"zfs hold independent {old}", f"test $(cat {view}/file) = old",
                   f"test ! -e {view}/sibling", "echo new > /source/private/file; touch /source/added")
                machine.fail(f"touch {view}/forbidden")
                sh("rm /run/pause /run/held")
                wait(f"test $(systemctl show {unit} -p ActiveState --value) = inactive")
                wait(f"zfs list -t snapshot {dst}@{suffix}")
                assert listing(dst) == {dst + '@' + suffix: guid}
                machine.fail(f"zfs list {dst}/child", f"mountpoint {view}")
                sh(f"zfs holds -H {old} | grep independent", f"zfs release independent {old}")
                copies = report()
                assert set(copies) == {"local", "replica", "private"}
                assert {p["guid"] for c in copies.values() for p in c["points"]} == {guid}
                assert all(len(c["points"]) == 1 for c in copies.values())
                first = copies["replica"]["points"][0]
                assert first["completedAt"] is None
                point = copies["private"]["points"][0]
                assert first["capturedAt"] == point["capturedAt"]
                assert "sibling" not in sh(repo + "ls " + point["id"])
                sh(cli + "restore ${state} private " + point["id"] + " private --execute",
                   "test $(cat /restore/private/file) = old", "test ! -e /restore/private/sibling")
                machine.fail(f"systemctl start {reader}")
                assert report()["private"]["points"] == [point]

            with subtest("Refuse a capture behind the retained clock without pruning"):
                future = old[:-32] + "9" * 32
                sh(f"zfs snapshot {future}")
                machine.fail(f"systemctl start {unit}")
                failed = report("status", failed=True)
                assert failed["local"]["status"] == "failed"
                assert any(p["id"] == guid and p["usable"] for p in failed["local"]["points"])
                assert failed["replica"]["status"] == "ok"
                assert set(listing(src)) == {old, future} and listing(dst) == {dst + '@' + suffix: guid}
                sh(f"zfs destroy {future}", f"systemctl reset-failed {unit}")

            with subtest("Cancelling the consumer releases only its own hold and view"):
                sh("touch /run/pause", cli + "backup ${state} local")
                wait("test -e /run/held")
                newer, = set(listing(src)) - {old}
                assert old < newer
                sh(f"zfs hold independent {newer}", f"zfs holds -H {newer} | grep reader-",
                   f"systemctl stop {reader}", "rm /run/pause /run/held")
                machine.fail(f"mountpoint {view}", f"zfs holds -H {newer} | grep reader-")
                sh(f"zfs holds -H {newer} | grep independent", f"zfs release independent {newer}")
                wait(f"zfs list -t snapshot {dst}@{newer.split('@')[1]}")
                history = listing(dst)
                assert len(history) == 2 and set(history.values()) == set(listing(src).values())
                assert report()["private"]["points"] == [point]
                # This local transport shares root authority. A disposable probe
                # shows why even receiver-initiated pulls earn no deletion isolation.
                sh("test $(systemctl show zrepl -p MainPID --value) -gt 0",
                   "test $(ps -o uid= -p $(systemctl show zrepl -p MainPID --value)) = 0",
                   f"zfs snapshot {dst}@authority-probe", f"zfs set test:admin=yes {dst}@authority-probe",
                   f"zfs destroy {dst}@authority-probe")

            with subtest("Interrupt a real resumable receive, not a simulated error"):
                used = int(sh("zfs get -Hp -o value used receiver"))
                sh("dd if=/dev/urandom of=/source/partial bs=1M count=48 status=none",
                   "touch /run/pause", f"systemctl start --no-block {unit}")
                wait("test -e /run/held")
                wait(f"zpool sync receiver; test $(zfs get -Hp -o value used receiver) -gt {used + 4194304}")
                sh("systemctl stop zrepl")
                assert sh(f"zfs get -H -o value receive_resume_token {dst}").strip() != "-"
                # Remove the held view after prepare. The empty backing directory
                # must not become a fresh tagged point, even if Restic exits zero.
                sh(f"umount {view}", "rm /run/pause /run/held")
                wait(f"systemctl is-failed {reader}")
                status = report("status", failed=True)
                assert status["local"]["status"] == "ok" and status["private"]["status"] == "failed"
                assert status["replica"]["status"] == "failed"
                assert {p["id"] for p in status["replica"]["points"]} == set(history.values())
                interrupted = report()
                assert interrupted["private"]["points"] == [point]
                assert len(interrupted["local"]["points"]) == 3
                assert {p["id"] for p in interrupted["replica"]["points"]} == set(history.values())
                assert listing(dst) == history
                restart_pull()
                wait(f"test $(zfs list -Hd 1 -t snapshot -o name {dst} | wc -l) = 3")
                assert set(listing(dst).values()) == set(listing(src).values())
                assert sh(f"zfs get -H -o value receive_resume_token {dst}").strip() == "-"
                sh("systemctl stop zrepl", "zpool export source", "mkdir -p /source")
                machine.fail("zpool list source")

            with subtest("Exact recovery despite local loss; native refusal and independent recovery"):
                retained = listing(dst)
                for command in ("points ${state}", "status"):
                    observed = report(command, failed=True)
                    assert observed["local"]["status"] == "unavailable"
                    assert observed["replica"]["status"] == "ok"
                    assert first["usable"] and first in observed["replica"]["points"]
                restore = cli + f"restore ${state} replica {guid} "
                sh(restore + "occupied", "zfs create -o mountpoint=none receiver/scratch/occupied")
                machine.fail(restore + "occupied --execute")
                sh("zfs set canmount=noauto receiver/scratch")
                machine.fail(restore + "unsafe --execute", "zfs list receiver/scratch/unsafe")
                sh("zfs set canmount=on receiver/scratch", "zfs set sharenfs=on receiver/scratch")
                machine.fail(restore + "share --execute", "zfs list receiver/scratch/share")
                sh("zfs set sharenfs=off receiver/scratch", "zfs create -o mountpoint=/alias receiver/alias",
                   "chmod 700 /alias", "mount --bind /alias /restore")
                machine.fail(restore + "alias --execute", "zfs list receiver/scratch/alias")
                sh("umount /restore", restore + "older --execute", cli + "verify older")
                assert oracle("/restore/older") == expected
                sh("echo tampered > /restore/older/private/file")
                machine.fail(cli + "verify older")
                sh(cli + f"rehearse ${state} replica {guid} repeated --execute")
                assert oracle("/restore/repeated") == expected
                # Native guide: locate the retained GUID, not the sender's name
                # or a Preserve receipt. No properties or descendants are sent.
                snap, native_guid = sh(f"zfs list -Hpd 1 -s createtxg -t snapshot -o name,guid {dst}").splitlines()[0].split()
                assert native_guid == guid
                sh(f"set -o pipefail; zfs send {snap} | zfs receive -u "
                   "-o mountpoint=/restore/native -o canmount=noauto -o sharenfs=off -o sharesmb=off "
                   "-o exec=off -o devices=off -o setuid=off -o acltype=posix -o xattr=sa "
                   "-o atime=off receiver/scratch/native", "zfs mount receiver/scratch/native")
                assert list(listing("receiver/scratch/native").values()) == [native_guid]
                assert oracle("/restore/native") == expected
                assert listing(dst) == retained
          '';
        };
      in
      {
        checks.preserve-zrepl-config =
          let
            inherit (module.services.zrepl.settings) jobs;
            byType = type: lib.findSingle (entry: entry.type == type) null null;
            source = byType "source" jobs;
            pull = byType "pull" jobs;
            retains =
              rules: count:
              let
                recent = byType "last_n" rules;
                unrelated = byType "regex" rules;
              in
              recent.count == count && unrelated.negate && unrelated.regex == recent.regex;
          in
          assert source.filesystems == { "source/home" = true; };
          assert pull.root_fs == "receiver/copies" && pull.interval == "manual";
          assert module.systemd.timers.${capture}.timerConfig.OnCalendar == "daily";
          assert lib.any (rule: rule.type == "not_replicated") pull.pruning.keep_sender;
          assert retains pull.pruning.keep_sender 4 && retains pull.pruning.keep_receiver 8;
          assert lib.unique (map (job: job.domain) plan.jobs) == [ "lab" ];
          assert rejected { states.${state}.source.subpath = "private"; };
          assert rejected { states.${state}.source.dataset = "source/home<"; };
          assert rejected { policies.critical.copies.local.subpath = "private"; };
          assert rejected { policies.critical.copies.private.subpath = "../sibling"; };
          assert rejected { targets.vault.keep = 0; };
          assert rejected { targets.vault.dataset = scratchDataset; };
          pkgs.runCommand "preserve-zrepl-config" { } ''
            ${lib.getExe pkgs.zrepl} --config ${
              (pkgs.formats.yaml { }).generate "zrepl.yml" module.services.zrepl.settings
            } configcheck
            touch "$out"
          '';
        checks.preserve-zrepl = test // {
          meta = test.meta // {
            hestia.group = "${system}-preserve-zrepl";
          };
        };
      }
    );
}
