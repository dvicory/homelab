"""Local checks for CI planning, evidence and complete verification handoffs."""
import copy
from datetime import datetime, timezone
import hashlib
from io import BytesIO
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import ZipFile

from evidence import (DAY, FORMAT, HISTORY, REPO, failures, _proof, _select, _trusted,
                      failed_runtime, lookup)
from nix_timing import consume
from plan_outputs import build_outputs, check_members, darwin_plan, declared, partition, record_builds, resolve_outputs
from plan_runtime import batches, dispatch, join, resolve
from verify import account, cache_transfers, coverage_summary, current_observations, fresh_results, key, load, matches, selected_prior


def metadata_path_self_test():
    with TemporaryDirectory(prefix="required-ci-metadata-") as scratch:
        base = Path(scratch).resolve()
        run_id = "regression"
        plan = {"x86_64-linux": {"nativeApplications": [{"name": "proof", "reportFile": "report.json"}]}}
        inventory, receipt, artifact = {"inventory": []}, {"role": "build"}, {"artifact": {}}
        report = b'{"ordinary-report":true}\n'
        expected = (plan, {"x86_64-linux": inventory}, [receipt],
                    {("x86_64-linux", "proof", "report.json"): report}, [artifact])
        entries = (
            (f"required-check-inventory-{run_id}/check-inventory.json", json.dumps(plan).encode()),
            (f"check-inventory-x86_64-linux-checks-{run_id}/check-inventory.json",
             json.dumps(inventory).encode()),
            (f"ci-receipt-executor-{run_id}/ci-receipt.json", json.dumps(receipt).encode()),
            (f"ci-receipt-executor-{run_id}/ci-artifact.json", json.dumps(artifact).encode()),
            (f"native-x86_64-linux-proof-{run_id}/report.json", report),
        )
        outside = base / "metadata-outside"
        outside.mkdir()
        for filename in {Path(name).name for name, _ in entries}:
            (outside / filename).write_bytes(b'{"synthetic-outside-sentinel":"never-read-outside"}\n')

        # Audit actual opens: a later parse/validation failure cannot hide a read.
        opened = []
        watching = [False]

        def audit(event, arguments):
            if event == "open" and watching[0] and isinstance(arguments[0], (str, bytes, os.PathLike)):
                path = Path(os.fsdecode(arguments[0])).resolve()
                assert not path.is_relative_to(outside), f"metadata opened outside bytes: {path}"
                opened.append(path)

        sys.addaudithook(audit)

        def read_metadata(root):
            watching[0] = True
            try:
                return load(root, run_id)
            finally:
                watching[0] = False

        def populate(root):
            for name, content in entries:
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(content)

        with TemporaryDirectory(dir=base) as scratch:
            root = Path(scratch)
            populate(root)
            assert read_metadata(root) == expected
            assert root / entries[-1][0] in opened, "real native report bytes were not read"
            internal = root / "internal"
            internal.mkdir()
            for index, (name, _) in enumerate(entries):
                path = root / name
                target = internal / str(index)
                path.rename(target)
                path.symlink_to(target)
            (root / f"required-check-inventory-{run_id}").rename(root / "plan-data")
            (root / f"required-check-inventory-{run_id}").symlink_to(root / "plan-data", target_is_directory=True)
            assert read_metadata(root) == expected

        for name, _ in entries:
            for ancestor in (False, True):
                with TemporaryDirectory(dir=base) as scratch:
                    root = Path(scratch)
                    populate(root)
                    path = root / name
                    if ancestor:
                        shutil.rmtree(path.parent)
                        path.parent.symlink_to(outside, target_is_directory=True)
                    else:
                        path.unlink()
                        path.symlink_to(outside / path.name)
                    try:
                        read_metadata(root)
                    except ValueError:
                        pass
                    else:
                        raise AssertionError(f"outside metadata link accepted: {name}, ancestor={ancestor}")


def test_verification():
    # One runnable accounting check; real report semantics belong to the packaged app.
    def build(name):
        return {"drvPath": f"/nix/store/{name}.drv", "outputs": {"out": f"/nix/store/{name}"}}

    plan, inventories, receipts, artifacts = {}, {}, [], []

    def execution(role, system, group, check, result, **fields):
        identity = {"role": role, "system": system, "group": group, "check": check}
        artifact = result | ({"program": fields["program"]} if role == "native" else {})
        artifacts.append(identity | {"artifact": copy.deepcopy(artifact)})
        receipts.append(identity | {"build": [copy.deepcopy(result)]} | fields)

    for system in ("aarch64-darwin", "aarch64-linux", "x86_64-linux"):
        result = build(f"{system}-contract")
        fast = {"name": "contract", "drvPath": result["drvPath"], "hosted": True,
                "runtime": False, "reason": "", "requirements": {}}
        runtime_result = build(f"{system}-runtime")
        runtime = fast | {"name": "runtime-proof", "drvPath": runtime_result["drvPath"], "runtime": True}
        unsupported = fast | {"name": "unsupported-proof", "drvPath": None, "hosted": False, "reason": "unsupported feature"}
        inventory = {"inventory": [fast, runtime, unsupported], "fast": [fast], "runtime": [runtime], "unsupported": [unsupported]}
        inventories[system] = inventory
        plan[system] = {"inventory": {part: [{k: v for k, v in entry.items() if k != "drvPath"} for entry in entries]
                                             for part, entries in inventory.items()},
                        "groups": ["checks", "packages", "darwinConfigurations", "futureOutputGroup"],
                        "priority": [], "nativeApplications": []}
        for group in plan[system]["groups"]:
            if group == "checks":
                execution("build", system, group, "contract", result,
                          checks=[{"name": "contract", "drvPath": result["drvPath"]}])
            else:
                execution("build", system, group, "default", build(f"{system}-{group}"), checks=[])
        execution("build", system, "runtime", "runtime-proof", runtime_result,
                  checks=[{"name": "runtime-proof", "drvPath": runtime_result["drvPath"]}])
    application = {"name": "native-proof", "reportFile": "proof.json", "reportCheckArguments": ["--check-report", "proof.json"]}
    plan["x86_64-linux"]["nativeApplications"] = [application]
    changed = copy.deepcopy(plan)
    target = changed["x86_64-linux"]
    checks = target["inventory"]["inventory"]
    checks[0]["drvPath"] = "/nix/store/changed.drv"
    assert "No coverage changes." in coverage_summary(plan, changed)
    target["outputMembers"] = {"packages": ["nested.old"]}
    summary = coverage_summary(plan, changed)
    assert "Base plan lacks" in summary and "Added" not in summary
    plan["x86_64-linux"]["outputMembers"] = {"packages": ["nested.`\n::error::<img>"]}
    summary = coverage_summary(changed, plan)
    assert 'Removed (1)' in summary and '"nested.old"' in summary
    assert 'Added (1)' in summary and 'nested.\\u0060\\n' in summary and '<img>' not in summary
    removed = [f"package-{i:02d}" for i in range(21)] + ["nested." * 18 + "last"]
    target["outputMembers"]["packages"] = removed
    summary = coverage_summary(changed, plan)
    assert all(f'`"{name}"`' in summary for name in removed)
    del target["outputMembers"], plan["x86_64-linux"]["outputMembers"]
    target["verificationRequirements"] = {"contract": "fast"}
    assert "obligation:" in coverage_summary(plan, changed)
    assert "obligation:" in coverage_summary(changed, plan)
    target["verificationOwners"] = {"contract": ["clusters.home / media-ingress", "hosts.builder"]}
    retained = copy.deepcopy(changed)
    retained["x86_64-linux"]["verificationOwners"]["contract"].pop()
    summary = coverage_summary(changed, retained)
    assert "Lost owners or changed verification (1)" in summary and "hosts.builder" in summary
    assert "<details>" not in summary and "clusters.home / media-ingress" in summary
    assert "<details>" in coverage_summary(retained, changed)
    retained["x86_64-linux"]["nativeApplications"][0]["requirements"] = {"docker": True, "ownedStorage": True}
    for remaining in ({"docker": True}, {"docker": True, "ownedStorage": False}):
        reduced = copy.deepcopy(retained)
        reduced["x86_64-linux"]["nativeApplications"][0]["requirements"] = remaining
        summary = coverage_summary(retained, reduced)
        assert "Lost owners or changed verification (1)" in summary and "ownedStorage" in summary
        assert "<details>" not in summary
    for field in ("reportFile", "reportCheckArguments"):
        reduced = copy.deepcopy(retained)
        del reduced["x86_64-linux"]["nativeApplications"][0][field]
        summary = coverage_summary(retained, reduced)
        assert field in summary and "native-proof" in summary and "<details>" not in summary
    checks[0]["name"] = "renamed`\n::error::<img>"
    checks[1]["runtime"] = False
    target["groups"].remove("packages")
    target["nativeApplications"].clear()
    summary = coverage_summary(plan, changed)
    assert 'Removed (3)' in summary and '"contract"' in summary and '"native-proof"' in summary
    assert 'Lost owners or changed verification (1)' in summary and 'class: `"runtime"` → `"fast"`' in summary
    assert summary.index("Removed (3)") < summary.index("Lost owners") < summary.index("<details>")
    assert 'Added (1)' in summary and 'renamed\\u0060\\n' in summary
    assert "::error::" not in summary and "<img>" not in summary
    for platform in plan.values():
        platform["outputMembers"] = {g: ["default"] for g in platform["groups"] if g != "checks"}
    report_key = ("x86_64-linux", "native-proof", "proof.json")
    reports = {report_key: b'{"actual": "bytes"}\n'}
    execution("native", "x86_64-linux", "native-proof", "", build("native-proof"),
              checks=[], application=application | {"system": "x86_64-linux"}, program="/nix/store/native-proof/bin/native-proof",
              runner={"os": "linux", "image": "1", "kernel": "2", "docker": "3"},
              reportSha256=hashlib.sha256(reports[report_key]).hexdigest())
    plan["x86_64-linux"]["nativeArtifacts"] = {"native-proof": artifacts[-1]["artifact"].copy()}
    execution("bootstrap", "aarch64-linux", "darwinLinuxBuilder", "", build("darwin-linux-builder"), checks=[])
    proof = account(plan, inventories, receipts, reports, artifacts)
    inputs = proof["native-proof"]
    args = [inputs[k] for k in ("application", "artifact", "runner")]
    assert matches(inputs, *args) and not matches(None, *args)
    for index, delta in enumerate(({"arguments": ["--scoped"]}, {"drvPath": "/nix/store/new.drv"}, {"image": "2"})):
        changed = args.copy()
        changed[index] = changed[index] | delta
        assert not matches(inputs, *changed)
    reuse = {"native-proof": {"runner": args[2]}}
    def replay(prior, selection):
        return account(plan, inventories, receipts[:-2] + receipts[-1:], {},
                       artifacts[:-2] + artifacts[-1:], prior=prior, reuse=selection)
    assert replay(proof, reuse) == proof
    selected = {"native-proof": reuse["native-proof"] | {"run": "2"}}
    candidates = [{"run": "1", "results": {}}, {"run": "2", "results": proof}]
    assert selected_prior(candidates, selected, [args[2] | {"kernel": "other"}, args[2]]) == proof
    try:
        selected_prior(candidates, selected, [args[2] | {"kernel": "other"}])
    except ValueError:
        pass
    else:
        raise AssertionError("unobserved runner accepted")
    for prior, selection in (({}, reuse), (proof, {}), (proof, reuse | {"other": {}}),
                             ({"native-proof": inputs | {"artifact": build("wrong")}}, reuse)):
        try:
            replay(prior, selection)
        except ValueError:
            continue
        raise AssertionError("unbound native proof accepted")

    # One cache hit must replace precisely its own executor, not waive it.
    index = next(i for i, r in enumerate(receipts) if r["group"] == "runtime" and r["system"] == "x86_64-linux")
    entry = {"name": "runtime-proof", "artifact": artifacts[index]["artifact"], "build": receipts[index]["build"]}
    def cached(items):
        return account(plan, inventories, receipts[:index] + receipts[index+1:], reports,
                       artifacts[:index] + artifacts[index+1:], preflight={"checks": items})
    assert cached([entry]) == proof

    # Different trusted runs supply native and build results. Resolve each
    # partition independently, then require the same complete accounting.
    history = [{"run": "1", "results": proof, "builds": []},
               {"run": "2", "results": {}, "builds": [r for r in receipts if r["role"] != "native"]}]
    def groups(system):
        return {a["group"]: {a["group"]: {a["check"]: a["artifact"]}} for a in artifacts
                if a["system"] == system and a["role"] == "build" and a["group"] != "runtime"}
    arm, mac, x86 = "aarch64-linux", "aarch64-darwin", "x86_64-linux"
    rows, apps, choices = partition(plan, "pull_request", history, [args[2]])
    assert not apps and {r["system"] for r in rows} == {arm, mac}
    assert partition(plan, "pull_request", history, [])[1] == [args[0]]
    new_plan = copy.deepcopy(plan)
    new_plan[x86]["nativeArtifacts"]["native-proof"]["drvPath"] = "/nix/store/changed.drv"
    assert partition(new_plan, "pull_request", history, [args[2]])[1] == [args[0]]
    builder = artifacts[-1]
    darwin, rows, transfer = darwin_plan(groups(mac), {"inventory": inventories[mac]}, builder, history)
    assert not rows and not transfer and builder in darwin["artifacts"]
    # Every registration must reach one lane, even as the fleet grows
    # past the worker budget or shrinks below it.
    for count in (0, 2, 5, 13):
        parts = [{"count": count, "entries": [i] if i < count else []}
                 for i in range(max(count, 5))]
        for lane in range(5):
            assigned = [i for batch in batches(lane, 5, parts.__getitem__) for i in batch]
            assert assigned == [i for i in range(count) if i % 5 == lane]
    registration = inventories[x86]["runtime"][0]
    candidate = dict(index=0, name=entry["name"], artifact=entry["artifact"], inventory=registration,
                     requirements=registration["requirements"])
    resolve([candidate], history)
    platform = plan[x86] | {"priority": []}
    for incomplete in ([], [[candidate.copy()], [candidate.copy()]]):
        try:
            join(platform, incomplete)
        except ValueError:
            continue
        raise AssertionError("missing or duplicated runtime batch accepted")
    preflight = join(platform, [[], [candidate]])
    assert not dispatch([candidate]) and preflight["checks"][0]["reusedFrom"] == "2"
    misses = [candidate | {"name": name, "priority": i, "alternatives": {}}
              for i, name in enumerate(("other", "slow"))]
    for miss in misses:
        del miss["build"], miss["reusedFrom"]
    assert [r["check"] for r in dispatch([candidate, *misses])] == ["slow", "other"]
    declarations = darwin["artifacts"] + [a for a in artifacts if a["role"] == "build"
                                           and (a["system"] != mac or a["group"] == "runtime")
                                           and not (a["system"] == x86 and a["group"] == "runtime")]
    partial = inventories | {x86: {k: inventories[x86][k] for k in ("fast", "unsupported")}}
    def joined(projection):
        return account(plan, partial, [lookup(history, d) for d in declarations], {}, declarations,
                       prior=selected_prior(history, choices, [args[2]]), reuse=choices,
                       preflight=projection, proofs=history)
    assert joined(preflight) == proof
    try:
        joined(preflight | {"inventory": [], "checks": []})
    except ValueError:
        pass
    else:
        raise AssertionError("runtime worker silently removed a registered test")
    # Feed the same worker output through disk and the final verifier for
    # cold, partial and fully reused work, independent of batch boundaries.
    batch = []
    for system in plan:
        outputs = groups(system)
        fast = outputs.pop("checks")["checks"]
        batch.extend(check_members(system, {"fast": fast, "outputs": outputs}))
    other = [a for a in artifacts if a["role"] != "build" or a["group"] == "runtime"]
    other_keys = {key(a) for a in other}
    other_receipts = [r for r in receipts if key(r) in other_keys]
    results = {r["build"][0]["drvPath"]: r["build"][0] for r in receipts}
    built = [r for r in receipts if key(r) not in other_keys]
    with TemporaryDirectory() as scratch:
        root = Path(scratch)
        def save(name, obj):
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(obj if isinstance(obj, bytes) else json.dumps(obj).encode())
        save("required-check-inventory-1/check-inventory.json", plan)
        save("ci-receipt-other-1/groups.json", dict(receipts=other_receipts, artifacts=other, inventories=inventories))
        save("native-x86_64-linux-native-proof-1/proof.json", reports[report_key])
        for known in ([], built[::2], built):
            prior = [{"run": "3", "builds": known}] if known else []
            for lanes in (1, 3):
                for lane in range(lanes):
                    bundle, missing = resolve_outputs(batch[lane::lanes], prior)
                    record_builds(bundle, missing, results, ())
                    save(f"ci-receipt-{lane}-1/groups.json", bundle)
                assert account(*load(root, "1"), proofs=prior) == proof
                for lane in range(lanes):
                    (root / f"ci-receipt-{lane}-1/groups.json").unlink()
    mixed = groups(arm)["packages"]
    mixed["packages"]["extra"] = build("changed")
    hits, misses = resolve_outputs(declared(arm, mixed), history)
    assert [r["check"] for r in misses] == ["extra"] and len(hits["receipts"]) == 1
    combined = groups(mac)
    combined["tools"] = combined.pop("packages") | combined.pop("futureOutputGroup")
    graph = {"inventory": inventories[mac]}
    # On main, checks run independently. Delegate the entire tools batch
    # whether ARM can transfer the other recipes or the Mac must evaluate.
    outputs = {name: members for name, members in combined.items() if name != "checks"}
    for projection in (outputs, dict.fromkeys(outputs)):
        _, ordinary, _ = darwin_plan(projection, {}, builder, [])
        assert {r["group"] for r in ordinary} == {"tools", "darwinConfigurations"}
        _, separate, staged = darwin_plan(projection, {}, builder, [], "tools")
        assert [r["group"] for r in separate] == ["darwinConfigurations"]
        if projection["darwinConfigurations"] is None:
            assert not staged
        else:
            assert set(staged) == {"darwinConfigurations"}
            assert staged["darwinConfigurations"]["members"] == outputs["darwinConfigurations"]
    pushed = {s: p | {"priority": []} for s, p in plan.items()}
    normal = partition(pushed, "push")[0]
    dedicated = partition(pushed, "push", delegated={arm: "packages", x86: "packages", mac: "tools"})[0]
    assert {r["system"] for r in normal if r["group"] == "packages"} == {arm, x86}
    assert dedicated == [r for r in normal if r["group"] != "packages"]
    _, rows, transfer = darwin_plan(combined, graph, builder, history)
    assert not rows and not transfer
    changed_check = build("changed-check")
    combined["checks"]["checks"]["added"] = changed_check
    _, rows, transfer = darwin_plan(combined, graph, builder, history)
    assert [r["group"] for r in rows] == ["checks"] and transfer["checks"]["paths"] == [changed_check["drvPath"]]
    del combined["checks"]["checks"]["added"]
    combined["tools"]["packages"]["extra"] = build("changed")
    _, rows, transfer = darwin_plan(combined, graph, builder, history)
    assert [r["group"] for r in rows] == ["tools"] and transfer["tools"]["paths"] == [build("changed")["drvPath"]]
    # A complete transfer shares one Mac, without transferring already proven
    # outputs or double-counting them if the worker must evaluate locally.
    combined["checks"]["checks"]["added"] = changed_check
    bootstrap, rows, transfer = darwin_plan(combined, graph, builder, history)
    worker, = rows
    assert worker["includeOutputs"] and not worker["linuxBuilder"]
    assert bootstrap["artifacts"] == [builder] and not bootstrap["inventories"]
    assert set(bootstrap["inactiveGroups"]) == {"tools", "darwinConfigurations"}
    assert set(transfer) == {"checks"}
    payload = transfer["checks"]
    separate = [d for categories in combined.values() for d in declared(mac, categories)]
    imported = check_members(mac, dict(fast=payload["members"]["checks"], outputs=payload["outputs"]))
    assert sorted(imported, key=key) == sorted(separate, key=key)
    _, missing = resolve_outputs(imported, history)
    assert sorted(payload["paths"]) == sorted(d["artifact"]["drvPath"] for d in missing)
    assert {d["check"] for d in missing} == {"added", "extra"}
    bootstrap, rows, transfer = darwin_plan(combined, graph, builder, [])
    assert len(rows) == 1 and rows[0]["linuxBuilder"] and not bootstrap["artifacts"]
    split = combined | {"tools": None}
    _, rows, transfer = darwin_plan(split, graph, builder, history)
    assert {r["group"] for r in rows} == {"checks", "tools"} and "outputs" not in transfer["checks"]
    fallback, rows, transfer = darwin_plan(dict.fromkeys(groups(mac)), {}, builder, history)
    worker, = rows
    assert worker["group"] == "checks" and worker["includeOutputs"] and worker["linuxBuilder"]
    assert not transfer and not fallback["inventories"] and builder not in fallback["artifacts"]
    with TemporaryDirectory() as scratch:
        root = Path(scratch)
        save("required-check-inventory-1/check-inventory.json", plan)
        save("ci-receipt-bootstrap-1/groups.json", fallback)
        mac_batch = [d for d in batch if d["system"] == mac]
        current, _ = resolve_outputs(mac_batch, history)
        save("ci-receipt-aarch64-darwin-checks-group-1/groups.json", current)
        save("check-inventory-aarch64-darwin-checks-1/check-inventory.json", inventories[mac])
        stale, _ = resolve_outputs(declared(mac, groups(mac)["packages"]), history)
        save("ci-receipt-aarch64-darwin-packages-group-1/groups.json", stale)
        _, actual, carried, _, observed = load(root, "1", pr_retry=True)
        assert actual == {mac: inventories[mac]} and observed == mac_batch and carried == current["receipts"]
        # A bootstrap-only retry must also retire the previous check inventory.
        save("ci-receipt-bootstrap-1/groups.json", darwin)
        _, actual, carried, _, observed = load(root, "1", pr_retry=True)
        assert actual == darwin["inventories"] and carried == darwin["receipts"] and observed == darwin["artifacts"]
    # A partially resolved projection must not rebuild or double report its hits.
    unresolved = dict.fromkeys(groups(mac))
    unresolved["checks"] = groups(mac)["checks"]
    partial, rows, transfer = darwin_plan(unresolved, graph, builder, history)
    assert {r["group"] for r in rows} == set(unresolved) - {"checks"}
    assert not transfer and partial["inventories"][mac] == inventories[mac]
    # Independent runs never include checks here; keep their workers separate.
    del unresolved["checks"]
    _, rows, _ = darwin_plan(unresolved, {}, builder, [])
    assert {r["group"] for r in rows} == set(unresolved)
    _, rows, _ = darwin_plan({"checks": None, "tools": None}, {}, builder, history)
    assert len(rows) == 1 and rows[0]["includeOutputs"] and not rows[0]["linuxBuilder"]

    previous = [{"run": "7", "builds": receipts}]
    reused = copy.deepcopy(receipts)
    reused[0]["reusedFrom"] = "7"
    assert account(plan, inventories, reused, reports, artifacts, proofs=previous) == proof
    for wrong in ([], [{"run": "8", "builds": receipts}], [{"run": "7", "builds": receipts[1:]}],
                  [{"run": "7", "builds": [receipts[0] | {"build": [build("replacement")]}]}]):
        try:
            account(plan, inventories, reused, reports, artifacts, proofs=wrong)
        except ValueError:
            continue
        raise AssertionError("unbound build evidence accepted")
    for wrong in ([], [entry, entry], [entry | {"build": [build("other")]}], [entry | {"artifact": build("other")}]):
        try:
            cached(wrong)
        except ValueError:
            continue
        raise AssertionError("invalid cache inventory accepted")

    blocked = [{"run": "9", "builds": [], "failed": [artifacts[index]]}]
    retry = dict(name=entry["name"], artifact=entry["artifact"], priority=0, requirements={})
    resolve([retry], blocked)
    assert dispatch([retry])[0]["fresh"] and "build" not in retry
    try:
        account(plan, inventories, receipts[:index] + receipts[index+1:], reports,
                artifacts[:index] + artifacts[index+1:], preflight={"checks": [entry]}, proofs=blocked)
    except ValueError as error:
        assert "fresh execution" in str(error)
    else:
        raise AssertionError("a signed cache hit erased a newer runtime failure")
    rerun = copy.deepcopy(receipts)
    rerun[index]["fresh"] = True
    assert account(plan, inventories, rerun, reports, artifacts, preflight={"checks": [retry]}, proofs=blocked) == proof

    rewind_receipts = copy.deepcopy(receipts)
    rewind_artifacts = copy.deepcopy(artifacts)
    alternative = build("rewind-runtime")
    rewind_receipts[index].update(vendor="amd", build=[alternative],
                                  checks=[{"name": "runtime-proof", "drvPath": alternative["drvPath"]}])
    rewind_artifacts[index]["artifact"] = alternative
    cold = {"name": entry["name"], "artifact": entry["artifact"], "rewind": True,
            "alternatives": {"amd": alternative}}
    def on_rewind(check):
        return account(plan, inventories, rewind_receipts, reports, rewind_artifacts, preflight={"checks": [check]})
    assert on_rewind(cold) == proof
    for wrong in (cold | {"rewind": False}, cold | {"alternatives": {"amd": build("other")}}):
        try:
            on_rewind(wrong)
        except ValueError:
            continue
        raise AssertionError("unqualified alternative accepted")

    # A portable command runs once, while a shared Kubernetes policy still
    # needs independently built input digests on every platform.
    def with_extra(field, value):
        p, inv, rs, ds = copy.deepcopy((plan, inventories, receipts, artifacts))
        for system in p:
            extra = inv[system]["fast"][0] | {"name": "extra", field: value}
            for part in ("fast", "inventory"):
                inv[system][part].append(extra)
                p[system]["inventory"][part].append({k: v for k, v in extra.items() if k != "drvPath"})
        for r in rs:
            if r["group"] == "checks":
                if field == "sharedPolicy":
                    r["binding"] = "0" * 64
                if r["system"] == x86:
                    rs.append(r | {"check": "extra", "checks": [r["checks"][0] | {"name": "extra"}]})
                    ds.append(next(a for a in ds if key(a) == key(r)) | {"check": "extra"})
                    break
        return p, inv, rs, ds

    for field, value in (("sharedPolicy", "contract"), ("portable", "1" * 64)):
        p, inv, rs, ds = with_extra(field, value)
        assert account(p, inv, rs, reports, ds) == proof
        if field == "sharedPolicy":
            rs[0]["binding"] = "1" * 64
        else:
            for part in ("fast", "inventory"):
                p[mac]["inventory"][part][-1][field] = inv[mac][part][-1][field] = "2" * 64
        try:
            account(p, inv, rs, reports, ds)
        except ValueError:
            continue
        raise AssertionError("mismatched platform proof accepted")

    # A smaller configured fleet drops both the platform and its bootstrap.
    smaller = {s: p for s, p in plan.items() if s != "aarch64-darwin"}
    def keep(rows):
        return [r for r in rows if r["system"] in smaller and r["role"] != "bootstrap"]
    assert account(smaller, {s: inventories[s] for s in smaller}, keep(receipts), reports, keep(artifacts)) == proof
    # The same partial results can seed reuse, never satisfy the full gate.
    observed = (plan, {s: inventories[s] for s in smaller}, receipts[1:], reports, artifacts[1:])
    assert account(*observed, observations=True) == proof
    retry = [r | {"attempt": 1 if r["role"] == "native" else 2} for r in receipts]
    current, paired = current_observations(retry, artifacts, 2)
    overwritten = {report_key: b'failed retry diagnostics'}
    assert not account(plan, inventories, current, overwritten, paired, observations=True)
    assert fresh_results(current, {}, 2)["builds"] == [r for r in retry if r["role"] != "native"]
    try:
        account(plan, inventories, retry, overwritten, artifacts)
    except ValueError:
        pass
    else:
        raise AssertionError("overwritten report satisfied the full gate")
    for broken in (observed, (plan, inventories, receipts[1:], reports, artifacts[1:])):
        try:
            account(*broken)
        except ValueError:
            continue
        raise AssertionError("incomplete execution passed the gate")
    for wrong in (artifacts[2:], [*artifacts[1:], artifacts[1]], artifacts[:-1]):
        try:
            account(plan, inventories, receipts[1:], reports, wrong, observations=True)
        except ValueError:
            continue
        raise AssertionError("accepted unpaired evidence")

    def refuses(p=plan, i=inventories, r=receipts, b=reports, a=artifacts):
        try:
            account(p, i, r, b, a)
        except (ValueError, KeyError, TypeError):
            return
        raise AssertionError("invalid full CI accounting was accepted")
    refuses(p=new_plan)
    more = copy.deepcopy(plan)
    more[mac]["outputMembers"]["packages"].append("extra")
    refuses(p=more)
    more[mac]["outputMembers"]["packages"] = ["default", "default"]
    refuses(p=more)
    for index in range(len(receipts)):
        refuses(r=receipts[:index] + receipts[index + 1:])
    refuses(r=receipts + [receipts[0]])
    refuses(a=artifacts[:-1])
    refuses(a=artifacts + [artifacts[0]])
    # Every declared executor rejects a different successful build, even when a
    # native replacement supplies a program inside that unrelated output.
    unrelated = build("unrelated-successful-build")
    for index, receipt in enumerate(receipts):
        replacement = copy.deepcopy(receipts)
        replacement[index]["build"] = [unrelated]
        if receipt["role"] == "native":
            replacement[index]["program"] = "/nix/store/unrelated-successful-build/bin/native-proof"
        refuses(r=replacement)
    replacement = copy.deepcopy(receipts)
    replacement[-2]["program"] = "/nix/store/native-proof/bin/other-program"
    refuses(r=replacement)
    replacement = copy.deepcopy(receipts)
    replacement[0]["build"][0]["outputs"]["out"] = "/nix/store/unrelated-output"
    refuses(r=replacement)
    refuses(p={s: p for s, p in plan.items() if s != "aarch64-linux"})
    refuses(i={s: i for s, i in inventories.items() if s != "aarch64-darwin"})
    replacement = copy.deepcopy(receipts)
    replacement[0]["checks"][0]["drvPath"] = "/nix/store/replacement.drv"
    refuses(r=replacement)
    replacement = copy.deepcopy(receipts)
    replacement[-2]["program"] = "/nix/store/unbuilt/bin/native-proof"
    refuses(r=replacement)
    replacement = copy.deepcopy(receipts)
    replacement[-2]["application"]["reportCheckArguments"] = ["--scoped"]
    refuses(r=replacement)
    refuses(b={})
    refuses(b={report_key: b"changed bytes"})
    metadata_path_self_test()
    print("full CI accounting refuses omissions, replacements, scope and changed report bytes; "
          "metadata accepts internal links and rejects outside file/ancestor links before opening bytes")


def test_evidence():
    now = datetime(2026, 1, 2, tzinfo=timezone.utc).timestamp()
    repo = {'full_name': REPO}
    run = dict(id=123, event='push', head_branch='main', head_sha='a' * 40, path='.github/workflows/ci.yml',
               repository=repo, head_repository=repo, run_attempt=1, status='completed', conclusion='success',
               created_at='2026-01-01T23:00:00Z')
    base = 'b' * 40
    assert _trusted(run, now) and _trusted(run | dict(event='schedule'), now)
    for change in (dict(event='pull_request'), dict(head_branch='topic'), dict(run_attempt=0),
                   dict(head_repository=None), dict(conclusion='cancelled'), dict(path='other.yml'),
                   dict(status='queued'), dict(created_at='2026-01-02T00:00:01Z')):
        assert not _trusted(run | change, now)
    assert not _trusted(run, now + HISTORY)
    identity = dict(role='build', system='x86_64-linux', group='packages', check='vm')
    artifact = dict(drvPath='/nix/store/a-vm.drv', outputs={'out': '/nix/store/b-vm'})
    declaration = identity | dict(artifact=artifact)
    native = declaration | dict(role='native', group='app', check='')
    prior = dict(artifact=artifact, application={'system': identity['system']})
    proof = dict(format=FORMAT, run='123', attempt=1, source=run['head_sha'], event='push', plan={'x86_64-linux': {}},
                 results={'app': prior}, builds=[identity | dict(build=[artifact])])

    def packed(value):
        buf = BytesIO()
        with ZipFile(buf, 'w') as archive:
            archive.writestr('proof.json', json.dumps(value))
        data = buf.getvalue()
        return dict(digest='sha256:' + hashlib.sha256(data).hexdigest()), data

    item, data = packed(proof)
    good = _proof(run, item, data)
    for version in (None, 'incompatible'):
        try:
            _proof(run, *packed(proof | dict(format=version)))
        except ValueError:
            continue
        raise AssertionError('accepted evidence from an incompatible verifier')
    # A different main revision can supply exact outputs but not the base coverage plan.
    other = _select([good], base, now)
    assert not other[0]['plan'] and lookup(other, declaration)['reusedFrom'] == '123'
    inherited = proof | dict(builds=[proof['builds'][0] | dict(reusedFrom='99')])
    try:
        _proof(run, *packed(inherited))
    except ValueError:
        pass
    else:
        raise AssertionError('inherited success accepted as independent')
    for origin, payload in ((run | dict(id=124), data), (run | dict(head_sha=base), data),
                            (run | dict(event='schedule'), data), (run, data + b'changed')):
        try:
            _proof(origin, item, payload)
        except ValueError:
            continue
        raise AssertionError('accepted mismatched origin or digest')
    stale = good | dict(created=now - DAY, source=base)
    recent = [good | dict(run=str(i), builds=[]) for i in range(10)]
    proofs = _select([*recent, stale], base, now)
    assert proofs[0]['source'] == base and not proofs[0]['results'] and proofs[1]['results']
    assert lookup(proofs, declaration)['reusedFrom'] == '123'
    for change in (dict(role='bootstrap'), dict(check='other'), dict(artifact=artifact | dict(outputs={})),
                   dict(artifact=artifact | dict(drvPath='/nix/store/c-vm.drv'))):
        assert not lookup(proofs, declaration | change)
    assert not _select([good | dict(created=now - HISTORY)], base, now)
    assert _proof(run | dict(conclusion='failure'), item, data) is None
    failure = dict(format=FORMAT, run='123', attempt=1, event='push', source=run['head_sha'], partial=True,
                   failed=[declaration, native], builds=[], results={}, plan={})
    failed = _proof(run | dict(conclusion='failure'), *packed(failure))
    assert lookup(_select([failed | dict(failed=[native]), good], base, now), declaration)
    assert not _select([failed, good], base, now)
    assert lookup(_select([good, failed], base, now), declaration)
    vm = declaration | dict(group='runtime')
    passed = good | dict(builds=[identity | dict(group='runtime', build=[artifact])])
    bad = failed | dict(failed=[vm])
    assert failed_runtime(_select([bad, passed], base, now), vm)
    assert not failed_runtime(_select([passed, bad], base, now), vm)
    partial = proof | dict(partial=True, failed=[vm])
    selected = _select([partial | dict(created=now), passed], base, now)
    assert failed_runtime(selected, vm) and lookup(selected, declaration)
    with TemporaryDirectory() as scratch:
        root = Path(scratch)
        folder = root / 'failures'
        folder.mkdir()
        single = folder / 'failed.json'
        single.write_text(json.dumps([vm]))
        assert failures(root) == [vm]
        for i, item in enumerate([vm, native]):
            path = folder / str(i)
            path.mkdir()
            (path / 'failed.json').write_text(json.dumps([item]))
        single.unlink()
        assert sorted(failures(root), key=key) == [vm, native]
    red = run | dict(conclusion='failure')
    assert lookup([_proof(red, *packed(partial))], declaration)
    retry = run | dict(run_attempt=2)
    assert not _proof(red, *packed(partial), superseded=True)['builds']
    first = _proof(red, *packed(failure), superseded=True)
    second = _proof(red | dict(run_attempt=2), *packed(failure | dict(attempt=2, failed=[vm])))
    history = _select([second, first, good, passed], base, now)
    assert failed_runtime(history, vm) and not lookup(history, declaration)
    try:
        _proof(retry, *packed(partial))
    except ValueError:
        pass
    else:
        raise AssertionError('proof assigned to another attempt')
    assert _proof(retry, *packed(proof | dict(attempt=2)))['builds'] == proof['builds']
    # Retrying a failed member does not erase that failure from this independent run.
    retried = _proof(retry, *packed(proof | dict(attempt=2, failed=[declaration])))
    assert not lookup(_select([retried, good], base, now), declaration)
    downstream = _proof(retry | dict(conclusion='failure'),
                        *packed(proof | dict(attempt=2, partial=False, failed=[vm])))
    assert not downstream['builds'] and not downstream['results'] and not downstream['plan']
    assert failed_runtime(_select([downstream, passed], base, now), vm)
    # Run A passes one VM and a native app. B fails them. Retrying only A's
    # package must not make the old VM or app newer than B's failures.
    carried = [passed['builds'][0] | dict(attempt=1), native | dict(attempt=1)]
    current = proof['builds'][0] | dict(attempt=2)
    fresh = fresh_results([*carried, current], proof['results'], 2)
    refreshed = _proof(retry, *packed(proof | fresh | dict(attempt=2)))
    selection = _select([refreshed, bad | dict(failed=[vm, native]), passed], base, now)
    assert failed_runtime(selection, vm) and not any(p['results'] for p in selection)
    assert lookup(selection, declaration)['reusedFrom'] == '123'
    print('Main proof origin, age limits, failure precedence and exact build identity controls passed.')


def test_mixed_batch():
    from unittest.mock import patch

    good = dict(drvPath='/nix/store/good.drv', outputs={'out': '/nix/store/good'})
    bad = dict(drvPath='/nix/store/bad.drv', outputs={'out': '/nix/store/bad'})
    # Fail the first future in sorted order, regardless of which thread finishes first.
    for failure in (subprocess.CalledProcessError(1, 'nix'), OSError('exec failed'),
                    b'invalid JSON', b'[]', json.dumps([good]), json.dumps([bad | {'outputs': {}}])):
        def build(args):
            if args[-1] == good['drvPath'] + '^*':
                return json.dumps([good])
            assert args[-1] == bad['drvPath'] + '^*'
            if isinstance(failure, Exception):
                raise failure
            return failure

        with TemporaryDirectory() as tmp, patch.dict(os.environ, CHECK='', PROOF_DIGEST=''):
            root = Path(tmp)
            (root / 'output-projection.json').write_text(json.dumps({'packages': {'bad': bad, 'good': good}}))
            with patch('subprocess.check_output', build):
                try:
                    build_outputs(root, 'x86_64-linux', 'packages')
                except SystemExit as error:
                    assert error.code
                else:
                    raise AssertionError('mixed batch passed')
            bundle = json.loads((root / 'groups.json').read_bytes())
            assert [d['artifact'] for d in bundle['artifacts']] == [good]
            assert [r['build'] for r in bundle['receipts']] == [[good]]
            assert [d['artifact'] for d in json.loads((root / 'failed.json').read_bytes())] == [bad]


def test_timing():
    from io import StringIO

    path = "/nix/store/" + "a" * 32 + "-example"
    events = [
        {"action": "start", "type": 105, "id": 1, "fields": [path + ".drv", "", 1, 1]},
        {"action": "start", "type": 108, "id": 2, "fields": [path, "private-url"]},
        {"action": "start", "type": 100, "id": 3, "fields": [path]},
        {"action": "stop", "id": 3},
        {"action": "result", "type": 101, "id": 1, "fields": ["build log"]},
        {"action": "stop", "id": 2},
        {"action": "msg", "level": 0, "msg": "failure"},
        {"action": "stop", "id": 1},
    ]
    stderr = StringIO()
    lines = ["@nix " + json.dumps(event) for event in events] + ["real 5\n"]
    builds = set()
    substitutions = set()
    consume(lines[:3], StringIO(), substitutions=substitutions)
    assert not substitutions
    report = consume(lines, stderr, iter([0, 1, 3, 5]).__next__, builds, substitutions)
    assert substitutions == {path}
    assert builds == {path + ".drv"}
    assert stderr.getvalue() == "example.drv> build log\nfailure\nreal 5\n"
    name = os.path.basename(path)
    assert f"Build activities: 1 timed\n- 5.00s `{name}.drv`" in report
    assert f"Substitution activities: 1 timed\n- 2.00s `{name}`" in report
    assert not any(text in report for text in ("private-url", "build log", "failure"))
    builds.clear()
    for bad in ["/other/" + name + ".drv", path + "/nested.drv", path, None, {}]:
        events[0]["fields"] = [bad]
        consume(["@nix " + json.dumps(e) for e in (events[0], events[-1])], stderr, builds=builds)
    consume(lines[:1], stderr, builds=builds)  # unfinished
    assert not builds


def test_cache_transfers():
    with TemporaryDirectory() as tmp:
        inputs = Path(tmp)
        inventory = inputs / "check-inventory-x86_64-linux-checks-7"
        inventory.mkdir()
        path = "/nix/store/" + "a" * 32 + "-client"
        (inventory / "rewind-inputs.json").write_text("[]")
        worker = inputs / "ci-receipt-vm-7"
        worker.mkdir()
        (worker / "cache-id").write_text("42")
        receipt = dict(role="build", attempt=1, group="runtime", system="x86_64-linux", check="vm",
                       build=[{"outputs": {"out": path}}])
        (worker / "groups.json").write_text(json.dumps({"receipts": [receipt]}))
        (worker / "candidate").mkdir()
        (worker / "candidate/roots").write_text(path + "\n")
        assert cache_transfers(inputs, "7", 1)[0] == {"42": path + "\n"}
        assert not cache_transfers(inputs, "7", 2)[0]
        (worker / "candidate/roots").write_text(path + "\n" + path + "-undeclared\n")
        try:
            cache_transfers(inputs, "7", 1)
        except ValueError as error:
            assert str(error) == "undeclared cache root"
        else:
            raise AssertionError("unrelated output authorized for fleet publication")


if __name__ == "__main__":
    test_verification()
    test_evidence()
    test_mixed_batch()
    test_timing()
    test_cache_transfers()
