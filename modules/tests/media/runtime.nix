# Real pinned media services and producer jobs, on an owned Docker Linux volume.
# No live data/secrets; Kubernetes RBAC and Incus/MergerFS remain separate gates.
{ config, lib, ... }:
let
  scenarios = [
    "configuration"
    "authentication"
    "playback"
    "recovery"
  ];
  suite = "media-live";
in
{
  den.aspects.tests.${suite}.verification.clusterSuites = [ suite ];
  perSystem =
    { pkgs, system, ... }:
    let
      python = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
      # Freeze both sides of the old API/image pair independently of this checkout.
      oldHomelab = builtins.fetchTree {
        type = "github";
        owner = "dvicory";
        repo = "homelab";
        rev = "90920bac376c6640478c1c45feaf6afa2c1c3900";
        narHash = "sha256-2KHmKX0smBDl3Pk554o30z44RxN2sAP1yX5gPvImSBM=";
      };
      mediaFor =
        clusterName: definition:
        let
          cluster = definition // {
            routes = config.flake.clusterRoutes.${clusterName}.routes;
          };
          compute =
            config.den.hosts.${cluster.hostSystem}.${cluster.hostName}.settings.virtualization.compute;
          computeResources = {
            inherit (compute) accelerator instance retainedPaths;
            inherit (config.flake.clusterResources.${clusterName}) mediaPaths;
          };
          fixtureCluster = lib.recursiveUpdate cluster {
            settings.kubernetes.services.jellyfin.administrator = "Jellyfin Admin";
          };
          configurationFor =
            targetCluster:
            let
              args = {
                cluster = targetCluster;
                routes = targetCluster.routes;
                inherit computeResources;
              };
              media = config.den.aspects.kubernetes.services.media;
            in
            (media.configuration.k8s-manifests (
              args // (media.k8s-manifests args)._module.args
            )).applications.media-configuration.objects;
          jellyfinApplications =
            (config.den.aspects.kubernetes.services.jellyfin."k8s-manifests" {
              cluster = fixtureCluster;
              routes = fixtureCluster.routes;
              inherit computeResources;
            }).applications;
          objectFor =
            kind: name: objects:
            lib.findFirst (
              object: object.kind == kind && object.metadata.name == name
            ) (throw "Missing native media fixture ${kind}/${name}") objects;
          # Package the routed media workloads, not every application in the
          # cluster. The test independently requires its expected admin routes.
          mediaRoutes = lib.filterAttrs (_: route: route.namespace == "media") cluster.routes;
          manifests = ../../../generated/manifests + "/${clusterName}";
          fixture = pkgs.writeText "media-native-fixture.json" (
            builtins.toJSON {
              manifests = "${source}/generated/manifests/${clusterName}";
              jellyfinPod =
                (objectFor "Deployment" "jellyfin" jellyfinApplications.jellyfin.objects).spec.template.spec;
              jellarrPod =
                (objectFor "Job" "jellyfin-configuration" jellyfinApplications.jellyfin-configuration.objects)
                .spec.template.spec;
              jellarrData =
                (objectFor "ConfigMap" "jellarr-configuration" jellyfinApplications.jellyfin-configuration.objects)
                .data;
              configuration =
                (objectFor "ConfigMap" "media-configuration" (configurationFor fixtureCluster)).data;
              changedAdministratorConfiguration =
                (objectFor "ConfigMap" "media-configuration" (
                  configurationFor (
                    lib.recursiveUpdate fixtureCluster {
                      settings.kubernetes.services.jellyfin.administrator = "Another Administrator";
                    }
                  )
                )).data;
              # Fresh onboarding must not depend on production's publication phase.
              seerrPhases = lib.genAttrs [ "initial" "ready" ] (
                phase:
                objectFor "Job" "media-config-seerr" (
                  configurationFor (
                    lib.recursiveUpdate fixtureCluster {
                      settings.kubernetes.services.seerr.phase = phase;
                    }
                  )
                )
              );
            }
          );
          source = lib.fileset.toSource {
            root = ../../..;
            fileset = lib.fileset.unions (
              [
                ./media-live-acceptance.py
                ./media_request.py
                ./media_catalog.py
                ../../../assets/media-policy/source.json
                ../../../assets/media-policy/required-formats.json
                (manifests + "/media-configuration")
                (manifests + "/media-acquisition")
              ]
              ++ lib.concatLists (
                lib.mapAttrsToList (
                  name: route:
                  [ (manifests + "/${route.service}") ]
                  ++ lib.optionals (route.auth == "admin-gateway") [
                    (manifests + "/identity-gateway/HTTPRoute-${name}.yaml")
                    (manifests + "/identity-gateway/SecurityPolicy-${name}-admin.yaml")
                  ]
                ) mediaRoutes
              )
            );
          };
        in
        {
          media-live-acceptance = pkgs.writeShellApplication {
            passthru = {
              verificationKind = "native";
              executions = lib.optionals (system == "x86_64-linux") (
                map (scenario: {
                  inherit scenario;
                  arguments = [
                    "--docker-host"
                    "unix:///var/run/docker.sock"
                    "--platform"
                    "linux/amd64"
                    "--scenario"
                    scenario
                  ];
                  timeoutSeconds = 2700;
                  requirements.docker = true;
                  cleanupPrefix = "homelab-media-live-";
                }) scenarios
              );
            };
            name = "media-live-acceptance";
            runtimeInputs = [
              python
              pkgs.docker-client
              pkgs.openssl
            ];
            text = ''
              exec python ${source}/modules/tests/media/media-live-acceptance.py --fixture ${fixture} --seerr-baseline ${oldHomelab} "$@"
            '';
          };
        };
    in
    {
      checks.media-producer-exit =
        pkgs.runCommand "media-producer-exit" { nativeBuildInputs = [ python ]; }
          ''
            python - ${./media-live-acceptance.py} <<'PY'
            import contextlib, io, re, runpy, subprocess, sys
            acceptance = runpy.run_path(sys.argv[1])
            parse = acceptance["parse_args"]
            args = ["--docker-host", "unix:///fixture", "--fixture", "fixture", "--seerr-baseline", "baseline"]
            assert parse(args).scenario is None
            assert list(acceptance["SCENARIOS"]) == ${builtins.toJSON scenarios}
            for scenario in acceptance["SCENARIOS"]:
                assert parse([*args, "--scenario", scenario]).scenario == scenario
            for extra in (["--scenario"], ["--scenario", "unknown"]):
                with contextlib.redirect_stderr(io.StringIO()):
                    try:
                        parse([*args, *extra])
                    except SystemExit as error:
                        assert error.code == 2
                    else:
                        raise AssertionError("invalid scenario fell back to full acceptance")
            health = acceptance["require_health"]
            issues = [{"source": "DownloadClientCheck", "type": "warning"}]
            current = 'radarr_system_health_issues{type="warning",source="DownloadClientCheck"} 1'
            stale = 'radarr_system_health_issues{source="IndexerStatusCheck",type="error"} 1'
            healthy = 'radarr_system_health_issues{source="",type=""} 0'
            health("radarr", [current, stale.replace("radarr_", "sonarr_")], issues)
            health("radarr", [healthy], [])
            for extra in (stale, current, healthy):
                acceptance["rejected"](lambda: health("radarr", [current, extra], issues), "surplus health sample")
            acceptance["rejected"](lambda: health("radarr", [healthy, stale], []), "cleared health issue")
            difference = acceptance["state_difference"]
            assert difference({"id": 1}, {"id": 1}) == []
            assert difference({"id": 1}, {"id": 2}) == [
                {"path": ["id"], "before": 1, "after": 2}
            ]
            assert difference({"optional": None}, {}) == [
                {"path": ["optional"], "before": None, "after": "missing"}
            ]
            redacted = difference(
                {"fields": [{"value": "synthetic-secret-before"}]},
                {"fields": [{"value": "synthetic-secret-after"}]},
            )
            assert redacted == [{"path": ["fields", "0", "value"], "before": "str", "after": "str"}]
            assert len(difference(list(range(100)), list(range(1, 101)))) == 16
            stable = acceptance["stable_disabled_prefix"]
            disabled = lambda identity: {"quality": {"id": identity}, "allowed": False, "items": []}
            enabled = lambda identity: {"quality": {"id": identity}, "allowed": True, "items": []}
            items = [disabled(31), disabled(0), enabled(3), enabled(7), disabled(19)]
            canonical = stable(items)
            assert stable([items[1], items[0], *items[2:]]) == canonical, "disabled-only prefix order is not a policy change"
            reversed_enabled = acceptance["deepcopy"](items)
            reversed_enabled[2:4] = reversed(reversed_enabled[2:4])
            assert stable(reversed_enabled) != canonical, "enabled quality priority must remain semantic"
            admitted = acceptance["deepcopy"](items)
            admitted[0]["allowed"] = True
            assert stable(admitted) != canonical, "newly admitted UHD must not be normalized away"
            assert stable([*items, disabled(31)]) != canonical, "duplicate qualities must remain visible"
            group = {"id": 1000, "allowed": False, "items": [disabled(15), disabled(3)]}
            grouped = [group, disabled(31), disabled(0)]
            assert stable(grouped) == grouped, "disabled groups and their membership/order are not incidental leaves"
            moved_later = [*items[:2], items[4], *items[2:4]]
            assert stable(moved_later) != canonical, "a disabled node crossing the enabled boundary must remain visible"
            # Replay the registry's pull-only failures, never a failed container.
            from unittest.mock import patch
            image = "example.invalid/app@sha256:" + "a" * 64
            missing = subprocess.CompletedProcess(["docker", "image", "inspect"], 1)
            cached = subprocess.CompletedProcess(["docker", "image", "inspect"], 0, stdout="linux/amd64")
            def pull_case(errors, expected, delays):
                pulls = [subprocess.CompletedProcess(["docker", "pull"], int(bool(e)), stderr=e) for e in errors]
                verified = [] if expected else [cached]
                with patch("subprocess.run", side_effect=[missing, *pulls, *verified]) as run, patch("time.sleep") as pause:
                    try:
                        acceptance["ensure_image"](("docker",), {}, image, "linux/amd64")
                    except AssertionError as error:
                        assert expected and expected in str(error)
                    else:
                        assert not expected
                    assert [call.args[0][1] for call in run.call_args_list] == ["image"] + ["pull"] * len(errors) + ["image"] * len(verified)
                    assert [call.args[0] for call in pause.call_args_list] == delays
            throttled = "download failed after attempts=1: toomanyrequests: retry-after: 110.566µs"
            pull_case([throttled, ""], None, [2])
            pull_case(["unauthorized"], "image pull failed", [])
            pull_case([throttled] * 4, "still throttling", [2, 8, 20])
            primary = image.replace("example.invalid", "ghcr.io/linuxserver")
            mirror = primary.replace("ghcr.io", "docker.io")
            def acquire():
                return acceptance["prefetch_images"](("docker",), {}, [primary, primary], "linux/amd64")
            with patch("subprocess.run", side_effect=[missing, cached]):
                assert acquire() == {primary: mirror}
            limited = subprocess.CompletedProcess(["docker", "pull"], 1, stderr=throttled)
            pulled = subprocess.CompletedProcess(["docker", "pull"], 0)
            with patch("subprocess.run", side_effect=[missing, missing, limited, pulled, cached]) as run, patch("time.sleep"):
                assert acquire() == {primary: mirror}
                assert [call.args[0][-3:] for call in run.call_args_list if call.args[0][1] == "pull"] == [
                    ["--platform", "linux/amd64", primary], ["--platform", "linux/amd64", mirror]]
                assert "DOCKER_CONFIG" not in run.call_args_list[2].kwargs["env"]
                assert run.call_args_list[3].kwargs["env"]["DOCKER_CONFIG"]
            wrong = subprocess.CompletedProcess(["docker", "image", "inspect"], 0, stdout="linux/arm64")
            # A mixed-architecture legacy store can keep reporting its default
            # architecture after pulling the requested manifest successfully.
            with patch("subprocess.run", side_effect=[wrong, pulled, wrong]) as run:
                assert acceptance["ensure_image"](("docker",), {}, image, "linux/amd64", platform_inspect=False) == image
                assert run.call_args_list[1].args[0][-3:] == ["--platform", "linux/amd64", image]
                assert all("--platform" not in c.args[0] for c in run.call_args_list if c.args[0][1] == "image")
            denied = subprocess.CompletedProcess(["docker", "pull"], 1, stderr="unauthorized")
            for replies, failure in (([denied], "image pull failed"), ([limited, pulled, wrong], "unavailable")):
                with patch("subprocess.run", side_effect=[missing, missing, *replies]), patch("time.sleep"):
                    try:
                        acquire()
                    except AssertionError as error:
                        assert failure in str(error)
                    else:
                        raise AssertionError("unverified image was accepted")
            from threading import Barrier
            other = image.replace("example.invalid", "another.invalid")
            sibling = image.replace("/app", "/sibling")
            started = Barrier(2, timeout=5)
            def inspect(command, **kwargs):
                assert command[1:3] == ["image", "inspect"]
                if command[-1] != sibling:
                    started.wait()
                return subprocess.CompletedProcess(command, 0, stdout="linux/amd64")
            with patch("subprocess.run", side_effect=inspect) as run:
                prepared = acceptance["prefetch_images"](
                    ("docker",), {}, [image, image, sibling, other], "linux/amd64")
                assert set(prepared) == {image, sibling, other}
                assert sorted(call.args[0][-1] for call in run.call_args_list) == sorted(prepared)
            with patch("subprocess.run") as run:
                for invalid in ("registry/app:latest", "registry/app@sha256:deadbeef"):
                    try:
                        acceptance["prefetch_images"](("docker",), {}, [invalid], "linux/amd64")
                    except AssertionError as error:
                        assert "digest-pinned" in str(error)
                    else:
                        raise AssertionError("invalid image was accepted")
                run.assert_not_called()
            connected = acceptance["connected_to_api"]
            endpoint = "radarr.media.svc:7878"
            assert connected("sl local_address rem_address st\n0: 0100007F:C002 0200007F:1EC6 01", endpoint)
            assert not connected("0: 0100007F:1EC6 0200007F:C002 01\n1: 0100007F:C002 0200007F:1EC6 06", endpoint)
            wait_for_sab_error = acceptance["wait_for_sab_error"]
            def arr(app, path):
                return {"records": [
                    {"id": 3, "logger": "Git", "message": "denied"},
                    {"id": 2, "logger": "Sabnzbd", "message": "denied"},
                ]}
            assert wait_for_sab_error(arr, {"radarr": {}}, {"radarr": "denied"}) == "denied"
            for prior, expected in (({2: "denied"}, "denied"), ({}, "other")):
                with patch("time.monotonic", side_effect=[0, 11]):
                    try:
                        wait_for_sab_error(arr, {"radarr": prior}, {"radarr": expected})
                    except AssertionError as error:
                        assert "no new matching Arr rejection" in str(error)
                    else:
                        raise AssertionError("stale, unrelated or mismatched event proved a refusal")
            require_exit = acceptance["require_application_exit"]
            require_exit(0, False, "successful producer")
            require_exit(1, True, "refusing producer")
            for status in (0, 2, 124, 125, 126, 127, 134, 137, 143, -9):
                try:
                    require_exit(status, True, "refusing producer")
                except AssertionError:
                    continue
                raise AssertionError(f"exit {status} satisfied an application refusal")
            try:
                require_exit(1, False, "successful producer")
            except AssertionError:
                pass
            else:
                raise AssertionError("a failed producer satisfied success")
            require_container_exit = acceptance["require_container_exit"]
            diagnostic = (
                'docker: Error response from daemon: Get "https://registry.invalid/v2/": connection reset\n'
                "\x1b[31m::error::untrusted output\n" + "\u2603" * 3000
            )
            def completed(status):
                return subprocess.CompletedProcess(
                    ["docker", "run"], status,
                    stdout="unrelated-container-stdout", stderr=diagnostic,
                )

            result = completed(125)
            captured = io.StringIO()
            with contextlib.redirect_stderr(captured):
                try:
                    require_container_exit(result, False, "fixture")
                except AssertionError:
                    pass
                else:
                    raise AssertionError("Docker startup failure satisfied fixture success")
            output = captured.getvalue()
            assert "connection reset" in output and "https://registry.invalid/v2/" in output
            assert "unrelated-container-stdout" not in output
            assert len(output.encode()) <= 2200
            assert "\x1b" not in output and output.isascii()

            for name, status, failure in (
                ("fixture", 0, False),
                ("producer", 0, False),
                ("producer", 1, True),
                ("producer", 125, False),
            ):
                captured = io.StringIO()
                with contextlib.redirect_stderr(captured):
                    try:
                        require_container_exit(completed(status), failure, name)
                    except AssertionError:
                        assert status == 125 and name != "fixture"
                    else:
                        assert status != 125
                assert not captured.getvalue(), "successful setup or later producer emitted startup diagnostics"

            secret = "generated-owner-password"
            for name in ("jellyfin-provision", "jellarr-bootstrap"):
                result = subprocess.CompletedProcess(
                    ["docker", "run"], 134,
                    stdout="early-log " + "\u2603" * 3000
                        + f"\n/cache has insufficient free space\n{secret}\x1b[31m",
                    stderr=f"Unhandled exception\n{secret}\n",
                )
                captured = io.StringIO()
                with contextlib.redirect_stderr(captured):
                    try:
                        require_container_exit(result, False, name, diagnostic_secrets=(secret,))
                    except AssertionError as error:
                        assert "exit 134, expected 0" in str(error)
                    else:
                        raise AssertionError("bootstrap crash satisfied success")
                output = captured.getvalue()
                assert "/cache has insufficient free space" in output and "Unhandled exception" in output
                assert secret not in output and output.count("[redacted]") == 2
                assert "[truncated]" in output and "early-log" not in output
                assert len(output.encode()) <= 16600
                assert "\x1b" not in output and output.isascii()
                for status, failure in ((0, False), (1, True)):
                    captured = io.StringIO()
                    with contextlib.redirect_stderr(captured):
                        require_container_exit(completed(status), failure, name, diagnostic_secrets=(secret,))
                    assert not captured.getvalue(), "expected helper outcome emitted private output"
            failure_label = acceptance["failure_label"]
            secret = "synthetic-credential-must-not-appear"
            # Run the real worker without networking. Exercise multiple requests
            # including a response larger than a socket buffer, then a refusal.
            import base64, json
            with contextlib.ExitStack() as stack, patch("subprocess.Popen", wraps=subprocess.Popen) as started:
                exchange = acceptance["api_transport"](
                    stack, [sys.executable, "-u", "-c", acceptance["HTTP_WORKER"]], None)
                for size in (1, 500000, 2):
                    result = exchange(json.dumps({
                        "url": "data:text/plain," + "a" * size, "method": "GET",
                        "body": None, "headers": {"X-Api-Key": secret},
                    }))
                    assert base64.b64decode(result["body"]) == b"a" * size
                assert all(secret not in arg for arg in started.call_args.args[0]), "credential passed on command line"
            def refused(stdin):
                assert secret in stdin
                return {"status": 403, "body": "untrusted-response-body"}
            try:
                acceptance["request_from_container"](
                    refused,
                    "credential-bearing-host.invalid",
                    "/api?apikey=" + secret, key=secret, body={"password": secret},
                )
            except acceptance["HTTPError"] as error:
                label = failure_label(error)
                assert "HTTPError" in label and "HTTP 403" in label
                assert re.search(r"media-live-acceptance[.]py:[0-9]+(?:,[0-9]+)*", label)
                assert label.isascii()
                assert not any(value in label for value in (
                    secret, "credential-bearing-host", "/api", "untrusted-response-body", "http://fixture",
                ))
            else:
                raise AssertionError("unexpected HTTP refusal did not reach the diagnostic boundary")
            unsafe = acceptance["HTTPError"](
                "https://host.invalid/?apikey=" + secret, 401, secret, {"credential": secret}, io.StringIO(secret),
            )
            label = failure_label(unsafe)
            assert "HTTPError" in label and "HTTP 401" in label
            assert secret not in label and "host.invalid" not in label
            assert failure_label(ValueError(secret)) == "ValueError"
            for items, field, expected in (([{}], secret, KeyError), (None, "name", TypeError)):
                try:
                    acceptance["one"](items, field, secret)
                except expected as error:
                    label = failure_label(error)
                    assert expected.__name__ in label
                    assert re.search(r"media-live-acceptance[.]py:[0-9]+(?:,[0-9]+)*", label)
                    assert secret not in label and label.isascii()
                else:
                    raise AssertionError("unexpected native-data failure did not reach the diagnostic boundary")
            PY
            touch "$out"
          '';
      verificationSuites.${suite} = lib.mapAttrs mediaFor config.den.clusters;
    };
}
