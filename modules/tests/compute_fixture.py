"""Incus and K3s operations shared by the disposable compute VMs."""

from __future__ import annotations

from contextlib import contextmanager
import json
import os
from pathlib import Path
import secrets
import shlex
import subprocess
import time
import tomllib
import urllib.parse

COMMAND_TIMEOUT = 180
WAIT_TIMEOUT = 240


class ScenarioError(RuntimeError):
    """A failed runtime assertion or an unavailable disposable prerequisite."""


def completed(*command: str, timeout: int = COMMAND_TIMEOUT, input: str | None = None) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        command,
        input=input,
        text=True,
        capture_output=True,
        timeout=timeout,
        check=False,
    )


def run(*command: str, timeout: int = COMMAND_TIMEOUT, input: str | None = None) -> str:
    result = completed(*command, timeout=timeout, input=input)
    if result.returncode:
        details = (result.stderr or result.stdout).strip()
        raise ScenarioError(f"{shlex.join(command)} failed ({result.returncode}): {details}")
    return result.stdout.strip()

def check(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)
    print(f"PASS: {message}", flush=True)


def wait_for(label: str, predicate, timeout: int = WAIT_TIMEOUT):
    print(f"WAIT: {label} (timeout: {timeout}s)", flush=True)
    deadline = time.monotonic() + timeout
    last_error: Exception | None = None
    while time.monotonic() < deadline:
        try:
            value = predicate()
            if value:
                return value
        except (OSError, ScenarioError, AssertionError, KeyError, IndexError, json.JSONDecodeError) as error:
            last_error = error
        time.sleep(2)
    suffix = f": {last_error}" if last_error else ""
    raise ScenarioError(f"timed out waiting for {label}{suffix}")


@contextmanager
def phase(name: str):
    started = time.monotonic()
    print(f"PHASE start: {name}", flush=True)
    try:
        yield
    finally:
        print(f"PHASE elapsed: {name}: {time.monotonic() - started:.2f}s", flush=True)

def fixture_secret_value(entry: dict) -> bytes:
    """Return disposable values with the formats Argo validates."""
    target = (entry["namespace"], entry["name"], entry["key"])
    if target == ("argocd", "argocd-secret", "admin.password"):
        return b"$2a$10$7lKraD.Az3/wo2XdoQ4YU.kAeUWu0bC7khAuqmskfCXKg3fRDSKGa"
    if target == ("argocd", "argocd-secret", "admin.passwordMtime"):
        return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()).encode()
    return secrets.token_urlsafe(32).encode()


def stage_identity(descriptor: dict, identity: Path) -> str:
    private = identity / "ssh_host_ed25519_key"
    run("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(private), timeout=60)
    public = (identity / "ssh_host_ed25519_key.pub").read_text().strip()
    os.chown(identity, descriptor["idmapBase"], descriptor["idmapBase"])
    os.chmod(identity, 0o700)
    os.chown(private, descriptor["idmapBase"], descriptor["idmapBase"])
    os.chmod(private, 0o400)
    os.chown(identity / "ssh_host_ed25519_key.pub", descriptor["idmapBase"], descriptor["idmapBase"])
    os.chmod(identity / "ssh_host_ed25519_key.pub", 0o444)
    descriptor["publicKey"] = public
    return public

def instance_query(project: str, name: str) -> dict | None:
    instances = query_incus("/1.0/instances?recursion=1", project=project)
    return next((instance for instance in instances if instance["name"] == name), None)


def query_incus(path: str, project: str | None = None):
    parsed = urllib.parse.urlsplit(path)
    parts = parsed.path.strip("/").split("/")
    named = len(parts) >= 3
    if project is not None:
        projects = json.loads(run("incus", "--force-local", "query", "/1.0/projects?recursion=1"))
        if not any(item["name"] == project for item in projects):
            return None if named else []
    params = dict(urllib.parse.parse_qsl(parsed.query))
    if project is not None:
        params["project"] = project
    if len(parts) > 3:
        return json.loads(run("incus", "--force-local", "query", parsed.path + "?" + urllib.parse.urlencode(params)))
    params["recursion"] = "1"
    collection = "/" + "/".join(parts[:2])
    items = json.loads(run("incus", "--force-local", "query", collection + "?" + urllib.parse.urlencode(params)))
    if named:
        return next((item for item in items if item["name"] == urllib.parse.unquote(parts[2])), None)
    return items

class ComputeGuest:
    def __init__(self, descriptor: dict):
        self.descriptor = descriptor
        self.project = descriptor["project"]
        self.instance = descriptor["instance"]

    def incus(self, *args: str, timeout: int = COMMAND_TIMEOUT, input: str | None = None) -> str:
        return run("incus", "--force-local", "--project", self.project, *args, timeout=timeout, input=input)

    def guest(self, *args: str, timeout: int = COMMAND_TIMEOUT, user: int | None = None, check_result: bool = True) -> str:
        command = ["incus", "--force-local", "--project", self.project, "exec", self.instance]
        if user is not None:
            command.extend(["--user", str(user), "--group", str(user)])
        command.extend(["--mode=non-interactive", "--", *args])
        result = completed(*command, timeout=timeout)
        if check_result and result.returncode:
            details = (result.stderr or result.stdout).strip()
            raise ScenarioError(f"{shlex.join(command)} failed ({result.returncode}): {details}")
        return result.stdout.strip()

    def kubectl(self, *args: str, namespace: str | None = None, timeout: int = COMMAND_TIMEOUT) -> str:
        command = ["k3s", "kubectl"]
        if namespace:
            command.extend(["-n", namespace])
        command.extend(args)
        return self.guest(*command, timeout=timeout)

    def kubectl_json(self, *args: str, namespace: str | None = None):
        return json.loads(self.kubectl(*args, namespace=namespace))

    def check_nested_overlay(self) -> None:
        mapping = [tuple(map(int, row.split())) for row in self.guest("cat", "/proc/self/uid_map").splitlines()]
        check(mapping == [(0, self.descriptor["idmapBase"], self.descriptor["idmapSize"])],
              "K3s remains in the declared unprivileged user namespace")
        config = tomllib.loads(self.guest("cat", "/var/lib/rancher/k3s/agent/etc/containerd/config.toml"))
        check(config["plugins"]["io.containerd.cri.v1.images"]["snapshotter"] == "overlayfs",
              "the live CRI configuration uses overlayfs, not a storage fallback")
        self.guest("sh", "-ec", '''
            probe=$(mktemp -d /var/lib/rancher/k3s/agent/containerd/overlay-userns-check.XXXXXX)
            trap 'umount "$probe/merged" 2>/dev/null || :; rm -rf "$probe"' EXIT
            mkdir "$probe/lower1" "$probe/lower2" "$probe/upper" "$probe/work" "$probe/merged"
            printf retained-layer > "$probe/lower1/value"
            mount -t overlay overlay -o "userxattr,lowerdir=$probe/lower2:$probe/lower1,upperdir=$probe/upper,workdir=$probe/work" "$probe/merged"
            test "$(cat "$probe/merged/value")" = retained-layer
            printf writable-layer > "$probe/merged/value"
            test "$(cat "$probe/upper/value")" = writable-layer
            test "$(cat "$probe/lower1/value")" = retained-layer
            umount "$probe/merged"
        ''')

        self.check_rootfs()

    def check_rootfs(self) -> dict:
        def rootfs_stats():
            summary = self.kubectl_json("get", "--request-timeout=10s", "--raw",
                                        f"/api/v1/nodes/{self.instance}/proxy/stats/summary")
            filesystem = summary["node"]["fs"]
            return filesystem if filesystem.get("capacityBytes", 0) > 0 else None

        filesystem = wait_for("positive kubelet root filesystem statistics", rootfs_stats, timeout=60)
        check(0 < filesystem["availableBytes"] <= filesystem["capacityBytes"]
              and filesystem.get("inodes", 0) > 0,
              "kubelet reports real usable rootfs capacity and inodes inside the unprivileged guest")
        return filesystem

    def node_ready(self) -> bool:
        nodes = self.kubectl_json("get", "nodes", "-o", "json").get("items", [])
        return bool(nodes) and all(
            any(condition.get("type") == "Ready" and condition.get("status") == "True" for condition in node.get("status", {}).get("conditions", []))
            for node in nodes
        )
