import datetime
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tarfile


def require(condition):
    if not condition:
        raise ValueError("invalid Restic evidence or destination")


def catalog(restic, job, store):
    required = [*job["tags"], "complete"]
    data = subprocess.check_output([*restic, "snapshots", "--json", "--tag", ",".join(required)])
    for snapshot in json.loads(data):
        tags = snapshot["tags"]
        require(all(tag in tags for tag in required))
        fields = {}
        for tag in tags:
            key, sep, value = tag.partition("=")
            if sep:
                require(key not in fields)
                fields[key] = value
        scope, = snapshot["paths"]
        require(re.fullmatch(r"/[a-zA-Z0-9._+/-]+", scope) and ".." not in Path(scope).parts)
        require(re.fullmatch(r"[a-f0-9]{64}", snapshot["id"]))
        consistency = job["consistency"]
        if consistency == "live":
            captured = int(datetime.datetime.fromisoformat(snapshot["time"]).timestamp())
        else:
            captured = int(fields["capturedAt"])
        point = {
            "id": snapshot["id"],
            "scope": scope,
            "store": store,
            "recoveryScope": fields.get("scope", ""),
            "fidelity": ["contents", "layout", "mode", "uid", "gid", "symlinks"],
            "consistency": consistency,
            "capturedAt": captured,
            "completedAt": int(fields["completedAt"]),
            "complete": True,
        }
        if consistency == "application":
            point["producerVersion"] = fields["version"]
        if consistency == "filesystem":
            require(re.fullmatch(r"[0-9]+", fields["guid"]))
            point["guid"] = fields["guid"]
        yield point


def check_destination(path):
    require(path.is_absolute() and path.parent != Path("/") and ".." not in path.parts)
    require(path.parent.resolve(strict=True) == path.parent)
    with open("/proc/self/mountinfo") as mounts:
        for line in mounts:
            mount = re.sub(r"\\([0-7]{3})", lambda m: chr(int(m[1], 8)), line.split()[4])
            require(not Path(mount).is_relative_to(path))


def verify(restic, selector, root):
    # Compare against an independent native dump, not a digest supplied by a receipt.
    # Walk without following links; an extra entry must fail just like a missing one.
    def fail(error):
        raise error

    actual = set()
    for directory, dirs, files, _ in os.fwalk(root, onerror=fail):
        for name in dirs + files:
            actual.add((Path(directory) / name).relative_to(root))
    # Restic dump omits nested FIFOs and emits top-level ones as empty
    # regular files. Only the snapshot listing describes their true type.
    pipes = set()
    with subprocess.Popen([*restic, "ls", "--json", selector], stdout=subprocess.PIPE) as listing:
        for line in listing.stdout:
            node = json.loads(line)
            if node.get("type") == "fifo":
                relative = Path(node["path"]).relative_to("/")
                actual.remove(relative)
                pipes.add(relative)
                info = (root / relative).lstat()
                require(stat.S_ISFIFO(info.st_mode))
                # Restic uses Go FileMode: u/g/t are not Unix permission bits.
                mode = node["mode"] & 0o777
                for flag, bit in (("u", stat.S_ISUID), ("g", stat.S_ISGID), ("t", stat.S_ISVTX)):
                    if flag in node["permissions"]:
                        mode |= bit
                require((info.st_uid, info.st_gid, stat.S_IMODE(info.st_mode)) ==
                        (node["uid"], node["gid"], mode))
        require(listing.wait() == 0)
    with subprocess.Popen([*restic, "dump", selector, "/"], stdout=subprocess.PIPE) as dump:
        with tarfile.open(fileobj=dump.stdout, mode="r|") as archive:
            for entry in archive:
                relative = Path(entry.name)
                if relative in pipes:
                    continue
                actual.remove(relative)
                path = root / relative
                info = path.lstat()
                require((info.st_uid, info.st_gid, stat.S_IMODE(info.st_mode)) ==
                        (entry.uid, entry.gid, entry.mode))
                if entry.isdir():
                    require(stat.S_ISDIR(info.st_mode))
                elif entry.issym():
                    require(stat.S_ISLNK(info.st_mode) and os.readlink(path) == entry.linkname)
                else:
                    require(entry.isfile() and stat.S_ISREG(info.st_mode) and info.st_size == entry.size)
                    with archive.extractfile(entry) as expected, path.open("rb") as restored:
                        while chunk := expected.read(1024 * 1024):
                            require(restored.read(len(chunk)) == chunk)
                        require(not restored.read(1))
        require(not actual)
        while dump.stdout.read(65536):
            pass
        require(dump.wait() == 0)


def run(job, operation, request):
    require(request["version"] == 1 and request["operation"] == operation)
    require(all(request[key] == job[key] for key in ("state", "copy", "target")))
    if operation == "backup":
        subprocess.run([job["systemctl"], "start", job["service"]], check=True)
        return {}
    restic = [job["restic"], "--no-cache", "--no-lock", "-r", job["repository"], "-p", job["passwordFile"]]
    store = json.loads(subprocess.check_output([*restic, "cat", "config"]))["id"]
    require(re.fullmatch(r"[a-f0-9]{64}", store))
    points = list(catalog(restic, job, store))
    if operation in ("points", "status"):
        report = {"store": store, "points": points}
        if operation == "status":
            result = subprocess.check_output([job["systemctl"], "show", "--property=Result", "--value", job["service"]])
            report["failed"] = result.strip() != b"success"
        return report
    point = request["point"]
    require([p for p in points if p["id"] == point["id"]] == [point])
    selector = point["id"] + ":" + point["scope"]
    root = Path(request["destination"])
    check_destination(root)
    if operation == "restore":
        root.mkdir(mode=0o700)
        subprocess.run([*restic, "restore", selector, "--target", root, "--verify"],
                       stdout=subprocess.DEVNULL, check=True)
        return {"receipt": {"snapshot": selector}}
    require(operation == "verify" and request["receipt"] == {"snapshot": selector})
    require(root.resolve(strict=True) == root and root.is_dir())
    require(root.stat().st_uid == os.geteuid() and stat.S_IMODE(root.stat().st_mode) == 0o700)
    verify(restic, selector, root)
    return {"verified": True}


if __name__ == "__main__":
    with open(sys.argv[1]) as config:
        result = run(json.load(config), sys.argv[2], json.load(sys.stdin))
    print(json.dumps({"version": 1, **result}))
