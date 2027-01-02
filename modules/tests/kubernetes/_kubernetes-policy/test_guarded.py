"""Focused native Tests over the actual retained-pods transform, not production fixtures."""
import subprocess
import sys
from pathlib import Path

import yaml

from transport import (ANCHOR, SOURCE, Dumper, dump, expected_identities, facts_resource,
                       identity, load, native_outcomes, native_results, native_rows, validate_rows)


kyverno, sample, expected = sys.argv[1:]
render, facts = load(sample), load(expected)
uuid = facts["computeResources"]["filesystemUUID"]
wrong_uuid = uuid[:-1] + ("1" if uuid[-1] == "0" else "0")
jobs = [obj for obj in render["media"] if obj["kind"] in ("Job", "CronJob")]
bundle = {"apiVersion": "v1", "kind": "ConfigMap",
          "metadata": {"namespace": "verification", "name": "verification-bundle"},
          "bundle": {"expected": facts, "resources": [
              {"file": f"{directory}/{obj['kind']}-{obj['metadata']['name']}.yaml", "object": obj}
              for directory, objects in (("apps", render["apps"]), ("media-configuration", render["media"]))
              for obj in objects]}}


def check(name, family, outcomes, resources):
    directory = Path(name)
    directory.mkdir()
    policy = load(SOURCE / f"{family}.yaml")
    policy["spec"]["rules"] = [rule for rule in policy["spec"]["rules"] if rule["name"] in outcomes]
    dump(directory / "policy.yaml", policy)
    dump(directory / "facts.yaml", facts_resource(facts))
    with (directory / "resources.yaml").open("w") as stream:
        yaml.dump_all(resources, stream, Dumper=Dumper)
    results = {(rule, key): result for rule, by_resource in outcomes.items() for key, result in by_resource.items()}
    required = native_results(policy["metadata"]["name"], results, list(outcomes))
    dump(directory / "kyverno-test.yaml", {
        "apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Test", "metadata": {"name": name},
        "policies": ["policy.yaml"], "resources": ["resources.yaml"], "paramResources": ["facts.yaml"],
        "results": required})
    report = subprocess.run([kyverno, "test", str(directory.resolve()), "--require-tests", "--remove-color",
                             "--detailed-results", "--output-format", "json"], text=True, stdout=subprocess.PIPE)
    validate_rows(native_rows(report.stdout, single=True), expected_identities(native_outcomes(required)), name)
    report.check_returncode()


order = "application-lifecycle-order"
state = "media-configuration-state"
inventory = "media-configuration-inventory"
check("vm-order", "gitops", {order: {ANCHOR: "pass"}}, [bundle])
check("vm-writers", "workloads", {state: {identity(job): "pass" for job in jobs},
                                  inventory: {ANCHOR: "pass"}}, [*jobs, bundle])
mounts = "media-acquisition-mounts"
owner = "media-acquisition-identity"
sab = next(o for o in render["acquisition"] if o["metadata"]["name"] == "sabnzbd")
uhd = next(o for o in render["acquisition"] if o["metadata"]["name"] == "sonarr-4k")
check("vm-acquisition", "workloads", {mounts: {identity(sab): "pass", identity(uhd): "pass"},
                                      owner: {identity(sab): "pass"}}, [sab, uhd])
config = next(c for c in sab["spec"]["template"]["spec"]["initContainers"] if c["name"] == "config")
config["securityContext"]["runAsGroup"] = 999
check("wrong-config-group", "workloads", {owner: {identity(sab): "fail"}}, [sab])
verifier = uhd["spec"]["template"]["spec"]["initContainers"][0]
verifier["restartPolicy"] = "Always"
check("verifier-as-sidecar", "workloads", {mounts: {identity(uhd): "fail"}}, [uhd])
del verifier["restartPolicy"]
verifier["args"][1] = wrong_uuid
check("wrong-config-uuid", "workloads", {mounts: {identity(uhd): "fail"}}, [uhd])
verifier["args"][1] = uuid
verifier["volumeMounts"].append({"name": "data", "mountPath": "/data"})
check("verifier-media-access", "workloads", {mounts: {identity(uhd): "fail"}}, [uhd])
verifier["volumeMounts"].pop()
verifier["image"] = "example.invalid/writer:latest"
check("wrong-verifier", "workloads", {mounts: {identity(uhd): "fail"}}, [uhd])
facts["computeResources"]["guarded"] = False
check("container-rejects-tie", "gitops", {order: {ANCHOR: "fail"}}, [bundle])
check("container-rejects-guard", "workloads", {state: {identity(job): "fail" for job in jobs},
                                              inventory: {ANCHOR: "fail"}}, [*jobs, bundle])
facts["computeResources"]["guarded"] = True
cron = next(j for j in jobs if j["kind"] == "CronJob" and j["metadata"]["name"] == "media-config-seerr")
pod = cron["spec"]["jobTemplate"]["spec"]["template"]["spec"]
args = next(c["args"] for c in pod["initContainers"] if c["name"] == "verify-coordination")
args[1] = wrong_uuid
check("wrong-coordination-uuid", "workloads", {state: {identity(cron): "fail"}, inventory: {ANCHOR: "fail"}},
      [cron, bundle])
args[1] = uuid
pod["containers"][0]["volumeMounts"].append({"name": "retained-api", "mountPath": "/leak", "readOnly": True})
check("writer-token-leak", "workloads", {state: {identity(cron): "fail"}, inventory: {ANCHOR: "fail"}}, [cron, bundle])
pod["containers"][0]["volumeMounts"].pop()
storage = next(a for a in render["apps"] if a["metadata"]["name"] == "retained-storage")
storage["metadata"]["annotations"]["argocd.argoproj.io/sync-wave"] = "-2"
check("late-vm-storage", "gitops", {order: {ANCHOR: "fail"}}, [bundle])
