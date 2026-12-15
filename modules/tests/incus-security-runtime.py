from copy import deepcopy
import json
import shlex


IC = "timeout --kill-after=5s 60s incus"
GUEST = f"{IC} --project compute"
PROJECT = "/1.0/projects/compute"
PROFILE = "/1.0/profiles/compute-1?project=compute"
INSTANCE = "/1.0/instances/compute-1?project=compute"

descriptor = json.loads(descriptor_json)
compute = deepcopy(normal)
compute["profiles"][0]["config"]["boot.autostart"] = "false"
legacy = deepcopy(compute)
old_project = legacy["projects"][0]["config"]
old_project["restricted.containers.privilege"] = "unprivileged"
old_project["restricted.idmap.uid"] = "1000000-1065535"
old_project["restricted.idmap.gid"] = "1000000-1000504,505,1000506-1065535"
old_profile = legacy["profiles"][0]
old_profile["config"]["raw.idmap"] = (
    "uid 1000000-1065535 0-65535\n"
    "gid 1000000-1000504 0-504\n"
    "gid 505 505\n"
    "gid 1000506-1065535 506-65535"
)
old_profile["devices"]["eth0"]["host_name"] = "veth-comp-1"


def query(path):
    return json.loads(machine.succeed(f"{IC} query {shlex.quote(path)}"))


def preseed(seed):
    machine.succeed(f"printf %s {shlex.quote(json.dumps(seed))} | {IC} admin init --preseed")


def put(path, data):
    return f"{IC} query -X PUT {shlex.quote(path)} -d {shlex.quote(json.dumps(data))}"


def rejected(command, reason):
    output = machine.fail(command + " 2>&1")
    assert reason in output, output


def stopped_compute(seed):
    project = query(PROJECT)["config"]
    assert seed["projects"][0]["config"].items() <= project.items(), project
    assert project["restricted"] == "true"
    assert project["restricted.containers.lowlevel"] == "block"
    assert project["restricted.containers.privilege"] == ("isolated" if seed is compute else "unprivileged")
    assert project["restricted.devices.nic"] == "managed"
    profile = query(PROFILE)
    expected = seed["profiles"][0]
    for key in ("config", "devices", "description"):
        assert profile[key] == expected[key], profile
    guest = query(INSTANCE)
    assert guest["status"] == "Stopped" and guest["profiles"] == ["compute-1"], guest
    config = guest["expanded_config"]
    assert "boot.autostart" not in guest["config"]
    assert config["boot.autostart"] == "false"
    assert config["security.idmap.isolated"] == "true"
    assert config["security.privileged"] == "false"
    assert config["raw.idmap"] == expected["config"]["raw.idmap"]
    assert guest["expanded_devices"]["eth0"] == expected["devices"]["eth0"]
    if seed is compute:
        assert "restricted.idmap.uid" not in project and project["restricted.idmap.gid"] == "505"
        assert config["raw.idmap"] == "gid 505 505"
        assert "host_name" not in guest["expanded_devices"]["eth0"]
        assert config["volatile.idmap.base"] == "1000000"
    entries = json.loads(config["volatile.idmap.next"])
    for kind, rows in (
        ("Isuid", [(0, 1000000, 65536)]),
        ("Isgid", [(0, 1000000, 505), (505, 505, 1), (506, 1000506, 65030)]),
    ):
        assert sorted((r["Nsid"], r["Hostid"], r["Maprange"]) for r in entries if r[kind]) == rows, entries
    return config["volatile.uuid"]


def identity():
    return machine.succeed(
        "openssl x509 -in /var/lib/incus/server.crt -noout -fingerprint -sha256"
    ).strip()


def resources():
    project = query("/1.0/projects/security-proof")
    profile = query("/1.0/profiles/security-proof")
    trust = query("/1.0/certificates?recursion=1")
    pool = query("/1.0/storage-pools/default")
    return {
        "project": project["config"]["user.probe"],
        "profile": profile["config"]["user.probe"],
        "pool": {"driver": pool["driver"], "source": pool["config"]["source"]},
        "trust": sorted((cert["fingerprint"], cert["name"], cert["restricted"])
                        for cert in trust),
    }


def https_status(certificate=None):
    credential = "" if certificate is None else (
        f"--cert /tmp/{certificate}.crt --key /tmp/{certificate}.key"
    )
    return machine.succeed(
        "curl --silent --show-error --connect-timeout 5 --max-time 10 "
        "--cacert /var/lib/incus/server.crt "
        f"{credential} --output /tmp/api-result.json --write-out '%{{http_code}}' "
        "https://127.0.0.1:8443/1.0/projects/security-proof"
    ).strip()


def authorization():
    assert https_status("trusted") == "200"
    response = json.loads(machine.succeed("cat /tmp/api-result.json"))
    assert response["metadata"]["config"]["user.probe"] == "retained-project"
    assert https_status() == "403"
    assert https_status("untrusted") == "403"


def instance_data(*, initialize=False, validate=False):
    machine.succeed(f"{GUEST} start compute-1 || {{ {GUEST} info compute-1 --show-log; exit 1; }}")
    run = f"{GUEST} exec compute-1 --disable-stdin --"
    if initialize:
        machine.succeed(f"{run} /bin/sh -c 'printf retained-instance-data > /marker'")
    assert machine.succeed(f"{run} cat /marker") == "retained-instance-data"
    for kind in ("uid", "gid"):
        mapping = machine.succeed(f"{run} cat /proc/self/{kind}_map")
        rows = [tuple(map(int, line.split())) for line in mapping.splitlines()]
        expected = [(0, 1000000, 65536)] if kind == "uid" else [
            (0, 1000000, 505), (505, 505, 1), (506, 1000506, 65030)
        ]
        assert rows == expected, (kind, rows)
    if validate:
        inspect("maintenance", "false", "Running")
        machine.succeed("compute-guest --spec /run/normal.json adopt")
        preseed(normal)
        inspect("normal", "true", "Running")
    machine.succeed(f"{GUEST} stop compute-1 --force")


def inspect(generation, autostart, status):
    guest = json.loads(machine.succeed(f"compute-guest --spec /run/{generation}.json inspect"))["instance"]
    assert guest["status"] == status and guest["expanded_config"]["volatile.uuid"] == guest_uuid
    assert "boot.autostart" not in guest["config"]
    assert guest["expanded_config"]["boot.autostart"] == autostart


def stop_daemon():
    assert query(INSTANCE)["status"] == "Stopped"
    machine.succeed("systemctl stop incus.socket incus.service")
    assert machine.succeed(
        "systemctl show incus.service --property=ActiveState --value"
    ).strip() == "inactive"
    assert machine.succeed(
        "systemctl show incus.service --property=MainPID --value"
    ).strip() == "0"
    mounts = machine.succeed("findmnt -rn -o TARGET").splitlines()
    assert not any(path.startswith(("/var/lib/incus/", "/var/lib/incus-storage-pools/")) for path in mounts), mounts


def start_daemon(expected):
    # The startup unit runs incusd shutdown on stop, including pool unmounts.
    machine.succeed("systemctl start incus.socket incus.service incus-startup.service")
    machine.wait_for_unit("incus.service", timeout=90)
    machine.wait_until_succeeds(f"{IC} query /1.0", timeout=90)
    machine.wait_for_open_port(8443, timeout=60)
    version = query("/1.0")["environment"]["server_version"]
    client = machine.succeed(f"{IC} --version").strip()
    pid = int(machine.succeed("systemctl show incus.service --property=MainPID --value"))
    executable = machine.succeed(f"readlink -f /proc/{pid}/exe").strip()
    client_executable = machine.succeed("readlink -f $(command -v incus)").strip()
    environment = shlex.split(machine.succeed(
        "systemctl show incus.service --property=Environment --value"
    ))
    machine.log(
        f"Incus daemon={version} (package {expected['package_version']}) "
        f"client={client} (package {expected['client_package_version']}) "
        f"executable={executable} client_executable={client_executable}"
    )
    assert version == expected["daemon_version"], (version, expected)
    assert client == expected["client_version"], (client, expected)
    assert executable == expected["package"] + "/bin/incusd", (executable, expected)
    assert client_executable == expected["client"] + "/bin/incus", (client_executable, expected)
    assert "INCUS_UI=" + expected["ui"] in environment, environment


start_all()
machine.wait_for_unit("incus-preseed.service", timeout=120)
start_daemon(baseline_identity)
baseline_system = machine.succeed("readlink -f /run/current-system").strip()

with subtest("deployed 7.4 daemon retains real resources and accepts only a trusted client"):
    machine.succeed(
        f"{IC} project create security-proof -c user.probe=retained-project",
        f"{IC} profile create security-proof",
        f"{IC} profile set security-proof user.probe=retained-profile",
    )
    for name in ["trusted", "untrusted"]:
        machine.succeed(
            "openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 1 "
            f"-keyout /tmp/{name}.key -out /tmp/{name}.crt -subj /CN={name}"
        )
    machine.succeed(f"{IC} config trust add-certificate /tmp/trusted.crt --name security-proof")
    authorization()
    server_identity = identity()
    expected_resources = resources()
    assert expected_resources["project"] == "retained-project"
    assert expected_resources["profile"] == "retained-profile"
    assert expected_resources["pool"] == {
        "driver": "dir", "source": "/var/lib/incus-storage-pools/fixture"
    }
    assert [row[1:] for row in expected_resources["trust"]] == [("security-proof", False)]

with subtest("7.4 accepts the old compute profile but rejects tightening the project first"):
    for device in old_profile["devices"].values():
        if device["type"] == "disk" and "source" in device:
            machine.succeed(f"mkdir -p {shlex.quote(device['source'])}")
    for entry in descriptor["requiredPaths"]:
        if entry["path"] == descriptor["devices"]["secrets"]["source"]:
            continue  # The staging service mounts its own read-only tmpfs.
        path = shlex.quote(entry["path"])
        machine.succeed(
            f"install -d -m {entry['mode']} -o {entry['uid']} -g {entry['gid']} {path}",
            f"mount --bind {path} {path}",
        )
        if entry.get("readOnly"):
            machine.succeed(f"mount -o remount,bind,ro {path}")
    descriptor["publicKey"] = machine.succeed(stage_inputs).strip()
    machine.succeed("systemctl start compute-stage-secrets.service")
    for generation, seed in (("normal", normal), ("maintenance", compute), ("legacy", legacy)):
        profile = seed["profiles"][0]
        spec = {**descriptor, "projectConfig": seed["projects"][0]["config"],
                "config": profile["config"], "devices": profile["devices"]}
        machine.succeed(f"printf %s {shlex.quote(json.dumps(spec))} > /run/{generation}.json")
    machine.succeed("mkdir -p /var/lib/incus-storage-pools/incus-compute")
    preseed(legacy)
    machine.succeed(
        f"{GUEST} image import {image} --alias busybox",
        f"{GUEST} init busybox compute-1 -p compute-1",
    )
    instance_data(initialize=True)
    rejected(f"{IC} project set compute restricted.idmap.gid=505", 'low-level "raw.idmap"')
    guest_uuid = stopped_compute(legacy)
    machine.succeed("compute-guest --spec /run/legacy.json adopt")

with subtest("clean 7.4 daemon stop and full state plus external dir-pool cold backup"):
    stop_daemon()
    machine.succeed(
        "tar --xattrs --acls --numeric-owner -C /var/lib -cpf /tmp/incus-old-cold.tar incus incus-storage-pools"
    )

with subtest(f"production-selected {selected_identity['daemon_version']} daemon and client keep identity and trust"):
    machine.succeed(f"{baseline_system}/specialisation/security-update/bin/switch-to-configuration test")
    start_daemon(selected_identity)
    assert identity() == server_identity
    assert resources() == expected_resources
    authorization()

with subtest("a daemon restart before profile migration leaves the guest stopped"):
    assert stopped_compute(legacy) == guest_uuid
    stop_daemon()
    start_daemon(selected_identity)
    assert stopped_compute(legacy) == guest_uuid

with subtest("candidate rejects either legacy setting even under the original project ranges"):
    assert stopped_compute(legacy) == guest_uuid
    profile = query(PROFILE)
    update = {k: profile[k] for k in ("description", "config", "devices")}
    del update["devices"]["eth0"]["host_name"]
    rejected(put(PROFILE, update), 'low-level "raw.idmap" element 0')
    update["config"]["raw.idmap"] = "gid 505 505"
    rejected(put(PROFILE, {**update, "devices": old_profile["devices"]}),
             "Setting the host interface name is forbidden")
    assert stopped_compute(legacy) == guest_uuid

with subtest("one stopped profile PUT, then narrow the project before native compute preseed"):
    machine.succeed(put(PROFILE, update))
    project = query(PROJECT)
    del project["config"]["restricted.idmap.uid"]
    project["config"]["restricted.idmap.gid"] = "505"
    project["config"]["restricted.containers.privilege"] = "isolated"
    machine.succeed(put(PROJECT, {k: project[k] for k in ("description", "config")}))
    assert stopped_compute(compute) == guest_uuid
    machine.succeed("compute-guest --spec /run/maintenance.json adopt")
    preseed(compute)
    assert stopped_compute(compute) == guest_uuid

with subtest("a mismatched inspection leaves the hold in place until manual validation"):
    rejected("compute-guest --spec /run/normal.json inspect", 'config boot.autostart is "false", declared "true"')
    assert stopped_compute(compute) == guest_uuid
    inspect("maintenance", "false", "Stopped")
    instance_data(validate=True)

with subtest("cold-start restored 7.4 state recovers identity authorization and data"):
    stop_daemon()
    machine.succeed(
        "rm -rf /var/lib/incus /var/lib/incus-storage-pools",
        "tar --xattrs --acls --numeric-owner -C /var/lib -xpf /tmp/incus-old-cold.tar",
        f"{baseline_system}/bin/switch-to-configuration test",
    )
    start_daemon(baseline_identity)
    assert identity() == server_identity
    assert resources() == expected_resources
    authorization()
    instance_data()
    assert stopped_compute(legacy) == guest_uuid
