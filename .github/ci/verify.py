"""Join Nix's full hosted plan with successful builds, execution and report bytes."""

import hashlib
import json
import os
import re
from pathlib import Path
import sys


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


def account(plan, inventories, receipts, reports, artifacts, *, prior=None, reuse=None, preflight=None,
            proofs=(), observations=False):
    if observations:
        # A worker can finish even if a different job never supplied its inventory.
        # Use the registration for that platform; the worker still has to supply
        # the exact evaluated declaration, and the next PR must match it again.
        require(not (proofs or reuse or preflight), "observations must be independent")
        inventories = {s: p["inventory"] for s, p in plan.items()} | inventories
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
            require(not entry["hosted"] and entry.get("drvPath") is None and entry["reason"], "unsupported check lacks refusal")
        for application in platform["nativeApplications"]:
            identity = ("native", system, application["name"], "")
            name = application["name"]
            require(identity not in expected and name not in verified, "duplicate native registration")
            declared = application | {"system": system}
            if name in reuse:
                require(system == "x86_64-linux" and prior and
                        matches(prior.get(name), declared, platform["nativeArtifacts"][name], reuse[name]["runner"]),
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
    if observations:
        require(actual.keys() <= expected.keys(), "unexpected observation")
        expected = {identity: expected[identity] for identity in actual}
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
            require(artifact == plan[identity[1]]["nativeArtifacts"][identity[2]],
                    "native execution differs from the planned package")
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
            checks = [{"name": entry["name"], "drvPath": entry.get("drvPath", artifact["drvPath"])
                       if observations else entry["drvPath"]} for entry in declared]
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
    # A failed native job can upload diagnostics but never a success receipt.
    require(observations or set(reports) == expected_reports, "missing/unexpected approved native report")
    return verified


def current_observations(receipts, artifacts, attempt):
    # A retry can overwrite diagnostics without replacing the old success.
    # Exclude those stale pairs before matching reports, never at the full gate.
    carried = {key(r) for r in receipts if r.get("attempt") != attempt}
    return ([r for r in receipts if r.get("attempt") == attempt],
            [a for a in artifacts if key(a) not in carried])


def fresh_results(receipts, verified, attempt):
    # GitHub carries untouched jobs through a partial rerun. They can satisfy
    # this run's gate, but must not supersede a later failure in another run.
    builds, results = [], {}
    for receipt in receipts:
        if attempt != 1 and receipt.get("attempt") != attempt:
            continue
        if receipt["role"] == "native":
            name = receipt["group"]
            results[name] = verified[name]
        else:
            builds.append(receipt)
    return {"builds": builds, "results": results}


def inactive_darwin_slots(bootstrap, run_id):
    groups = bootstrap.get("inactiveGroups", [])
    require(isinstance(groups, list) and all(isinstance(g, str) and g.isidentifier() for g in groups),
            "invalid inactive Darwin groups")
    slots = {f"ci-receipt-aarch64-darwin-{group}-group-{run_id}" for group in groups}
    if "checks" in groups:
        slots.add(f"check-inventory-aarch64-darwin-checks-{run_id}")
    return slots


def load(root, run_id, *, pr_retry=False):
    root = root.resolve()

    def metadata_path(path):
        # Resolve file and ancestor links before inspecting or reading metadata.
        resolved = path.resolve()
        require(resolved.is_relative_to(root), "CI metadata path escapes artifact root")
        return resolved

    plan = json.loads(metadata_path(root / f"required-check-inventory-{run_id}/check-inventory.json").read_text())
    inactive = set()
    if pr_retry and "aarch64-darwin" in plan:
        path = metadata_path(root / f"ci-receipt-bootstrap-{run_id}/groups.json")
        inactive = inactive_darwin_slots(json.loads(path.read_bytes()), run_id)
    inventories = {}
    for path in root.glob(f"check-inventory-*-checks-{run_id}/check-inventory.json"):
        if path.parent.name in inactive:
            continue
        system = path.parent.name.removeprefix("check-inventory-").removesuffix(f"-checks-{run_id}")
        require(system in plan and system not in inventories, "unexpected/duplicate platform inventory")
        inventories[system] = json.loads(metadata_path(path).read_text())
    receipts = []
    artifacts = []
    for directory in root.glob(f"ci-receipt-*-{run_id}"):
        if directory.name in inactive:
            continue
        for filename, rows in (("ci-receipt.json", receipts), ("ci-artifact.json", artifacts)):
            path = metadata_path(directory / filename)
            if path.is_file():
                rows.append(json.loads(path.read_bytes()))
        path = metadata_path(directory / "groups.json")
        if not path.is_file():
            continue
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
                path = metadata_path(root / f"native-{system}-{application['name']}-{run_id}" / filename)
                if path.is_file():
                    reports[(system, application["name"], filename)] = path.read_bytes()
    return plan, inventories, receipts, reports, artifacts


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


def cache_transfers(inputs, run, attempt):
    """Only fresh, accepted workers can send a closure to the publisher."""
    rewind = json.loads((inputs / f"check-inventory-x86_64-linux-checks-{run}/rewind-inputs.json").read_bytes())
    transfers = {}
    for path in inputs.glob(f"ci-receipt-*-{run}/cache-id"):
        receipts = json.loads(path.with_name("groups.json").read_bytes())["receipts"]
        if not receipts or any(r["attempt"] != attempt for r in receipts):
            continue
        require(all(r["role"] == "build" and not r.get("reusedFrom") for r in receipts), "not a fresh build")
        if all(r["system"] == "aarch64-darwin" and r["group"] == "checks" for r in receipts):
            allowed = (inputs / f"check-inventory-aarch64-darwin-checks-{run}/evaluation-paths").read_text().splitlines()
        else:
            receipt, = receipts
            require(receipt["group"] == "runtime", "unexpected cache publisher")
            build, = receipt["build"]
            allowed = set(build["outputs"].values())
        roots = (path.parent / "candidate/roots").read_text()
        require(roots and all(p in allowed and re.fullmatch(r"/nix/store/[0-9a-z]{32}-[A-Za-z0-9+._?=-]+", p)
                              and not p.endswith(".drv") for p in roots.splitlines()), "undeclared cache root")
        artifact = path.read_text().strip()
        require(artifact.isdecimal() and artifact not in transfers, "invalid cache artifact ID")
        transfers[artifact] = roots
    return transfers, rewind


if __name__ == "__main__":
    if sys.argv[1] == "--compare":
        base, current = sys.argv[2:]
        print(coverage_summary(json.loads(Path(base).read_bytes()), json.loads(Path(current).read_bytes())))
    else:
        from report import check_family_reports

        from evidence import load as load_proofs
        root = Path(sys.argv[1])
        proofs = load_proofs(root)
        inputs = root / "observations"
        run_id = os.environ["RUN_ID"]
        reuse = json.loads((inputs / f"required-check-inventory-{run_id}/reuse.json").read_bytes())
        retry = os.environ["GITHUB_EVENT_NAME"] == "pull_request" and int(os.environ["GITHUB_RUN_ATTEMPT"]) > 1
        plan, inventories, receipts, reports, artifacts = load(inputs, run_id, pr_retry=retry)
        preflight = None
        if os.environ["GITHUB_EVENT_NAME"] == "pull_request":
            from plan_runtime import join
            entries = (json.loads(p.read_bytes()) for p in (root / "batches").glob("*/batch.json"))
            preflight = join(plan["x86_64-linux"], entries)
        require(set(plan) == set(json.loads(os.environ["TOPOLOGY"])["runners"]),
                "plan differs from the configured flake platforms")
        observations = sys.argv[2:] == ["--observations"]
        if observations:
            require(os.environ["GITHUB_EVENT_NAME"] in ("push", "schedule"), "not independent CI")
            attempt = int(os.environ["GITHUB_RUN_ATTEMPT"])
            if attempt > 1:
                receipts, artifacts = current_observations(receipts, artifacts, attempt)
        verified = account(plan, inventories, receipts, reports, artifacts, proofs=proofs, observations=observations,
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
        if not observations:
            require(len(targets) == 1, "Kubernetes families must exercise one declared image and version")
            check_family_reports(families, *next(iter(targets)))
        if os.environ["GITHUB_EVENT_NAME"] in ("push", "schedule"):
            require(not proofs and not reuse, "main proof must be independent")
            fresh = fresh_results(receipts, verified, int(os.environ["GITHUB_RUN_ATTEMPT"]))
            (root / "proof.json").write_text(json.dumps(fresh | {"plan": plan, "partial": observations}))
            if not observations and os.getenv("PUBLISH_NIMBUS") == "true":
                transfers, rewind = cache_transfers(inputs, run_id, int(os.environ["GITHUB_RUN_ATTEMPT"]))
                with open(os.environ["GITHUB_OUTPUT"], "a") as out:
                    print("ids=" + ",".join(transfers), file=out)
                    print("roots=" + json.dumps(list(transfers.values())), file=out)
                    print("rewind=" + json.dumps(rewind), file=out)
                    print("attempt=" + os.environ["GITHUB_RUN_ATTEMPT"], file=out)
        print("Independent observations verified; missing work still fails CI." if observations else
              "all required platforms, output groups, runtime/native executions, bootstrap and checked report bytes accounted for")
