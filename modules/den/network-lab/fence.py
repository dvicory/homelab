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
    enabled = {port for port in ports.values() if "UP" in links[port]["flags"]}
    return actual, enabled


def expected(owner, paired=False, prepared=None):
    vlans = {
        port: {vid: (["Egress Untagged", "PVID"] if port == "eth1" else []) for vid in vids}
        for port, vids in policy(prepared or owner, paired).items()
    }
    enabled = {port for peer, port in ports.items() if paired or owner == peer}
    return vlans, enabled


def record(owner, paired=False, prepared=None):
    ticket = {"owner": owner, "prepared": prepared, "paired": paired, "revision": str(uuid.uuid4())}
    tmp = state.with_suffix(".tmp")
    tmp.write_text(json.dumps(ticket))
    tmp.replace(state)
    return ticket


def apply(owner, paired=False, prepared=None):
    # Consume the old revision before the first write. Interrupted changes
    # require another isolation and readback, even if the last write succeeded.
    record("unknown")
    # Keep the active path up only when restoring sync to a checked passive peer.
    keep = {ports[owner]} if paired else set()
    for port in set(ports.values()) - keep:
        run("ip", "link", "set", port, "down")
    current, enabled = snapshot()
    if enabled != keep:
        sys.exit("port isolation failed")
    target, allowed = expected(owner, paired, prepared)
    for port, vids in current.items():
        for vid, flags in vids.items():
            if target[port].get(vid) != flags:
                run("bridge", "vlan", "del", "dev", port, "vid", vid)
    for port, vids in target.items():
        for vid, flags in vids.items():
            if current[port].get(vid) != flags:
                mode = ["pvid", "untagged"] if port == "eth1" else []
                run("bridge", "vlan", "add", "dev", port, "vid", vid, *mode)
    if snapshot() != (target, keep):
        sys.exit("VLAN readback failed")
    for port in allowed - keep:
        run("ip", "link", "set", port, "up")
    if snapshot() != (target, allowed):
        sys.exit("switch readback failed")
    return record(owner, paired, prepared)


def control(command, revision=None):
    if command == "boot" and not state.exists():
        run("ip", "link", "add", "fabric", "type", "bridge",
            "vlan_filtering", "1", "vlan_default_pvid", "0")
        run("ip", "link", "set", "fabric", "up")
        for port in policy("none"):
            run("ip", "link", "set", port, "down")
            run("ip", "link", "set", port, "master", "fabric")
            if port not in ports.values():
                run("ip", "link", "set", port, "up")
        return apply("none")
    saved = json.loads(state.read_text())
    if command == "status":
        observed = snapshot()
        desired = expected(saved["owner"], saved["paired"], saved["prepared"])
        return dict(saved, enabled=sorted(observed[1]),
                    verified=saved["owner"] != "unknown" and observed == desired)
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
    if command == "admit":
        peer = saved["prepared"]
        if peer not in ports or snapshot() != expected("none", prepared=peer):
            sys.exit("preparation readback failed")
        return apply(peer)
    if command not in ports or saved["owner"] != "none" or saved["prepared"]:
        sys.exit("isolation required")
    if snapshot() != expected("none"):
        sys.exit("isolation readback failed")
    return apply("none", prepared=command)


with open("/run/lab-switch.lock", "a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    print(json.dumps(control(*sys.argv[1:])))
