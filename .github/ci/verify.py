"""Join Nix's full hosted plan with successful builds, execution and report bytes."""

import copy
import hashlib
import json
import os
import re
from pathlib import Path
import shutil
import sys
from tempfile import TemporaryDirectory


def require(condition, message):
    if not condition:
        raise ValueError(message)


def key(receipt):
    return tuple(receipt[field] for field in ("role", "system", "group", "check"))


def runners(root):
    return [json.loads(p.read_bytes()) for p in (root / "runners").glob("*/runner.json")]


def selected_prior(proofs, reuse, current):
    prior = {}
    for name, selection in reuse.items():
        require(selection["runner"] in current, "native proof is not for a current runner")
        run, = [p for p in proofs if p["run"] == selection["run"]]
        prior[name] = run["results"][name]
    return prior


def matches(proof, application, artifact, runner):
    return (proof is not None and proof["application"] == application
            and proof["artifact"] == artifact and proof["runner"] == runner
            and all(runner.get(k) for k in ("os", "image", "kernel", "docker")))


def runtime_receipts(preflight, inventories, receipts, artifacts):
    system = "x86_64-linux"
    checks = {entry["name"]: entry for entry in preflight["checks"]}
    registered = {entry["name"]: entry["drvPath"] for entry in inventories[system]["runtime"]}
    require(len(checks) == len(preflight["checks"]) and
            {name: entry["artifact"]["drvPath"] for name, entry in checks.items()} == registered,
            "runtime preflight differs from platform inventory")
    for name, entry in checks.items():
        if "build" in entry:
            identity = dict(role="build", group="runtime", check=name, system=system)
            artifacts.append(identity | {"artifact": entry["artifact"]})
            receipts.append(identity | {"build": entry["build"], "reusedFrom": entry.get("reusedFrom"),
                                        "checks": [{"name": name, "drvPath": registered[name]}]})
    return checks


def shared_checks(inventory):
    return {e["name"]: e["sharedPolicy"] for e in inventory["fast"] if e.get("sharedPolicy")}


def executed(inventory, system):
    return [e for e in inventory["fast"] if system == "x86_64-linux"
            or not (e.get("sharedPolicy") or e.get("portable"))]


def portable_checks(inventory):
    return {e["name"]: e["portable"] for e in inventory["fast"] if e.get("portable")}


def account(plan, inventories, receipts, reports, artifacts, *, prior=None, reuse=None, preflight=None, proofs=()):
    require("x86_64-linux" in plan and set(plan) == set(inventories), "missing or unexpected platform inventory")
    expected = {}
    verified = {}
    reuse = reuse or {}
    runtime = {}
    if preflight is not None:
        # PR workers evaluate disjoint partitions. Check the joined inventory
        # against the independent full plan below, including every capability.
        partial = inventories["x86_64-linux"]
        if set(partial) == {"fast", "unsupported"}:
            parts = partial | {"runtime": preflight["inventory"]}
            entries = parts["fast"] + parts["runtime"] + parts["unsupported"]
            inventories = inventories | {"x86_64-linux": parts | {
                "inventory": sorted(entries, key=lambda e: e["name"])}}
        receipts, artifacts = receipts.copy(), artifacts.copy()
        runtime = runtime_receipts(preflight, inventories, receipts, artifacts)
    policies = shared_checks(inventories["x86_64-linux"])
    portable = portable_checks(inventories["x86_64-linux"])
    require(all(re.fullmatch("[0-9a-f]{64}", d) for d in portable.values()), "invalid portable identity")
    digests = {}
    for system, platform in plan.items():
        inventory = inventories[system]
        lazy = {part: [{k: v for k, v in entry.items() if k != "drvPath"} for entry in entries]
                for part, entries in inventory.items()}
        require(lazy == platform["inventory"], "evaluated inventory differs from planned registrations/capabilities")
        names = [entry["name"] for entry in inventory["inventory"]]
        partitions = inventory["fast"] + inventory["runtime"] + inventory["unsupported"]
        require(len(names) == len(set(names)) and sorted(names) == sorted(entry["name"] for entry in partitions),
                "missing/duplicate/misclassified check registration")
        require(sorted(partitions, key=lambda entry: entry["name"]) == sorted(inventory["inventory"], key=lambda entry: entry["name"]),
                "partition replaced a registered check derivation/capability")
        groups = platform["groups"]
        require(len(groups) == len(set(groups)) and "checks" in groups, "missing/duplicate standard output group")
        for entry in executed(inventory, system):
            expected[("build", system, "checks", entry["name"])] = [entry]
        for category, members in platform["outputMembers"].items():
            require(category not in ("checks", "runtime") and len(set(members)) == len(members),
                    "invalid or duplicate output registration")
            for name in members:
                expected[("build", system, category, name)] = []
        require(shared_checks(inventory) == policies,
                "inconsistent shared policy identities")
        require(portable_checks(inventory) == portable, "different portable check inputs or commands")
        require(not portable.keys() & (policies.keys() | set(policies.values())), "ambiguous shared check")
        require(set(policies.values()) <= {e["name"] for e in executed(inventory, system)},
                "missing native policy binding")
        for entry in inventory["runtime"]:
            require(entry["hosted"] and entry["runtime"], "invalid hosted runtime classification")
            expected[("build", system, "runtime", entry["name"])] = [entry]
        for entry in inventory["fast"]:
            require(entry["hosted"] and not entry["runtime"], "invalid fast classification")
        for entry in inventory["unsupported"]:
            require(not entry["hosted"] and entry["drvPath"] is None and entry["reason"], "unsupported check lacks refusal")
        for application in platform["nativeApplications"]:
            identity = ("native", system, application["name"], "")
            name = application["name"]
            require(identity not in expected and name not in verified, "duplicate native registration")
            declared = application | {"system": system}
            if name in reuse:
                require(system == "x86_64-linux" and prior and
                        matches(prior.get(name), declared, reuse[name]["artifact"], reuse[name]["runner"]),
                        "unbound prior native execution")
                verified[name] = prior[name]
            else:
                expected[identity] = declared
    require(set(reuse) == set(verified), "unknown reused application")
    if "aarch64-darwin" in plan:
        expected[("bootstrap", "aarch64-linux", "darwinLinuxBuilder", "")] = []
    actual = {}
    for receipt in receipts:
        identity = key(receipt)
        require(identity not in actual, "duplicate execution receipt")
        actual[identity] = receipt
    require(set(actual) == set(expected), "missing/unexpected CI group, runtime, native or bootstrap execution")
    declared_artifacts = {}
    for declaration in artifacts:
        identity = key(declaration)
        require(identity not in declared_artifacts, "duplicate evaluated artifact declaration")
        declared_artifacts[identity] = declaration["artifact"]
    require(set(declared_artifacts) == set(expected), "missing/unexpected evaluated executor artifact")
    expected_reports = set()
    for identity, declared in expected.items():
        receipt = actual[identity]
        build = receipt["build"]
        require(isinstance(build, list) and len(build) == 1, "execution must record its exact successful build")
        result = build[0]
        require(isinstance(result["drvPath"], str) and result["drvPath"].startswith("/nix/store/")
                and result["drvPath"].endswith(".drv"), "invalid successful build derivation")
        outputs = result["outputs"]
        require(isinstance(outputs, dict) and outputs and all(isinstance(path, str) and path.startswith("/nix/store/")
                for path in outputs.values()), "missing/invalid successful build outputs")
        artifact = declared_artifacts[identity]
        if identity[2] == "runtime" and identity[1] == "x86_64-linux" and preflight is not None:
            from evidence import failed_runtime
            item = runtime[identity[3]]
            if failed_runtime(proofs, receipt | {"artifact": item["artifact"]}):
                require("build" not in item and receipt.get("fresh") is True and not receipt.get("vendor")
                        and not receipt.get("reusedFrom"), "failed runtime requires a fresh execution")
        require(result["drvPath"] == artifact["drvPath"] and outputs == artifact["outputs"],
                "execution built an artifact other than its Nix declaration")
        if receipt.get("reusedFrom") is not None:
            require(identity[0] in ("build", "bootstrap"), "unexpected receipt reuse")
            source = [r for p in proofs if p["run"] == receipt["reusedFrom"]
                      for r in p["builds"] if key(r) == identity]
            require(len(source) == 1 and all(
                source[0].get(k) == receipt.get(k) for k in ("build", "checks", "binding")
            ), "missing or replaced main build evidence")
        if identity[0] == "native":
            require(receipt["application"] == declared and receipt["checks"] == [], "omitted/replaced native execution")
            require(receipt["program"] == artifact["program"], "native program differs from its Nix declaration")
            require(any(receipt["program"].startswith(path + "/") for path in outputs.values()),
                    "native program was not from the built package")
            filename = declared.get("reportFile")
            if filename:
                report_key = (identity[1], identity[2], filename)
                expected_reports.add(report_key)
                require(report_key in reports, "missing persisted native report")
                require(hashlib.sha256(reports[report_key]).hexdigest() == receipt["reportSha256"],
                        "persisted report bytes differ from packaged checker acceptance")
            else:
                require(receipt["reportSha256"] == "", "unexpected native report acceptance")
            proof = {
                "application": declared, "artifact": artifact, "runner": receipt["runner"],
                "report": reports[report_key].decode() if filename else None,
            }
            require(not receipt.get("reused"), "unexpected reuse outside the planner")
            verified[identity[2]] = proof
        else:
            checks = [{"name": entry["name"], "drvPath": entry["drvPath"]} for entry in declared]
            if identity[2] == "checks" and identity[3] in policies.values():
                digest = receipt.get("binding", "")
                require(re.fullmatch("[0-9a-f]{64}", digest), "missing or invalid policy input digest")
                require(digests.setdefault(identity[3], digest) == digest, "native policy inputs differ")
            if identity[2] == "runtime" and receipt.get("vendor"):
                entry = runtime[identity[3]]
                require(identity[1] == "x86_64-linux" and entry["rewind"] and
                        entry["alternatives"][receipt["vendor"]] == artifact,
                        "unexpected Rewind execution")
                checks = [{"name": identity[3], "drvPath": artifact["drvPath"]}]
            require(receipt["checks"] == checks, "omitted/replaced check derivation execution")
            if identity[2] in ("runtime", "checks"):
                require(result["drvPath"] == checks[0]["drvPath"], "check receipt built a replacement derivation")
    require(set(reports) == expected_reports, "missing/unexpected approved native report")
    return verified


def linux_only(plan, inventories, receipts, reports, artifacts):
    systems = {s: p for s, p in plan.items() if s.endswith("-linux")}

    def keep(rows):
        return [r for r in rows if r["system"] in systems and r["role"] != "bootstrap"]

    return (systems, {s: inventories[s] for s in systems}, keep(receipts),
            {key: data for key, data in reports.items() if key[0] in systems}, keep(artifacts))


def load(root, run_id):
    root = root.resolve()

    def metadata_path(path):
        # Resolve file and ancestor links before inspecting or reading metadata.
        resolved = path.resolve()
        require(resolved.is_relative_to(root), "CI metadata path escapes artifact root")
        return resolved

    plan = json.loads(metadata_path(root / "required-plan/check-inventory.json").read_text())
    inventories = {}
    for path in metadata_path(root / "required-inventories").glob("*/check-inventory.json"):
        system = path.parent.name.removeprefix("check-inventory-").removesuffix(f"-checks-{run_id}")
        require(system in plan and system not in inventories, "unexpected/duplicate platform inventory")
        inventories[system] = json.loads(metadata_path(path).read_text())
    receipts_root = metadata_path(root / "required-receipts")
    receipts = [json.loads(metadata_path(path).read_text()) for path in receipts_root.glob("*/ci-receipt.json")]
    artifacts = [json.loads(metadata_path(path).read_text()) for path in receipts_root.glob("*/ci-artifact.json")]
    for path in receipts_root.glob("*/groups.json"):
        bundle = json.loads(metadata_path(path).read_bytes())
        receipts.extend(bundle["receipts"])
        artifacts.extend(bundle["artifacts"])
        for system, inventory in bundle.get("inventories", {}).items():
            require(system in plan and system not in inventories, "unexpected/duplicate platform inventory")
            inventories[system] = inventory
    reports = {}
    for system, platform in plan.items():
        for application in platform["nativeApplications"]:
            filename = application.get("reportFile")
            if filename:
                path = metadata_path(root / "required-native" / f"native-{system}-{application['name']}-{run_id}" / filename)
                if path.is_file():
                    reports[(system, application["name"], filename)] = path.read_bytes()
    return plan, inventories, receipts, reports, artifacts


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
            ("required-plan/check-inventory.json", json.dumps(plan).encode()),
            (f"required-inventories/check-inventory-x86_64-linux-checks-{run_id}/check-inventory.json",
             json.dumps(inventory).encode()),
            ("required-receipts/executor/ci-receipt.json", json.dumps(receipt).encode()),
            ("required-receipts/executor/ci-artifact.json", json.dumps(artifact).encode()),
            (f"required-native/native-x86_64-linux-proof-{run_id}/report.json", report),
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
            (root / "required-plan").rename(root / "plan-data")
            (root / "required-plan").symlink_to(root / "plan-data", target_is_directory=True)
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


def coverage(plan, skip_members=()):
    rows = {}
    for system, platform in plan.items():
        rows["platform", system, ""] = {}
        for group in platform["groups"]:
            rows["output group", system, group] = {}
        if system not in skip_members:
            for group, names in platform.get("outputMembers", {}).items():
                for name in names:
                    rows["output", system, (group, name)] = {}
        obligations = platform.get("verificationRequirements", {})
        owners = platform.get("verificationOwners", {})
        for check in platform["inventory"]["inventory"]:
            rows["check", system, check["name"]] = {
                "class": "runtime" if check["runtime"] else "fast",
                "status": "hosted" if check["hosted"] else "unsupported",
                "features": sorted(check.get("requiredSystemFeatures", [])),
                "requires": sorted(k for k, v in check.get("requirements", {}).items() if v),
                "sharedPolicy": check.get("sharedPolicy"),
                "portable": bool(check.get("portable")),
                "obligation": obligations.get(check["name"]),
                "owners": sorted(owners.get(check["name"], [])),
            }
        for app in platform["nativeApplications"]:
            rows["native", system, app["name"]] = {
                field: app[field] for field in ("package", "app", "family", "reportFile",
                                                "arguments", "reportCheckArguments") if field in app
            }
            rows["native", system, app["name"]]["requires"] = sorted(
                k for k, enabled in app.get("requirements", {}).items() if enabled)
            rows["native", system, app["name"]]["obligation"] = obligations.get(app["name"])
            rows["native", system, app["name"]]["owners"] = sorted(owners.get(app["name"], []))
    return rows


def coverage_summary(base, current):
    def label(value):
        # Keep plan data inside one Markdown code span, even for hostile Nix attribute names.
        text = json.dumps(value, sort_keys=True, separators=(",", ":"))
        text = re.sub(r"[`<>&:#]", lambda m: f"\\u{ord(m[0]):04x}", text)
        return "`" + text + "`"

    transition = {s for s in base.keys() & current.keys()
                  if "outputMembers" not in base[s] and "outputMembers" in current[s]}
    before, after = coverage(base), coverage(current, transition)
    changed = {k for k in before.keys() & after.keys() if before[k] != after[k]}

    # Only collapse changes we know are additive. A different report,
    # checker or invocation deserves review even if its name stayed put.
    def additive(old, new):
        for field, value in old.items():
            if value == new.get(field) or (field == "obligation" and value is None):
                continue
            if field in ("owners", "requires", "features") and set(value) <= set(new.get(field, [])):
                continue
            return False
        return old.keys() == new.keys()

    additions = {k for k in changed if additive(before[k], after[k])}
    changes = {
        "Removed": before.keys() - after.keys(),
        "Lost owners or changed verification": changed - additions,
        "Extended": additions,
        "Added": after.keys() - before.keys(),
    }
    lines = ["## Hosted CI coverage"]
    if transition:
        lines.append("\nBase plan lacks output member names; only groups compared for those outputs.")
    elif not any(changes.values()):
        lines.append("\nNo coverage changes.")
    for title, keys in changes.items():
        if not keys:
            continue
        heading = f"{title} ({len(keys)})"
        collapsed = title in ("Added", "Extended")
        lines.append(f"\n<details><summary>{heading}</summary>\n" if collapsed else f"\n### {heading}\n")
        # A platform change can bring hundreds of checks; show the platform and groups first.
        kinds = ("platform", "output group", "native", "output", "check")
        for key in sorted(keys, key=lambda k: (kinds.index(k[0]), k)):
            kind, system, name = key
            row = f"- {kind} {label(system)}"
            if kind == "output":
                row += " / " + label(name[0]) + " / " + label(name[1])
            elif kind != "platform":
                row += " / " + label(name)
            old, new = before.get(key, {}), after.get(key, {})
            details = []
            for field in sorted(old.keys() | new.keys()):
                if field in ("arguments", "reportCheckArguments"):
                    if key in before and key in after and old.get(field) != new.get(field):
                        details.append(field + " changed")
                elif key in before and key in after:
                    if old.get(field) != new.get(field):
                        details.append(f"{field}: {label(old.get(field))} → {label(new.get(field))}")
                elif (value := (old or new)[field]):
                    details.append(f"{field}: {label(value)}")
            lines.append(row + (" — " + "; ".join(details) if details else ""))
        if collapsed:
            lines.append("\n</details>")
    return "\n".join(lines)


def self_test():
    from evidence import lookup
    from plan_outputs import darwin_plan, declared, partition, record_builds, resolve_outputs
    from plan_runtime import batches, dispatch, join, resolve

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
    execution("bootstrap", "aarch64-linux", "darwinLinuxBuilder", "", build("darwin-linux-builder"), checks=[])
    proof = account(plan, inventories, receipts, reports, artifacts)
    inputs = proof["native-proof"]
    args = [inputs[k] for k in ("application", "artifact", "runner")]
    assert matches(inputs, *args) and not matches(None, *args)
    for index, delta in enumerate(({"arguments": ["--scoped"]}, {"drvPath": "/nix/store/new.drv"}, {"image": "2"})):
        changed = args.copy()
        changed[index] = changed[index] | delta
        assert not matches(inputs, *changed)
    reuse = {"native-proof": {"artifact": args[1], "runner": args[2]}}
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
                             (proof, {"native-proof": {"artifact": build("wrong"), "runner": args[2]}})):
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
    native = {"native-proof": args[1]}
    rows, apps, choices = partition(plan, "pull_request", history, native, [args[2]])
    assert not apps and {r["system"] for r in rows} == {arm, mac}
    assert partition(plan, "pull_request", history, native, [])[1] == [args[0]]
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
    # The verifier needs the complete declaration set regardless of which
    # members the worker had to build, including a completely cold batch.
    batch = [a for a in artifacts if a["system"] == mac and a["role"] == "build"
             and a["group"] != "runtime"]
    other = [a for a in artifacts if a not in batch]
    other_keys = {key(a) for a in other}
    other_receipts = [r for r in receipts if key(r) in other_keys]
    results = {r["build"][0]["drvPath"]: r["build"][0] for r in receipts}
    for prior in ([], [{"run": "3", "builds": [receipts[0]]}]):
        bundle, missing = resolve_outputs(batch, prior)
        record_builds(bundle, missing, results, ())
        assert account(plan, inventories, other_receipts + bundle["receipts"], reports,
                       other + bundle["artifacts"], proofs=prior) == proof
    mixed = groups(arm)["packages"]
    mixed["packages"]["extra"] = build("changed")
    hits, misses = resolve_outputs(declared(arm, mixed), history)
    assert [r["check"] for r in misses] == ["extra"] and len(hits["receipts"]) == 1
    combined = groups(mac)
    combined["tools"] = combined.pop("packages") | combined.pop("futureOutputGroup")
    graph = {"inventory": inventories[mac]}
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
    fallback, rows, transfer = darwin_plan(dict.fromkeys(groups(mac)), {}, builder, history)
    assert not transfer
    assert {r["group"] for r in rows} == set(groups(mac)) and not fallback["inventories"]
    assert builder not in fallback["artifacts"]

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
    partial = linux_only(plan, inventories, receipts, reports, artifacts)
    assert account(*partial) == proof and partial[0] == smaller and partial[2] == keep(receipts)
    try:
        account(*linux_only(plan, inventories, keep(receipts)[1:], reports, artifacts))
    except ValueError:
        pass
    else:
        raise AssertionError("incomplete Linux receipts accepted")

    def refuses(p=plan, i=inventories, r=receipts, b=reports, a=artifacts):
        try:
            account(p, i, r, b, a)
        except (ValueError, KeyError, TypeError):
            return
        raise AssertionError("invalid full CI accounting was accepted")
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


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        self_test()
    elif sys.argv[1] == "--compare":
        base, current = sys.argv[2:]
        print(coverage_summary(json.loads(Path(base).read_bytes()), json.loads(Path(current).read_bytes())))
    elif sys.argv[1] == "--reuse-build":
        from evidence import load as load_proofs, lookup
        root = Path(sys.argv[2])
        declaration = json.loads((root / "ci-artifact.json").read_bytes())
        receipt = lookup(load_proofs(root), declaration)
        if receipt:
            print("Verified prior execution:", key(receipt), receipt["reusedFrom"])
            (root / "ci-receipt.json").write_text(json.dumps(receipt))
    else:
        from report import check_family_reports

        from evidence import load as load_proofs
        root = Path(sys.argv[1])
        proofs = load_proofs(root)
        reuse = json.loads((root / "required-plan/reuse.json").read_bytes())
        preflight = None
        if os.environ["GITHUB_EVENT_NAME"] == "pull_request":
            preflight = json.loads((root / "runtime/runtime-plan.json").read_bytes())
        plan, inventories, receipts, reports, artifacts = load(root, os.environ["RUN_ID"])
        require(set(plan) == set(json.loads(os.environ["TOPOLOGY"])["runners"]),
                "plan differs from the configured flake platforms")
        linux = sys.argv[2:] == ["--linux-only"]
        full_plan = plan
        if linux:
            require(os.environ["GITHUB_EVENT_NAME"] in ("push", "schedule"), "not independent CI")
            plan, inventories, receipts, reports, artifacts = linux_only(plan, inventories, receipts, reports, artifacts)
        verified = account(plan, inventories, receipts, reports, artifacts, proofs=proofs,
                           prior=selected_prior(proofs, reuse, runners(root)), reuse=reuse, preflight=preflight)
        families = {}
        targets = set()
        for name, result in verified.items():
            application = result["application"]
            if "family" in application:
                family = application["family"]
                require(name == f"verify-kubernetes-api-{family}" and family not in families, "invalid API family")
                targets.add((application["expectedImage"], application["expectedServerVersion"]))
                families[family] = json.loads(result["report"])
        require(len(targets) == 1, "Kubernetes families must exercise one declared image and version")
        check_family_reports(families, *next(iter(targets)))
        if os.environ["GITHUB_EVENT_NAME"] in ("push", "schedule"):
            require(not proofs and not reuse, "main proof must be independent")
            (root / "proof.json").write_text(json.dumps({
                "run": os.environ["RUN_ID"], "source": os.environ["GITHUB_SHA"],
                "event": os.environ["GITHUB_EVENT_NAME"], "results": verified,
                "plan": full_plan, "linuxOnly": linux, "attempt": int(os.environ["GITHUB_RUN_ATTEMPT"]),
                "builds": [r for r in receipts if r["role"] in ("build", "bootstrap")],
            }))
        print("Independent Linux receipts verified; Darwin is still required." if linux else
              "all required platforms, output groups, runtime/native executions, bootstrap and checked report bytes accounted for")
