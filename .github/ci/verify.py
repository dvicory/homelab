"""Join Nix's full hosted plan with successful builds, execution and report bytes."""

import copy
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import sys
from tempfile import TemporaryDirectory



def require(condition, message):
    if not condition:
        raise ValueError(message)


def key(receipt):
    return tuple(receipt[field] for field in ("role", "system", "group", "check"))


def shared_checks(inventory):
    return {e["name"]: e["sharedPolicy"] for e in inventory["fast"] if e.get("sharedPolicy")}


def executed(inventory, system):
    return [e for e in inventory["fast"] if system == "x86_64-linux" or not e.get("sharedPolicy")]


def record_checks(root, system):
    inventory = json.loads((root / "check-inventory.json").read_bytes())
    checks = [{"name": e["name"], "drvPath": e["drvPath"]} for e in executed(inventory, system)]
    bindings = {}
    for name in set(shared_checks(inventory).values()):
        require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", name), "invalid binding name")
        bindings[name] = (root / "result" / name).read_text().strip()
    (root / "executed-checks.json").write_text(json.dumps(checks))
    (root / "bindings.json").write_text(json.dumps(bindings))


def check_families(verified):
    from report import check_family_reports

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


def account(plan, inventories, receipts, reports, artifacts):
    require("x86_64-linux" in plan and set(plan) == set(inventories), "missing or unexpected platform inventory")
    expected = {}
    policies = shared_checks(inventories["x86_64-linux"])
    digests = set()
    verified = {}
    for system, platform in plan.items():
        inventory = inventories[system]
        require(shared_checks(inventory) == policies, "inconsistent shared policy identities")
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
        for group in groups:
            checks = executed(inventory, system) if group == "checks" else []
            expected[("build", system, group, "")] = checks
        for entry in inventory["runtime"]:
            require(entry["hosted"] and entry["runtime"], "invalid hosted runtime classification")
            expected[("build", system, "runtime", entry["name"])] = [entry]
        for entry in inventory["fast"]:
            require(entry["hosted"] and not entry["runtime"], "invalid fast classification")
        for entry in inventory["unsupported"]:
            require(not entry["hosted"] and entry["drvPath"] is None and entry["reason"], "unsupported check lacks refusal")
        for application in platform["nativeApplications"]:
            identity = ("native", system, application["name"], "")
            require(identity not in expected, "duplicate native registration")
            expected[identity] = application | {"system": system}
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
        require(result["drvPath"] == artifact["drvPath"] and outputs == artifact["outputs"],
                "execution built an artifact other than its Nix declaration")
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
                verified[declared["name"]] = {"application": declared, "report": reports[report_key].decode()}
            else:
                require(receipt["reportSha256"] == "", "unexpected native report acceptance")
        else:
            checks = [{"name": entry["name"], "drvPath": entry["drvPath"]} for entry in declared]
            if identity[2] == "checks":
                bindings = receipt.get("bindings", {})
                require(set(bindings) == set(policies.values()), "missing or unexpected shared check binding")
                require(all(re.fullmatch("[0-9a-f]{64}", v) for v in bindings.values()), "invalid policy digest")
                digests.add(tuple(sorted(bindings.items())))
            require(receipt["checks"] == checks, "omitted/replaced check derivation execution")
            if identity[2] == "runtime":
                require(result["drvPath"] == checks[0]["drvPath"], "runtime receipt built a replacement derivation")
    require(set(reports) == expected_reports, "missing/unexpected approved native report")
    require(len(digests) == 1, "native policy inputs differ; x86 verification cannot cover other platforms")
    return verified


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
        for check in platform["inventory"]["inventory"]:
            rows["check", system, check["name"]] = {
                "class": "runtime" if check["runtime"] else "fast",
                "status": "hosted" if check["hosted"] else "unsupported",
                "features": sorted(check.get("requiredSystemFeatures", [])),
                "requires": sorted(k for k, v in check.get("requirements", {}).items() if v),
                "sharedPolicy": check.get("sharedPolicy"),
                "obligation": obligations.get(check["name"]),
            }
        for app in platform["nativeApplications"]:
            rows["native", system, app["name"]] = {
                field: app[field] for field in ("requirements", "package", "app", "family", "reportFile",
                                                "arguments", "reportCheckArguments") if field in app
            }
            rows["native", system, app["name"]]["obligation"] = obligations.get(app["name"])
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
    changes = {
        "Removed": before.keys() - after.keys(),
        "Reclassified": {k for k in before.keys() & after.keys() if before[k] != after[k]},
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
        lines.append(f"\n### {title} ({len(keys)})\n")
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
    return "\n".join(lines)


def self_test():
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
        fast = {"name": "contract", "drvPath": result["drvPath"], "hosted": True, "runtime": False, "reason": ""}
        runtime_result = build(f"{system}-runtime")
        runtime = fast | {"name": "runtime-proof", "drvPath": runtime_result["drvPath"], "runtime": True}
        unsupported = fast | {"name": "unsupported-proof", "drvPath": None, "hosted": False, "reason": "unsupported feature"}
        inventory = {"inventory": [fast, runtime, unsupported], "fast": [fast], "runtime": [runtime], "unsupported": [unsupported]}
        inventories[system] = inventory
        plan[system] = {"inventory": {part: [{k: v for k, v in entry.items() if k != "drvPath"} for entry in entries]
                                             for part, entries in inventory.items()},
                        "groups": ["checks", "packages", "darwinConfigurations", "futureOutputGroup"], "nativeApplications": []}
        for group in plan[system]["groups"]:
            execution("build", system, group, "", build(f"{system}-{group}"),
                      checks=[{"name": "contract", "drvPath": result["drvPath"]}] if group == "checks" else [])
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
    checks[0]["name"] = "renamed`\n::error::<img>"
    checks[1]["runtime"] = False
    target["groups"].remove("packages")
    target["nativeApplications"].clear()
    summary = coverage_summary(plan, changed)
    assert 'Removed (3)' in summary and '"contract"' in summary and '"native-proof"' in summary
    assert 'Reclassified (1)' in summary and 'class: `"runtime"` → `"fast"`' in summary
    assert 'Added (1)' in summary and 'renamed\\u0060\\n' in summary
    assert "::error::" not in summary and "<img>" not in summary
    report_key = ("x86_64-linux", "native-proof", "proof.json")
    reports = {report_key: b'{"actual": "bytes"}\n'}
    execution("native", "x86_64-linux", "native-proof", "", build("native-proof"),
              checks=[], application=application | {"system": "x86_64-linux"}, program="/nix/store/native-proof/bin/native-proof",
              reportSha256=hashlib.sha256(reports[report_key]).hexdigest())
    execution("bootstrap", "aarch64-linux", "darwinLinuxBuilder", "", build("darwin-linux-builder"), checks=[])
    account(plan, inventories, receipts, reports, artifacts)
    def refuses(p=plan, i=inventories, r=receipts, b=reports, a=artifacts):
        try:
            account(p, i, r, b, a)
        except (ValueError, KeyError, TypeError):
            return
        raise AssertionError("invalid full CI accounting was accepted")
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
    elif sys.argv[1] == "--record-checks":
        record_checks(Path(sys.argv[2]), sys.argv[3])
    else:
        args = load(Path(sys.argv[1]), os.environ["RUN_ID"])
        require(set(args[0]) == set(json.loads(os.environ["RUNNERS"])), "plan differs from configured platforms")
        check_families(account(*args))
        print("all required platforms, output groups, runtime/native executions, bootstrap and checked report bytes accounted for")
