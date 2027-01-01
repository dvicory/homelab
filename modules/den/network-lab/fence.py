"""Lab-only switch controller. Run on the isolated bridge VM, never on a router."""

import fcntl
import json
from pathlib import Path
import subprocess
import sys
import uuid

config = json.loads(Path("/etc/lab-switch.json").read_text())
ports = config["ports"]
sync = config["sync"]
state = Path("/run/lab-switch.json")


def run(*args):
    return subprocess.check_output([str(x) for x in args], text=True)


def policy(owner, paired=False):
    members = {"eth1": [config["wan"]], "eth2": config["lan"]}
    for peer, port in ports.items():
        members[port] = [sync] if paired or peer == owner else []
        if peer == owner:
            members[port] += config["lan"] + [config["wan"]]
    return members


def snapshot():
    links = {row["ifname"]: row for row in json.loads(run("ip", "-j", "-d", "link"))}
    options = links["fabric"]["linkinfo"]["info_data"]
    if options["vlan_filtering"] != 1 or options["vlan_default_pvid"] != 0:
        sys.exit("unsafe bridge settings")
    attached = {port for port, link in links.items() if link.get("master") == "fabric"}
    if attached != set(policy("none")):
        sys.exit("unexpected bridge membership")
    actual = {port: {} for port in attached}
    for item in json.loads(run("bridge", "-j", "vlan", "show")):
        port = item["ifname"]
        if port in actual:
            for entry in item["vlans"]:
                actual[port][entry["vlan"]] = sorted(entry.get("flags", []))
    return actual


def expected(owner, paired=False):
    return {
        port: {vid: (["Egress Untagged", "PVID"] if port == "eth1" else []) for vid in vids}
        for port, vids in policy(owner, paired).items()
    }


def record(owner, paired=False):
    ticket = {"owner": owner, "paired": paired, "revision": str(uuid.uuid4())}
    tmp = state.with_suffix(".tmp")
    tmp.write_text(json.dumps(ticket))
    tmp.replace(state)
    return ticket


def apply(owner, paired=False):
    # Consume the old revision before the first write. Interrupted changes
    # require another isolation and readback, even if the last write succeeded.
    record("unknown")
    current = snapshot()
    target = expected(owner, paired)
    for port, vids in current.items():
        for vid, flags in vids.items():
            if target[port].get(vid) != flags:
                run("bridge", "vlan", "del", "dev", port, "vid", vid)
    for port, vids in target.items():
        for vid, flags in vids.items():
            if current[port].get(vid) != flags:
                mode = ["pvid", "untagged"] if port == "eth1" else []
                run("bridge", "vlan", "add", "dev", port, "vid", vid, *mode)
    if snapshot() != target:
        sys.exit("switch readback failed")
    return record(owner, paired)


def control(command, revision=None):
    if command == "boot" and not state.exists():
        run("ip", "link", "add", "fabric", "type", "bridge",
            "vlan_filtering", "1", "vlan_default_pvid", "0")
        run("ip", "link", "set", "fabric", "up")
        for port in policy("none"):
            run("ip", "link", "set", port, "master", "fabric")
            run("ip", "link", "set", port, "up")
        return apply("none")
    saved = json.loads(state.read_text())
    if command == "status":
        return dict(saved, verified=saved["owner"] != "unknown" and
                    snapshot() == expected(saved["owner"], saved["paired"]))
    if revision != saved["revision"]:
        sys.exit("stale revision")
    if command == "isolate":
        return apply("none")
    # Reconnect sync only by a separate request after the operator has
    # checked that the returning peer is passive. Never pair during a grant.
    if command == "pair":
        if saved["owner"] not in ports or snapshot() != expected(saved["owner"]):
            sys.exit("verified sole owner required")
        return apply(saved["owner"], paired=True)
    if command not in ports or saved["owner"] != "none":
        sys.exit("isolation required")
    if snapshot() != expected("none"):
        sys.exit("isolation readback failed")
    return apply(command)


with open("/run/lab-switch.lock", "a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    print(json.dumps(control(*sys.argv[1:])))
