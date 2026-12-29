"""Real CLI/disk boundary: rejected or missing inputs cannot erase current/history.

No API emulator, credentials grant, downloaded execution or stock-runtime claim.
Parent separately qualifies successful imports/transitions against stock DT.
"""
import copy
from contextlib import redirect_stderr, redirect_stdout
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
from unittest.mock import patch

import dependency_track_sync as sync
import security_artifacts
import homelab_origins
import homelab_origin_bom


def regression():
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary)
        state = root / "state"
        state.mkdir()
        incoming = root / "inventory"
        incoming.mkdir()
        key = root / "key"
        key.write_text("test-only-never-transmitted")
        key.chmod(0o600)
        pipe = root / "pipe"
        os.mkfifo(pipe, 0o600)
        refused = subprocess.run([sys.executable, "-B", str(Path(sync.__file__)), "configure",
                                  "--api-url", "http://127.0.0.1:1", "--admin-session-file", str(pipe)],
                                 capture_output=True, timeout=5)
        assert refused.returncode == 1 and b"regular" in refused.stderr
        provenance = {"id": "a" * 24, "inventoryKey": "b" * 24, "kind": "oci", "system": "x86_64-linux",
                      "state": "referenced", "source": "generated/manifests/test/workload.yaml", "pointer": "/spec/image",
                      "location": "generated/manifests/test/workload.yaml", "update": "owning image declaration",
                      "resolvedImage": "example.invalid/test@sha256:" + "c" * 64, "ociPlatform": "linux/amd64"}
        # Changing the image behind one manifest reference must not rename its collection.
        renamed_image = dict(provenance, resolvedImage="example.invalid/renamed@sha256:" + "d" * 64)
        assert sync.project_name(renamed_image) == sync.project_name(provenance)
        sync.save(incoming / "provenance.json", provenance)
        document = {"bomFormat": "CycloneDX", "specVersion": "1.5", "version": 1,
                    "serialNumber": "urn:uuid:11111111-1111-4111-8111-111111111111",
                    "metadata": {"timestamp": "2026-01-01T00:00:00Z"},
                    "components": [], "dependencies": []}
        sync.save(incoming / "language.cdx.json", document)
        security_artifacts.seal(incoming, provenance["inventoryKey"])
        archived, _, manifest, description = sync.archive_inventory(incoming, state)
        original_archive = {path.name: path.read_bytes() for path in archived.iterdir()}
        document["serialNumber"] = "urn:uuid:22222222-2222-4222-8222-222222222222"
        document["metadata"]["timestamp"] = "2026-01-02T00:00:00Z"
        (incoming / "language.cdx.json").write_text(json.dumps(document, separators=(",", ":")))
        security_artifacts.seal(incoming, provenance["inventoryKey"])
        _, _, _, recollected = sync.archive_inventory(incoming, state)
        assert recollected["hashes"] != description["hashes"]
        assert recollected["contentHashes"] == description["contentHashes"]
        document["components"] = [{"type": "library", "name": "changed-software", "version": "2"}]
        sync.save(incoming / "language.cdx.json", document)
        security_artifacts.seal(incoming, provenance["inventoryKey"])
        _, _, _, changed = sync.archive_inventory(incoming, state)
        assert changed["contentHashes"] != description["contentHashes"]
        current = {"revision": description["revision"], "projects": {"image": "retained-current"}, "archive": str(archived)}
        history = [{"revision": ["older-image", "linux/amd64"], "projects": {"image": "retained-history"}}]
        target = description["target"]
        database = {"schema": 1, "apiOrigin": "http://127.0.0.1:1", "targets": {
            target: {"input": str(incoming), "current": current, "history": history,
                     "lastSuccess": sync.now(), "lastAttempt": {"status": "complete"}}}}
        sync.save(state / "state.json", database)
        command = [sys.executable, "-B", str(Path(sync.__file__)), "sync", "--api-url", database["apiOrigin"],
                   "--api-key-file", str(key), "--inventory", str(incoming), "--state-dir", str(state)]
        # Valid JSON and unchanged file size: only the seal distinguishes this change.
        document["components"][0]["version"] = "3"
        sync.save(incoming / "language.cdx.json", document)
        rejected = subprocess.run(command, capture_output=True, text=True)
        assert rejected.returncode == 1
        after = sync.load(state / "state.json")
        assert after["lastInput"]["errorType"] == "ValueError", after["lastInput"]
        assert after["targets"][target]["current"] == current
        assert after["targets"][target]["history"] == history
        assert after["targets"][target]["lastAttempt"]["status"] == "failed-unknown"
        assert {path.name: path.read_bytes() for path in archived.iterdir()} == original_archive
        # A missing collection is unknown, not retirement or a clean empty inventory.
        for path in incoming.iterdir():
            path.unlink()
        incoming.rmdir()
        missing = subprocess.run(command, capture_output=True, text=True)
        assert missing.returncode == 1
        after = sync.load(state / "state.json")
        assert after["lastInput"]["status"] == "missing-unknown"
        assert after["targets"][target]["current"] == current
        assert after["targets"][target]["history"] == history
        result = subprocess.run([sys.executable, "-B", str(Path(sync.__file__)), "status", "--state-dir", str(state)],
                                capture_output=True, text=True, check=True)
        status = json.loads(result.stdout)
        assert status["targets"][target]["coverage"] == "failed-unknown"
        assert status["targets"][target]["deployment"] == "unobserved"
        assert key.read_text() not in rejected.stdout + rejected.stderr + missing.stdout + missing.stderr + result.stdout
        # Failure status must not bypass collection ownership, even for missing input.
        for owned in (True, False):
            snapshot = copy.deepcopy(database)
            snapshot["targets"][target].update(source=provenance, collection="owned-parent")
            sync.save(state / "state.json", snapshot)
            collection = {"uuid": "owned-parent", "name": sync.project_name(provenance),
                          "version": "collection", "collectionLogic": "AGGREGATE_LATEST_VERSION_CHILDREN",
                          "description": sync.OWNER + ":" + sync.project_identity(provenance) if owned else "another owner"}
            writes = []
            def failure_transport(self, method, path, data=None, *, version=1):
                if method == "GET" and path == "project/owned-parent":
                    return collection
                if method == "GET" and path == "project/owned-parent/property":
                    return []
                assert method == "PUT" and path == "project/owned-parent/property"
                writes.append(data)
            with patch.object(sys, "argv", command[2:]), patch.object(sync.Client, "request", failure_transport):
                with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                    assert sync.main() == 1
            if owned:
                assert {item["propertyName"]: item["propertyValue"] for item in writes}["collection_status"] == "missing-unknown"
            else:
                assert not writes, "failure reporting mutated a collection owned by someone else"
            failed = sync.load(state / "state.json")["targets"][target]
            assert failed["current"] == current and failed["history"] == history
        # No API/callback can be reached when one complete stream is absent.
        record = {"current": copy.deepcopy(current), "pending": {
            "projects": {"native": "new-native", "language": "new-language"},
            "hashes": {"native": "n", "language": "l"}, "complete": ["native"]}}
        before = copy.deepcopy(record)
        try:
            sync.promote(None, record, None)
        except ValueError:
            pass
        else:
            raise AssertionError("partial snapshot promoted")
        assert record == before
        # A cached UUID that an administrator reparented must not be promoted.
        client = sync.Client("https://example.invalid", key)
        def transport(method, path, data=None):
            assert method == "GET", "mutated a cached project before ownership validation"
            return {"uuid": "new-image", "name": sync.project_name(provenance, description["revisionId"], "image"),
                    "version": "inventory", "parent": {"uuid": "another-parent"},
                    "description": sync.OWNER + ":" + sync.project_identity(provenance, description["revisionId"], "image")}
        client.request = transport
        record = {"source": provenance, "collection": "owned-parent", "current": current,
                  "history": history, "pending": dict(description, projects={"image": "new-image"}, complete=["image"])}
        before = copy.deepcopy(record)
        try:
            sync.promote(client, record, lambda: None)
        except ValueError:
            pass
        else:
            raise AssertionError("reparented cached project promoted")
        assert record == before
        # Stock name lookup omits parents; full hierarchy decides safe adoption.
        client = sync.Client("https://example.invalid", key)
        full = {"uuid": "existing", "name": "owned-project", "version": "inventory",
                "parent": {"uuid": "owned-parent"}, "description": sync.OWNER + ":" + "d" * 64}
        def projected(method, path, data=None):
            assert method == "GET"
            if path.startswith("project/lookup?"):
                return dict(full, parent=None)
            assert path == "project/existing"
            return copy.deepcopy(full)
        client.request = projected
        assert client.project("owned-project", "inventory", "owned-parent", identity="d" * 64) == "existing"
        # A colliding short display name must not adopt another full identity.
        try:
            client.project("owned-project", "inventory", "owned-parent", identity="e" * 64)
        except ValueError:
            pass
        else:
            raise AssertionError("adopted a colliding display name with another full identity")
        full.update(version="collection", parent={"uuid": "another-root"},
                    collectionLogic="AGGREGATE_LATEST_VERSION_CHILDREN")
        try:
            client.project("owned-project", "collection", collection=True, identity="d" * 64)
        except ValueError:
            pass
        else:
            raise AssertionError("adopted an existing collection under another root")
        # A stock no-op project PATCH succeeds; a bodyless GET/BOM response does not.
        client = sync.Client("https://example.invalid", key)
        class Unchanged:
            def open(self, request, timeout):
                raise sync.HTTPError(request.full_url, 304, "Not Modified", {}, None)
        client.opener = Unchanged()
        project_path = "project/11111111-1111-4111-8111-111111111111"
        assert client.request("PATCH", project_path, {"active": True, "isLatest": True}) is None
        for method, path in (("GET", project_path), ("PUT", "bom")):
            try:
                client.request(method, path)
            except sync.ApiError as error:
                assert error.status == 304
            else:
                raise AssertionError("unexpected bodyless response accepted")
        # A successful PUT is not proof that an unsafe source was disabled.
        policy = sync.load(Path(sync.__file__).with_name("advisory-policy.json"))
        for persists, expected in ((True, 0), (False, 1)):
            observed = copy.deepcopy(policy)
            observed["nvd"]["enabled"] = not policy["nvd"]["enabled"]
            def configuration(method, path, data=None, *, version=1):
                name = path.split("/")[-2]
                if method == "GET":
                    return {"config": copy.deepcopy(observed[name])}
                if persists:
                    observed[name] = copy.deepcopy(data["config"])
            argv = ["dependency-track-sync", "configure", "--api-url", "http://127.0.0.1:1",
                    "--admin-session-file", str(key)]
            with patch.object(sys, "argv", argv), patch.object(
                    sync, "Client", lambda *args, **kwargs: SimpleNamespace(request=configuration)):
                with redirect_stdout(io.StringIO()) as output, redirect_stderr(io.StringIO()):
                    assert sync.main() == expected
                if persists:
                    sources = json.loads(output.getvalue())["advisorySources"]
                    assert sources["nvd"]["enabled"] == observed["nvd"]["enabled"]
                    assert sources["osv"]["ecosystems"] == observed["osv"]["ecosystems"]
                else:
                    assert not output.getvalue(), "published a policy that the server did not retain"
    print("consumer failure/history/archive boundaries passed")


def origin_regression():
    def path(letter, name, drv=False):
        return "/nix/store/" + letter * 32 + "-" + name + (".drv" if drv else "")
    root, a, alternate, c, x, dev = [path(letter, name) for letter, name in
                                    zip("012345", ("root", "a", "a-dev", "c", "x", "x-dev"))]
    root_drv, a_drv, c_drv, x_drv = [path(letter, name, True) for letter, name in
                                    zip("6789", ("root", "a", "c", "x"))]
    def component(drv, name, outputs):
        return {"bom-ref": drv, "type": "library", "name": name, "version": "1",
                "purl": "pkg:nix/" + name + "@1", "cpe": "cpe:2.3:a:vendor:" + name + ":1:*:*:*:*:*:*:*",
                "properties": [{"name": "nix:drv_path", "value": drv},
                               *({"name": "nix:output_path", "value": output} for output in outputs),
                               {"name": "homelab:operator-note", "value": "preserve"}],
                "externalReferences": [{"type": "vcs", "url": "https://example.invalid/upstream"}]}
    document = {"bomFormat": "CycloneDX", "specVersion": "1.5", "version": 1,
                "metadata": {"component": component(root_drv, "root", [root])},
                "components": [component(a_drv, "a", [a, alternate]), component(c_drv, "c", [c]),
                               component(x_drv, "x", [x, dev])],
                "dependencies": [{"ref": root_drv, "dependsOn": [a_drv, c_drv]},
                                 {"ref": a_drv, "dependsOn": [x_drv]}, {"ref": c_drv, "dependsOn": [a_drv]}]}
    # A's selected output reaches x-dev only. Its sibling output reaches x via C.
    closure = {root: {"deriver": root_drv, "references": [root, a, c]},
               a: {"deriver": a_drv, "references": [dev]},
               alternate: {"deriver": a_drv, "references": [x]},
               c: {"deriver": c_drv, "references": [alternate]},
               x: {"deriver": x_drv, "references": []},
               dev: {"deriver": x_drv, "references": [dev]}}
    revision = "a" * 40
    source = {"flake": "github:dvicory/homelab/" + revision, "revision": revision,
              "storePath": path("b", "source"), "narHash": "sha256-" + "A" * 43 + "="}
    def origin(identifier, option, drv, output):
        return {"id": identifier, "option": option, "definition": "nixos@host", "kind": "unresolved",
                "aspect": None, "sourceFile": None, "sourceUrl": None,
                "package": {"name": identifier, "drvPath": drv, "outputPath": output}}
    origins = {"schema": 1, "target": "nixosConfigurations.host.config.system.build.toplevel",
               "root": {"drvPath": root_drv, "outPath": root}, "source": source,
               "coverage": {"options": ["environment.systemPackages", "systemd.package"], "complete": False},
               "origins": [origin("a", "environment.systemPackages", a_drv, a),
                           origin("c", "systemd.package", c_drv, c)]}
    original = copy.deepcopy((document, closure, origins))
    enriched, report = homelab_origin_bom.enrich(document, closure, origins)
    assert (document, closure, origins) == original
    affected = next(item for item in report["components"] if item["bomRef"] == x_drv)
    assert set(affected["originIds"]) == {"a", "c"}
    routes = {route["entrypointOutputPath"]: route for route in affected["paths"]}
    assert routes[a]["entrypointPath"] == [a, dev] and routes[a]["outputPaths"] == [dev]
    assert routes[c]["entrypointPath"] == [c, alternate, x] and routes[c]["outputPaths"] == [x]
    assert homelab_origin_bom.enrich(enriched, closure, origins) == (enriched, report)
    for before, after in zip([document["metadata"]["component"], *document["components"]],
                             [enriched["metadata"]["component"], *enriched["components"]]):
        assert {key: value for key, value in before.items() if key not in ("properties", "externalReferences")} == {
            key: value for key, value in after.items() if key not in ("properties", "externalReferences")}
        assert all(prop in after["properties"] for prop in before["properties"])
        assert all(ref in after["externalReferences"] for ref in before["externalReferences"])
    assert enriched["dependencies"] == document["dependencies"]
    # A verified output association outranks the store's absent/alternative deriver hint.
    for hint in (None, a_drv):
        alternate_closure = copy.deepcopy(closure)
        alternate_closure[root]["deriver"] = hint
        alternate_bom, alternate_report = homelab_origin_bom.enrich(document, alternate_closure, origins)
        assert alternate_bom == enriched
        assert alternate_report["root"] == origins["root"]
        root_row = next(item for item in alternate_report["components"] if item["bomRef"] == root_drv)
        assert root_row["closureDerivers"][root] == hint
    bad = copy.deepcopy(origins)
    bad["root"]["outPath"] = a
    try:
        homelab_origin_bom.enrich(document, closure, bad)
    except ValueError:
        pass
    else:
        raise AssertionError("attributed a different runtime root")
    # Reject an attribution source whose evaluated build differs, before source resolution.
    metadata = {"locked": {"type": "github", "owner": "dvicory", "repo": "homelab",
                           "rev": revision, "narHash": source["narHash"]}, "path": source["storePath"]}
    evaluated = {"source": {key: source[key] for key in ("storePath", "revision", "narHash")},
                 "root": {"drvPath": root_drv, "outputPath": a}}
    with patch.object(homelab_origins, "_nix_json", side_effect=[metadata, evaluated]):
        try:
            homelab_origins.collect(source["flake"], {"kind": "nix", "target": origins["target"],
                                    "drvPath": root_drv, "outPath": root, "system": "x86_64-linux"})
        except ValueError:
            pass
        else:
            raise AssertionError("accepted an attribution source for a different build")
    # A source-file symlink cannot manufacture a pinned repository reference.
    with tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        repository = directory / "source"
        repository.mkdir()
        outside = directory / "outside.nix"
        outside.write_text("not part of source")
        (repository / "escaped.nix").symlink_to(outside)
        try:
            homelab_origins._file_in(str(repository), str(repository / "escaped.nix"))
        except ValueError:
            pass
        else:
            raise AssertionError("linked a source file outside the evaluated source")
    print("origin root, multi-route, output, cycle and metadata boundaries passed")


def refresh_regression():
    """Offline protocol spies exercise real archive/lifecycle orchestration, not a stock-server claim."""
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary)
        token = root / "github-token"
        token.write_text("fixture-only-never-transmitted")
        token.chmod(0o600)
        state = root / "state"
        state.mkdir()
        def entry(letter):
            return {"id": letter * 24, "inventoryKey": "b" * 24, "kind": "oci", "system": "x86_64-linux",
                    "state": "referenced", "source": "generated/manifests/" + letter + "/workload.yaml",
                    "location": "declaration", "update": "owning declaration", "pointer": "/spec/image",
                    "resolvedImage": "example.invalid/" + letter + "@sha256:" + "c" * 64,
                    "ociPlatform": "linux/amd64"}
        missing, available = entry("a"), entry("d")
        host_image = dict(available)
        del host_image["pointer"]
        assert sync.target_key(host_image) == sync.target_key(dict(host_image, pointer=None))
        assert sync.project_name(dict(available, target=None)) == sync.project_name(available)
        assert sync.target_key(available) != sync.target_key(dict(available, pointer="/other/image"))
        previous_current = {"revision": ["last-good"], "projects": {"image": "last-good-project"}}
        database = {"schema": 1, "targets": {sync.target_key(missing): {
            "source": missing, "current": copy.deepcopy(previous_current), "history": [], "receipts": [],
            "lastSuccess": sync.now()}}}
        args = SimpleNamespace(repository="dvicory/homelab", branch="main", target=[], state_dir=state,
                               github_token_file=token, max_age_seconds=604800, timeout=1)
        checkpoint = lambda: sync.save(state / "state.json", database)
        plan = {"entries": [missing, available], "unsupported": []}
        receipt = {"run": {"id": 1, "head_sha": "e" * 40, "updated_at": sync.now()}}
        attempts, uploads = [], []
        active = {"last-good-project"}
        def transition(method, path, data):
            assert method == "PATCH" and path.startswith("project/")
            if "isLatest" in data:
                assert data["active"] == data["isLatest"]
            (active.add if data["active"] else active.discard)(path.removeprefix("project/"))
        def acquire(source, admitted, artifacts, repository, directory, archive_directory=None):
            attempts.append(source["id"])
            if source == missing:
                raise ValueError("missing complete artifact")
            directory.mkdir()
            sync.save(directory / "provenance.json", source)
            sync.save(directory / "language.cdx.json", {
                "bomFormat": "CycloneDX", "specVersion": "1.5", "version": 1,
                "components": [], "dependencies": []})
            security_artifacts.seal(directory, source["inventoryKey"])
            return {"id": 2, "digest": "sha256:" + "f" * 64}
        properties = {}
        client = SimpleNamespace(
            project=lambda *values, **options: options["identity"],
            properties=lambda project, values: properties.setdefault(project, {}).update(values),
            upload=lambda project, file, timeout: uploads.append((project, file.read_bytes())),
            request=transition)
        with patch.object(security_artifacts, "discover_plan", return_value=(plan, receipt, [])), \
                patch.object(security_artifacts, "acquire_planned", side_effect=acquire), \
                redirect_stdout(io.StringIO()):
            try:
                sync.refresh(args, database, checkpoint, client)
            except ValueError:
                pass
            else:
                raise AssertionError("one missing artifact became a successful fleet refresh")
            assert set(attempts) == {missing["id"], available["id"]}
            assert database["targets"][sync.target_key(missing)]["current"] == previous_current
            good = copy.deepcopy(database["targets"][sync.target_key(available)]["current"])
            assert uploads == [(good["projects"]["image"], (Path(good["archive"]) / "language.cdx.json").read_bytes())]
            assert database["expected"][sync.target_key(missing)]["coverage"] == "failed-unknown"
            assert database["expected"][sync.target_key(available)]["coverage"] == "complete-inventory"
            # Removing a declaration cannot retire the retained target or make the next run clean.
            plan["entries"] = [available]
            available["references"] = [f"generated/manifests/service-{i}/deployment.yaml" for i in range(60)]
            available["requestedByRevision"] = "e" * 40
            try:
                sync.refresh(args, database, checkpoint, client)
            except ValueError:
                pass
            else:
                raise AssertionError("plan removal silently retired inventory")
            assert database["expected"][sync.target_key(missing)]["coverage"] == "missing-from-plan-unknown"
            assert database["targets"][sync.target_key(missing)]["current"] == previous_current
            assert database["targets"][sync.target_key(available)]["current"] == good
            assert active == {"last-good-project", good["projects"]["image"]}
            leaf = properties[good["projects"]["image"]]
            assert leaf["source_revision"]["requestedByRevision"] == available["requestedByRevision"]
            for project in (leaf, properties[sync.project_identity(available)]):
                summary = project["target_associations"]
                assert len(json.dumps(summary)) <= 1024 and summary["count"] == 60
                assert summary["sha256"] == sync.identity(available["references"])
                archives = database["targets"][sync.target_key(available)]["receipts"]
                retained = next(Path(path) for path in archives if Path(path).name == summary["archiveSealSha256"])
                assert sync.load(retained / summary["file"])["references"] == available["references"]
            assert len(uploads) == 1, "a reference-only update reimported the BOM"
            clean = {"schema": 1, "targets": {}}
            sync.refresh(args, clean, lambda: None, client)
            assert clean["refresh"]["status"] == "complete"
            assert clean["targets"][sync.target_key(available)]["current"]["complete"] == ["image"]
            # A rename is a new declaration. Only retire the old one after its
            # replacement succeeds on a current, unpinned producer run.
            renamed = entry("f")
            target = sync.target_key(available)
            retirement = copy.deepcopy(clean)
            old = retirement["targets"][target]
            previous = copy.deepcopy(old["current"])
            projects = {old["collection"], *previous["projects"].values()}
            previous_active, active = active, projects.copy()
            args.retire = [available["id"]]
            for replacement, conclusion, pin in (
                (available, "success", None), (missing, "success", None),
                (renamed, "failure", None), (renamed, "success", 1),
            ):
                plan["entries"] = [replacement]
                receipt["run"]["conclusion"] = conclusion
                args.run_id = pin
                trial = copy.deepcopy(clean)
                try:
                    sync.refresh(args, trial, lambda: None, client)
                except ValueError:
                    pass
                else:
                    raise AssertionError("retired a present target or relied on incomplete or replayed evidence")
                assert projects <= active
            args.run_id = None
            sync.refresh(args, retirement, lambda: None, client)
            assert retirement["expected"][target]["coverage"] == "retired"
            assert not active.intersection(projects) and old["current"] == previous
            assert properties[old["collection"]]["selection_status"] == "retired"
            security_artifacts.verify(Path(previous["archive"]), available["inventoryKey"])
            args.retire = []
            sync.refresh(args, retirement, lambda: None, client)
            assert retirement["refresh"]["status"] == "complete" and not active.intersection(projects)
            plan["entries"].append(available)
            sync.refresh(args, retirement, lambda: None, client)
            assert projects <= active and old["current"] == previous and "retirement" not in old
            assert properties[old["collection"]]["selection_status"] == "selected"
            active = previous_active
            plan["entries"] = [available]
            # An interrupted admitted original resumes before a changed/reverted latest run.
            interrupted = root / "interrupted"
            acquire(dict(available, resolvedImage="example.invalid/d@sha256:" + "e" * 64),
                    receipt, [], args.repository, interrupted)
            original, _, _, pending = sync.archive_inventory(interrupted, state)
            record = clean["targets"][sync.target_key(available)]
            record["pending"] = {key: pending[key] for key in ("revision", "revisionId", "hashes", "contentHashes")}
            record["pending"].update(archive=str(original), projects={}, complete=[])
            # A removed declaration may still have an interrupted import. No
            # resume until approved, and no retirement until history is drained.
            trial = copy.deepcopy(clean)
            journal = root / "retirement.json"
            def persist():
                sync.save(journal, trial)
            plan["entries"] = [renamed]
            previous_active, active = active, projects.copy()
            old_leaf = previous["projects"]["image"]
            new_leaf = sync.project_identity(available, pending["revisionId"], "image")
            for approval, failure in (([], False), ([available["id"]], True)):
                args.retire = approval
                plan["unsupported"] = [dict(missing, state="exported", inventoryFailure=True)] if failure else []
                try:
                    sync.refresh(args, trial, persist, client)
                except ValueError:
                    pass
                else:
                    raise AssertionError("resumed retirement without approval or complete evidence")
                assert trial["targets"][target]["pending"] == record["pending"]
                assert projects <= active and new_leaf not in active
            plan["unsupported"] = []
            interrupted_record = trial["targets"][target]
            interrupted_record["pending"]["archive"] = trial["targets"][sync.target_key(renamed)]["current"]["archive"]
            try:
                sync.refresh(args, trial, persist, client)
            except ValueError:
                pass
            else:
                raise AssertionError("retirement resumed another declaration's archive")
            assert interrupted_record["current"] == previous and projects <= active
            assert "retirement" not in interrupted_record
            interrupted_record["pending"]["archive"] = str(original)
            lookup = client.project
            def reject_history(*values, **options):
                if options.get("cached") == old_leaf:
                    raise ValueError("historical project ownership changed")
                return lookup(*values, **options)
            with patch.object(client, "project", reject_history):
                try:
                    sync.refresh(args, trial, persist, client)
                except ValueError:
                    pass
                else:
                    raise AssertionError("retired after a failed history identity check")
            trial = sync.load(journal)
            recovered = trial["targets"][target]
            assert recovered["retiring"] == [old_leaf] and "retirement" not in recovered
            assert projects | {new_leaf} <= active
            sync.refresh(args, trial, persist, client)
            assert trial["expected"][target]["coverage"] == "retired"
            assert not recovered["retiring"] and "pending" not in recovered
            assert recovered["current"]["archive"] == str(original) and previous in recovered["history"]
            assert not (projects | {new_leaf}) & active
            security_artifacts.verify(original, available["inventoryKey"])
            args.retire = []
            active = previous_active
            plan["entries"] = [available]
            sync.refresh(args, clean, lambda: None, client)
            assert "pending" not in record and record["current"]["revision"] == good["revision"]
            assert any(item["revision"] == pending["revision"] for item in record["history"])
            before_binding = copy.deepcopy(clean)
            try:
                sync.synchronize(SimpleNamespace(inventory=original, state_dir=state, timeout=1),
                                 clean, lambda: None, client, expected_target="0" * 64)
            except ValueError:
                pass
            else:
                raise AssertionError("pending archive switched lifecycle target")
            assert clean == before_binding
            plan["entries"] = []
            try:
                sync.refresh(args, clean, lambda: None, client)
            except ValueError:
                pass
            else:
                raise AssertionError("zero-target plan became a successful clean fleet")
            assert clean["targets"][sync.target_key(available)]["current"]["complete"] == ["image"]
            plan["entries"] = [available]
            before = len(attempts)
            receipt["run"]["updated_at"] = "2000-01-01T00:00:00+00:00"
            try:
                sync.refresh(args, database, checkpoint, client)
            except ValueError:
                pass
            else:
                raise AssertionError("stale producer run refreshed freshness")
            assert len(attempts) == before
            assert database["targets"][sync.target_key(available)]["current"] == good
            assert database["expected"][sync.target_key(available)]["coverage"] == "failed-unknown"
        # Harmless explicit selection changes preserve active data, with visible history.
        args.target = [available["id"]]
        receipt["run"]["updated_at"] = sync.now()
        with patch.object(security_artifacts, "discover_plan", return_value=(plan, receipt, [])), \
                patch.object(security_artifacts, "acquire_planned", side_effect=acquire), \
                redirect_stdout(io.StringIO()):
            sync.refresh(args, database, checkpoint, client)
        assert database["refresh"]["status"] == "complete"
        assert database["selectionHistory"][-1]["current"]["targetIds"] == [available["id"]]
        assert not database["expected"][sync.target_key(missing)]["selected"]
        assert database["expected"][sync.target_key(missing)]["coverage"] == "missing-from-plan-unknown"
        assert database["targets"][sync.target_key(missing)]["current"] == previous_current
        assert active == {"last-good-project", good["projects"]["image"]}
        # A retained project at the same location does not cover its replacement.
        supplied = root / "plan.json"
        report = [sys.executable, "-B", str(Path(sync.__file__)), "status", "--state-dir", str(state), "--plan", str(supplied)]
        def coverage(entry, *options):
            sync.save(supplied, {"entries": [entry], "unsupported": []})
            return json.loads(subprocess.check_output([*report, *options]))["expected"][0]["coverage"]
        from datetime import datetime, timedelta, timezone
        record = database["targets"][sync.target_key(available)]
        record["acquisition"]["completedAt"] = (datetime.now(timezone.utc) - timedelta(days=2)).isoformat()
        checkpoint()
        assert coverage(available) == "complete-inventory"
        assert coverage(available, "--max-age-seconds", "86400") == "stale"
        changed_image = available["resolvedImage"].split("@")[0] + "@sha256:" + "d" * 64
        assert coverage(dict(available, resolvedImage=changed_image)) == "missing-unknown"
        nix_entry = {"kind": "nix", "system": "x86_64-linux", "target": "nixosConfigurations.test",
                     "plannedSourceNarHash": "new-tree"}
        database["targets"][sync.target_key(nix_entry)] = {
            "source": {"sourceNarHash": "old-tree", "requestedSourceNarHash": "new-tree"},
            "lastSuccess": sync.now(), "lastAttempt": {"status": "complete"}}
        checkpoint()
        assert coverage(nix_entry) == "complete-inventory"
        assert coverage(dict(nix_entry, plannedSourceNarHash="old-tree")) == "missing-unknown"
        args.branch = "another-source"
        try:
            sync.refresh(args, database, checkpoint, client)
        except ValueError:
            pass
        else:
            raise AssertionError("source trust changed within an existing journal")
        args.branch = "main"
        args.target = []
        unsupported = {"id": "f" * 24, "kind": "nix", "state": "exported", "system": "aarch64-darwin",
                       "target": "darwinConfigurations.fixture.system", "reason": "Linux-only collector"}
        plan["unsupported"] = [unsupported]
        catalogue = {"schema": 1, "targets": {}}
        with patch.object(security_artifacts, "discover_plan", return_value=(plan, receipt, [])), \
                patch.object(security_artifacts, "acquire_planned", side_effect=acquire), \
                redirect_stdout(io.StringIO()):
            sync.refresh(args, catalogue, lambda: None, client)
            assert catalogue["refresh"]["status"] == "complete"
            assert catalogue["refresh"]["excluded"] == [unsupported]
            assert catalogue["refresh"]["unsupported"] == [{"source": unsupported, "selected": False}]
            assert not catalogue["expected"][sync.target_key(unsupported)]["selected"]
            args.scope = ["desired", "referenced", "exported"]
            sync.refresh(args, catalogue, lambda: None, client)
            assert catalogue["refresh"]["status"] == "complete-with-unsupported"
            assert catalogue["expected"][sync.target_key(unsupported)]["coverage"] == "unsupported-unknown"
            catalogue_current = copy.deepcopy(catalogue["targets"][sync.target_key(available)]["current"])
            unsupported["inventoryFailure"] = True
            sync.save(supplied, {"entries": [], "unsupported": [unsupported, dict(available, reason="local-only")]})
            expected = json.loads(subprocess.check_output(report))["expected"]
            assert [item["coverage"] for item in expected] == ["failed-unknown", "unsupported-unknown"]
            try:
                sync.refresh(args, catalogue, lambda: None, client)
            except ValueError:
                pass
            else:
                raise AssertionError("actual discovery failure was treated as intentional unsupported coverage")
            assert catalogue["refresh"]["status"] == "failed-unknown"
            assert catalogue["expected"][sync.target_key(unsupported)]["coverage"] == "failed-unknown"
            assert catalogue["targets"][sync.target_key(available)]["current"] == catalogue_current
            # A previously scanned image becoming local must not hide a failed
            # ownership/status check behind otherwise healthy selected targets.
            retained = copy.deepcopy(catalogue["targets"][sync.target_key(available)])
            local = dict(available, image="localhost/unpublished:latest", reason="local-only image")
            healthy = entry("e")
            plan.update(entries=[healthy], unsupported=[dict(unsupported, inventoryFailure=False), local])
            blocked = SimpleNamespace(**vars(client))
            def reject_retained(*values, **options):
                if options.get("cached") == retained["collection"]:
                    raise ValueError("retained collection ownership changed")
                return client.project(*values, **options)
            blocked.project = reject_retained
            try:
                sync.refresh(args, catalogue, lambda: None, blocked)
            except ValueError:
                pass
            else:
                raise AssertionError("failed unsupported-status publication became a successful refresh")
            record = catalogue["targets"][sync.target_key(available)]
            assert catalogue["refresh"]["status"] == "failed-unknown"
            assert catalogue["expected"][sync.target_key(available)]["coverage"] == "unsupported-unknown"
            assert record["statusPublishFailed"] is True
            assert record["current"] == retained["current"] and record["history"] == retained["history"]
            assert catalogue["expected"][sync.target_key(healthy)]["coverage"] == "complete-inventory"
        args.scope = None
        host = {"id": "a" * 24, "kind": "nix", "system": "x86_64-linux", "state": "desired",
                "target": "nixosConfigurations.fixture.config.system.build.toplevel",
                "flake": "github:attacker/untrusted/" + "f" * 40}
        origin_calls = []
        args.target = []
        receipt["run"]["updated_at"] = sync.now()
        with patch.object(security_artifacts, "discover_plan", return_value=(
                {"entries": [host], "unsupported": []}, receipt, [])), \
                patch.object(security_artifacts, "acquire_planned", return_value={"id": 3}), \
                patch.object(sync, "synchronize"), \
                patch.object(sync, "annotate_origins", side_effect=lambda options, *rest: origin_calls.append(options.flake)), \
                redirect_stdout(io.StringIO()):
            sync.refresh(args, {"schema": 1, "targets": {}}, lambda: None, client)
        assert origin_calls == ["github:dvicory/homelab/" + receipt["run"]["head_sha"]]
        with patch.dict(os.environ, {"GH_TOKEN": "inherited-not-allowed", "GH_HOST": "untrusted.invalid",
                                     "GH_DEBUG": "api"}):
            with sync.github_credentials(token):
                assert os.environ["GH_TOKEN"] == token.read_text()
                assert os.environ["GH_HOST"] == "github.com" and "GH_DEBUG" not in os.environ
            assert os.environ["GH_TOKEN"] == "inherited-not-allowed"
        token.chmod(0o644)
        try:
            with sync.github_credentials(token):
                raise AssertionError("public credential file admitted")
        except ValueError:
            pass
    print("automatic refresh partial/removal/staleness/source-pin/credential boundaries passed")


def access_policy_regression():
    administrator = "11111111-1111-4111-8111-111111111111"
    other_group = "22222222-2222-4222-8222-222222222222"
    alternate_team = "33333333-3333-4333-8333-333333333333"
    # Resolve the full team, not permissions omitted from a group-mapping response.
    for permission, refused in (
        ("VIEW_PORTFOLIO", False),
        ("ACCESS_MANAGEMENT", True),
        ("ACCESS_MANAGEMENT_CREATE", True),
        ("ACCESS_MANAGEMENT_UPDATE", True),
    ):
        responses = {
            ("GET", "oidc/group"): [{"uuid": other_group, "name": "unapproved-group"}],
            ("GET", "oidc/group/" + other_group + "/team"): [{"uuid": alternate_team}],
            ("GET", "team/" + alternate_team): {
                "uuid": alternate_team, "permissions": [{"name": permission}]},
        }
        client = SimpleNamespace(request=lambda method, path: responses[(method, path)])
        try:
            sync.oidc_admin_group(client, "homelab-administrators", administrator)
        except ValueError:
            assert refused, "read-only group mapping refused"
        else:
            assert not refused, permission + " mapping admitted an administrator escalation path"
    print("OIDC administrator-escalation mappings refused; read-only mapping preserved")


if __name__ == "__main__":
    regression()
    origin_regression()
    refresh_regression()
    access_policy_regression()
