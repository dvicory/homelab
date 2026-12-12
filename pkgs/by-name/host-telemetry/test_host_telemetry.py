"""Unit tests for host_telemetry against recorded `zpool status -j -p` and
`smartctl --json` documents (fixtures/), plus synthetic scan-state and disk
discovery cases. Fake zpool, smartctl and lsblk commands exercise real command
handling, selection, exit statuses and atomic replacement without device reads."""

import contextlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import host_telemetry  # noqa: E402

FIXTURES = os.path.join(HERE, "fixtures")

FAKE_ZPOOL = """#!{python}
import os, sys
code = int(os.environ.get("FAKE_ZPOOL_EXIT", "0"))
fixture = os.environ.get("FAKE_ZPOOL_FIXTURE")
if fixture:
    sys.stdout.write(open(fixture).read().replace("@DEV@", os.environ["FAKE_DEV"]))
sys.exit(code)
"""

FAKE_SMARTCTL = """#!{python}
import json, os, sys
plan = json.load(open(os.environ["FAKE_SMART_PLAN"]))
path = sys.argv[-1]
with open(os.environ["FAKE_SMART_CALLS"], "a") as calls:
    calls.write(path + "\\n")
entry = plan[path]
if entry.get("broken"):
    sys.stdout.write("not json")
    sys.exit(0)
sys.stdout.write(open(entry["fixture"]).read().replace("@PATH@", path))
sys.exit(entry["exit"])
"""

FAKE_LSBLK = """#!{python}
import json, os, sys
document = json.load(open(os.environ["FAKE_LSBLK_PLAN"]))
sys.stdout.write("not json" if document == "broken" else json.dumps(document))
sys.exit(int(os.environ.get("FAKE_LSBLK_EXIT", "0")))
"""


def read(path):
    with open(path) as handle:
        return handle.read()


def parse(path):
    samples = {}
    with open(path) as handle:
        for line in handle:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            name_labels, value = line.rsplit(" ", 1)
            samples[name_labels] = float(value)
    return samples


class Environment:
    def __init__(self):
        self.root = tempfile.TemporaryDirectory()
        self.dir = self.root.name
        self.dev = os.path.join(self.dir, "dev")
        os.makedirs(os.path.join(self.dev, "by-id"))
        os.makedirs(os.path.join(self.dev, "by-path"))
        self.output_dir = os.path.join(self.dir, "textfile")
        os.makedirs(self.output_dir)
        for name, template in (("zpool", FAKE_ZPOOL), ("smartctl", FAKE_SMARTCTL), ("lsblk", FAKE_LSBLK)):
            path = os.path.join(self.dir, name)
            with open(path, "w") as handle:
                handle.write(template.format(python=sys.executable))
            os.chmod(path, 0o755)
        self.zpool = os.path.join(self.dir, "zpool")
        self.smartctl = os.path.join(self.dir, "smartctl")
        self.lsblk = os.path.join(self.dir, "lsblk")

    def node(self, name):
        path = os.path.join(self.dev, name)
        open(path, "w").close()
        return path

    def link(self, link, target):
        os.symlink(target, os.path.join(self.dev, link))
        return os.path.join(self.dev, link)

    def close(self):
        self.root.cleanup()


class ZpoolTest(unittest.TestCase):
    def setUp(self):
        self.env = Environment()
        env = self.env
        for disk in ("nvme0n1", "nvme0n1p2", "nvme1n1", "nvme1n1p2"):
            env.node(disk)
        # zpool reports by-id partition paths; the declaration names by-path disks.
        env.link("by-id/nvme-EXAMPLE_A-part2", os.path.join(env.dev, "nvme0n1p2"))
        env.link("by-id/nvme-EXAMPLE_B-part2", os.path.join(env.dev, "nvme1n1p2"))
        self.disk_a = env.link("by-path/pci-a-nvme-1", os.path.join(env.dev, "nvme0n1"))
        self.disk_b = env.link("by-path/pci-b-nvme-1", os.path.join(env.dev, "nvme1n1"))
        self.output = os.path.join(env.output_dir, "zpool.prom")
        os.environ["FAKE_DEV"] = env.dev
        os.environ.pop("FAKE_ZPOOL_EXIT", None)

    def tearDown(self):
        self.env.close()

    def run_fixture(self, fixture, exit_code=0):
        if fixture is None:
            os.environ.pop("FAKE_ZPOOL_FIXTURE", None)
        else:
            os.environ["FAKE_ZPOOL_FIXTURE"] = os.path.join(FIXTURES, fixture)
        os.environ["FAKE_ZPOOL_EXIT"] = str(exit_code)
        return host_telemetry.main([
            "zpool", "--zpool", self.env.zpool, "--output", self.output,
            "--disk", f"rpool-a={self.disk_a}", "--disk", f"rpool-b={self.disk_b}",
        ])

    def test_online_pool(self):
        self.assertEqual(self.run_fixture("zpool-online.json"), 0)
        samples = parse(self.output)
        self.assertEqual(samples['homelab_zpool_present{pool="rpool"}'], 1)
        self.assertEqual(samples['homelab_zpool_healthy{pool="rpool"}'], 1)
        self.assertEqual(samples['homelab_zpool_state{pool="rpool",state="ONLINE"}'], 1)
        self.assertEqual(samples['homelab_zpool_scrub_active{pool="rpool"}'], 0)
        self.assertEqual(samples['homelab_zpool_scrub_end_time_seconds{pool="rpool"}'], 1790851949)
        self.assertEqual(samples['homelab_zpool_scrub_errors{pool="rpool"}'], 0)
        for vdev in ("rpool-a", "rpool-b"):
            for kind in ("read", "write", "checksum"):
                self.assertEqual(samples[f'homelab_zpool_vdev_errors{{pool="rpool",type="{kind}",vdev="{vdev}"}}'], 0)
        # Device paths, which can embed serial numbers, never become labels.
        self.assertNotIn("EXAMPLE", read(self.output))

    def test_degraded_pool(self):
        self.assertEqual(self.run_fixture("zpool-degraded.json"), 0)
        samples = parse(self.output)
        self.assertEqual(samples['homelab_zpool_healthy{pool="rpool"}'], 0)
        self.assertEqual(samples['homelab_zpool_state{pool="rpool",state="DEGRADED"}'], 1)
        self.assertEqual(samples['homelab_zpool_vdev_healthy{pool="rpool",vdev="rpool-b"}'], 0)
        self.assertEqual(samples['homelab_zpool_vdev_healthy{pool="rpool",vdev="rpool-a"}'], 1)

    def test_device_errors(self):
        self.assertEqual(self.run_fixture("zpool-device-errors.json"), 0)
        samples = parse(self.output)
        self.assertEqual(samples['homelab_zpool_vdev_errors{pool="rpool",type="read",vdev="rpool-a"}'], 2)
        self.assertEqual(samples['homelab_zpool_vdev_errors{pool="rpool",type="checksum",vdev="rpool-a"}'], 5)
        self.assertEqual(samples['homelab_zpool_vdev_errors{pool="rpool",type="write",vdev="rpool-a"}'], 0)

    def test_scrub_with_errors(self):
        self.assertEqual(self.run_fixture("zpool-scrub-errors.json"), 0)
        samples = parse(self.output)
        self.assertEqual(samples['homelab_zpool_scrub_active{pool="rpool"}'], 0)
        self.assertEqual(samples['homelab_zpool_scrub_end_time_seconds{pool="rpool"}'], 1790851949)
        self.assertEqual(samples['homelab_zpool_scrub_errors{pool="rpool"}'], 3)

    def test_canceled_scrub_and_finished_resilver_report_epoch(self):
        # Synthetic variants retain nonzero scan timestamps and errors; neither
        # is a completed scrub. Publication must also remove previous errors.
        for fixture in ("zpool-scrub-canceled.json", "zpool-resilver-finished.json"):
            with self.subTest(fixture=fixture):
                self.assertEqual(self.run_fixture("zpool-scrub-errors.json"), 0)
                expected = parse(self.output)
                del expected['homelab_zpool_scrub_errors{pool="rpool"}']
                expected['homelab_zpool_scrub_active{pool="rpool"}'] = 0
                expected['homelab_zpool_scrub_end_time_seconds{pool="rpool"}'] = 0
                self.assertEqual(self.run_fixture(fixture), 0)
                # Includes pool health, declared vdev labels and all counters.
                self.assertEqual(parse(self.output), expected)

    def test_running_and_missing_scan_publication(self):
        for function, state in (("SCRUB", "SCANNING"), ("RESILVER", "SCANNING"),
                                (None, None), ("", "")):
            with self.subTest(function=function, state=state):
                self.assertEqual(self.run_fixture("zpool-scrub-errors.json"), 0)
                expected = parse(self.output)
                del expected['homelab_zpool_scrub_errors{pool="rpool"}']
                scrubbing = function == "SCRUB"
                expected['homelab_zpool_scrub_active{pool="rpool"}'] = int(scrubbing)
                if scrubbing:
                    del expected['homelab_zpool_scrub_end_time_seconds{pool="rpool"}']
                else:
                    expected['homelab_zpool_scrub_end_time_seconds{pool="rpool"}'] = 0
                document = json.loads(read(os.path.join(FIXTURES, "zpool-scrub-errors.json")))
                pool = document["pools"]["rpool"]
                if function is None:
                    del pool["scan_stats"]
                elif not function:
                    pool["scan_stats"] = {}
                else:
                    pool["scan_stats"].update(function=function, state=state)
                fixture = os.path.join(self.env.dir, "scan-variant.json")
                with open(fixture, "w") as handle:
                    json.dump(document, handle)
                self.assertEqual(self.run_fixture(fixture), 0)
                self.assertEqual(parse(self.output), expected)

    def test_undeclared_device_uses_guid(self):
        os.environ["FAKE_ZPOOL_FIXTURE"] = os.path.join(FIXTURES, "zpool-online.json")
        os.environ["FAKE_ZPOOL_EXIT"] = "0"
        self.assertEqual(host_telemetry.main([
            "zpool", "--zpool", self.env.zpool, "--output", self.output, "--disk", f"rpool-a={self.disk_a}",
        ]), 0)
        samples = parse(self.output)
        self.assertIn('homelab_zpool_vdev_errors{pool="rpool",type="read",vdev="guid-1002"}', samples)

    def test_failing_command_keeps_previous_file(self):
        self.assertEqual(self.run_fixture("zpool-online.json"), 0)
        before = read(self.output)
        past = time.time() - 3600
        os.utime(self.output, (past, past))
        mtime = os.stat(self.output).st_mtime
        self.assertEqual(self.run_fixture(None, exit_code=1), host_telemetry.COLLECTION_FAILED)
        self.assertEqual(read(self.output), before)
        self.assertEqual(os.stat(self.output).st_mtime, mtime)
        # Invalid JSON with a zero exit status is a failure too.
        self.assertEqual(self.run_fixture("smart-command-line-error.json"), host_telemetry.COLLECTION_FAILED)
        self.assertEqual(os.stat(self.output).st_mtime, mtime)
        self.assertEqual(os.listdir(self.env.output_dir), ["zpool.prom"])


class SmartTest(unittest.TestCase):
    def setUp(self):
        self.env = Environment()
        env = self.env
        self.disks = {}
        for name, node, link in (
            ("media1", "sda", "by-id/wwn-0x5000c50000000001"),
            ("spare-c", "sdb", "by-id/wwn-0x5000c50000000002"),
            ("rpool-a", "nvme0n1", "by-path/pci-a-nvme-1"),
        ):
            self.disks[name] = env.link(link, env.node(node))
        self.output = os.path.join(env.output_dir, "smart.prom")
        self.plan_path = os.path.join(env.dir, "plan.json")
        os.environ["FAKE_SMART_PLAN"] = self.plan_path
        self.discovery = {"blockdevices": []}
        self.discovery_exit = 0
        self.extra_plan = {}
        self.discovery_path = os.path.join(env.dir, "discovery.json")
        self.calls = os.path.join(env.dir, "smart-calls")
        self.sysfs = os.path.join(env.dir, "sys", "class", "block")
        os.makedirs(self.sysfs)
        os.environ["FAKE_LSBLK_PLAN"] = self.discovery_path
        os.environ["FAKE_SMART_CALLS"] = self.calls

    def tearDown(self):
        self.env.close()

    def run_plan(self, plan):
        entries = {}
        for name, value in plan.items():
            if value == "broken":
                entries[self.disks[name]] = {"broken": True}
            else:
                fixture, code = value
                entries[self.disks[name]] = {"fixture": os.path.join(FIXTURES, fixture), "exit": code}
        for path, (fixture, code) in self.extra_plan.items():
            entries[path] = {"fixture": os.path.join(FIXTURES, fixture), "exit": code}
        with open(self.plan_path, "w") as handle:
            json.dump(entries, handle)
        with open(self.discovery_path, "w") as handle:
            json.dump(self.discovery, handle)
        open(self.calls, "w").close()
        os.environ["FAKE_LSBLK_EXIT"] = str(self.discovery_exit)
        args = ["smart", "--smartctl", self.env.smartctl, "--lsblk", self.env.lsblk, "--output", self.output]
        for name in sorted(self.disks):
            args += ["--disk", f"{name}={self.disks[name]}"]
        with (
            mock.patch.object(host_telemetry, "SYSFS_BLOCK", self.sysfs),
            mock.patch.object(host_telemetry, "DISK_LINKS",
                              (os.path.join(self.env.dev, "by-id"), os.path.join(self.env.dev, "by-path"))),
        ):
            return host_telemetry.main(args)

    def labels(self, name):
        return f'disk="{name}",id="{os.path.basename(self.disks[name])}"'

    def healthy_plan(self):
        return {
            "media1": ("smart-sas-healthy.json", 0),
            "spare-c": ("smart-sata-healthy.json", 0),
            "rpool-a": ("smart-nvme-healthy.json", 0),
        }

    def discovered(self, node, *, transport=None, subsystems="block:scsi:pci", virtual=False):
        path = self.env.node(node)
        root = os.path.join(self.env.dir, "sys", "devices", "virtual" if virtual else "pci", "block", node)
        os.makedirs(os.path.join(root, "device"))
        os.symlink(root, os.path.join(self.sysfs, node))
        self.discovery["blockdevices"].append({
            "name": path, "type": "disk", "tran": transport, "subsystems": subsystems,
        })
        return path

    def test_discovery_selects_physical_non_usb_and_deduplicates_required(self):
        node = self.discovered("sdd")
        alias = self.env.link("by-id/wwn-0x5000c50000000004", node)
        self.env.link("by-path/pci-new-scsi-0", node)
        self.extra_plan[alias] = ("smart-sas-healthy.json", 0)
        self.discovery["blockdevices"].append(dict(self.discovery["blockdevices"][0]))
        self.discovery["blockdevices"].append({
            "name": os.path.realpath(self.disks["media1"]), "type": "disk",
            "tran": None, "subsystems": "block:scsi:pci",
        })
        self.discovered("sde", transport="usb")
        self.discovered("sdf", subsystems="block:scsi:usb:pci")
        self.discovered("vda", subsystems="block:virtio:pci")
        self.discovered("synthetic", virtual=True)
        self.assertEqual(self.run_plan(self.healthy_plan()), 0)
        samples = parse(self.output)
        name = os.path.basename(alias)
        self.assertEqual(samples[f'homelab_smart_healthy{{disk="{name}",id="{name}"}}'], 1)
        calls = read(self.calls).splitlines()
        self.assertEqual(calls.count(alias), 1)
        self.assertEqual(calls.count(self.disks["media1"]), 1)
        self.assertEqual(set(calls), set(self.disks.values()) | {alias})

    def test_discovered_nvme_uses_private_topology_not_serial_alias(self):
        node = self.discovered("nvme9n1", transport="nvme", subsystems="block:nvme:pci")
        self.env.link("by-id/nvme-EXAMPLE_SERIAL", node)
        alias = self.env.link("by-path/pci-new-nvme-1", node)
        self.extra_plan[alias] = ("smart-nvme-healthy.json", 0)
        self.assertEqual(self.run_plan(self.healthy_plan()), 0)
        name = os.path.basename(alias)
        self.assertEqual(parse(self.output)[f'homelab_smart_healthy{{disk="{name}",id="{name}"}}'], 1)
        self.assertNotIn("EXAMPLE_SERIAL", read(self.output))

    def test_required_missing_disk_remains_reported_without_discovery(self):
        os.unlink(os.path.realpath(self.disks["media1"]))
        plan = self.healthy_plan()
        plan["media1"] = ("smart-open-failed.json", 2)
        self.assertEqual(self.run_plan(plan), 0)
        samples = parse(self.output)
        self.assertEqual(samples[f"homelab_smart_device_up{{{self.labels('media1')}}}"], 0)
        self.assertNotIn(f"homelab_smart_healthy{{{self.labels('media1')}}}", samples)
        self.assertEqual(samples[f"homelab_smart_healthy{{{self.labels('spare-c')}}}"], 1)

    def test_unread_discovered_disk_does_not_hide_other_disks(self):
        node = self.discovered("sdd")
        alias = self.env.link("by-id/wwn-0x5000c50000000004", node)
        self.extra_plan[alias] = ("smart-open-failed.json", 2)
        self.assertEqual(self.run_plan(self.healthy_plan()), 0)
        name = os.path.basename(alias)
        self.assertEqual(parse(self.output)[f'homelab_smart_device_up{{disk="{name}",id="{name}"}}'], 0)
        self.assertEqual(parse(self.output)[f"homelab_smart_healthy{{{self.labels('media1')}}}"], 1)

    def test_discovery_and_identity_failures_keep_previous_publication(self):
        self.assertEqual(self.run_plan(self.healthy_plan()), 0)
        before = read(self.output)
        past = time.time() - 3600
        os.utime(self.output, (past, past))
        mtime = os.stat(self.output).st_mtime
        for document, code in (("broken", 0), ({}, 0), ({"blockdevices": []}, 1)):
            with self.subTest(document=document, code=code):
                self.discovery, self.discovery_exit = document, code
                self.assertEqual(self.run_plan(self.healthy_plan()), host_telemetry.COLLECTION_FAILED)
                self.assertEqual(read(self.output), before)
                self.assertEqual(os.stat(self.output).st_mtime, mtime)
        self.discovery, self.discovery_exit = {"blockdevices": []}, 0
        self.discovered("sdd")
        self.assertEqual(self.run_plan(self.healthy_plan()), host_telemetry.COLLECTION_FAILED)
        self.assertEqual(read(self.output), before)
        self.assertEqual(os.stat(self.output).st_mtime, mtime)

    def test_healthy_sas_sata_and_nvme(self):
        self.assertEqual(self.run_plan(self.healthy_plan()), 0)
        samples = parse(self.output)
        for name in self.disks:
            self.assertEqual(samples[f"homelab_smart_device_up{{{self.labels(name)}}}"], 1)
            self.assertEqual(samples[f"homelab_smart_healthy{{{self.labels(name)}}}"], 1)
        self.assertEqual(samples[f"homelab_smart_scsi_grown_defects{{{self.labels('media1')}}}"], 0)
        self.assertEqual(samples[f"homelab_smart_ata_reallocated_sectors{{{self.labels('spare-c')}}}"], 0)
        self.assertEqual(samples[f"homelab_smart_ata_pending_sectors{{{self.labels('spare-c')}}}"], 0)
        self.assertEqual(samples[f"homelab_smart_nvme_critical_warning{{{self.labels('rpool-a')}}}"], 0)
        self.assertEqual(samples[f"homelab_smart_temperature_celsius{{{self.labels('media1')}}}"], 34)

    def test_missing_nvme_fields_are_not_zero(self):
        document = json.loads(read(os.path.join(FIXTURES, "smart-nvme-healthy.json")))
        fixture = os.path.join(self.env.dir, "partial-nvme.json")
        plan = self.healthy_plan()
        plan["rpool-a"] = (fixture, 0)
        for fields in ({}, {"critical_warning": 0}, {"media_errors": 0},
                       {"critical_warning": 0, "media_errors": 0}):
            with self.subTest(fields=fields):
                document["nvme_smart_health_information_log"] = fields
                with open(fixture, "w") as handle:
                    json.dump(document, handle)
                self.assertEqual(self.run_plan(plan), 0)
                samples = parse(self.output)
                for field in ("critical_warning", "media_errors"):
                    key = f"homelab_smart_nvme_{field}{{{self.labels('rpool-a')}}}"
                    if field in fields:
                        self.assertEqual(samples[key], 0)
                    else:
                        self.assertNotIn(key, samples)

    def test_failed_drive(self):
        plan = self.healthy_plan()
        plan["spare-c"] = ("smart-sata-failed.json", 8)
        self.assertEqual(self.run_plan(plan), 0)
        samples = parse(self.output)
        self.assertEqual(samples[f"homelab_smart_device_up{{{self.labels('spare-c')}}}"], 1)
        self.assertEqual(samples[f"homelab_smart_healthy{{{self.labels('spare-c')}}}"], 0)
        self.assertEqual(samples[f"homelab_smart_ata_reallocated_sectors{{{self.labels('spare-c')}}}"], 412)
        self.assertEqual(samples[f"homelab_smart_ata_pending_sectors{{{self.labels('spare-c')}}}"], 24)

    def test_attribute_threshold_flags_distinguish_current_from_past_failure(self):
        for exit_status, healthy in ((16, 0), (32, 1), (48, 0)):
            with self.subTest(exit_status=exit_status):
                plan = self.healthy_plan()
                plan["spare-c"] = ("smart-sata-healthy.json", exit_status)
                self.assertEqual(self.run_plan(plan), 0)
                samples = parse(self.output)
                self.assertEqual(samples[f"homelab_smart_device_up{{{self.labels('spare-c')}}}"], 1)
                self.assertEqual(samples[f"homelab_smart_healthy{{{self.labels('spare-c')}}}"], healthy)

    def test_grown_defects_rise(self):
        self.assertEqual(self.run_plan(self.healthy_plan()), 0)
        key = f"homelab_smart_scsi_grown_defects{{{self.labels('media1')}}}"
        self.assertEqual(parse(self.output)[key], 0)
        plan = self.healthy_plan()
        plan["media1"] = ("smart-sas-grown-defects.json", 0)
        self.assertEqual(self.run_plan(plan), 0)
        samples = parse(self.output)
        self.assertEqual(samples[key], 17)
        self.assertEqual(samples[f"homelab_smart_healthy{{{self.labels('media1')}}}"], 1)

    def test_unopenable_disk_reports_down_and_others_still_written(self):
        # An open failure, and a missing device smartctl cannot type.
        for fixture, code in (("smart-open-failed.json", 2), ("smart-command-line-error.json", 1)):
            plan = self.healthy_plan()
            plan["media1"] = (fixture, code)
            self.assertEqual(self.run_plan(plan), 0)
            samples = parse(self.output)
            self.assertEqual(samples[f"homelab_smart_device_up{{{self.labels('media1')}}}"], 0)
            self.assertNotIn(f"homelab_smart_healthy{{{self.labels('media1')}}}", samples)
            self.assertEqual(samples[f"homelab_smart_device_up{{{self.labels('spare-c')}}}"], 1)
            self.assertEqual(samples[f"homelab_smart_device_up{{{self.labels('rpool-a')}}}"], 1)

    def test_smartctl_failure_keeps_previous_file(self):
        self.assertEqual(self.run_plan(self.healthy_plan()), 0)
        before = read(self.output)
        past = time.time() - 3600
        os.utime(self.output, (past, past))
        mtime = os.stat(self.output).st_mtime
        for failure in ("broken", ("zpool-online.json", 0)):
            plan = self.healthy_plan()
            plan["spare-c"] = failure
            self.assertEqual(self.run_plan(plan), host_telemetry.COLLECTION_FAILED)
            self.assertEqual(read(self.output), before)
            self.assertEqual(os.stat(self.output).st_mtime, mtime)
        missing = host_telemetry.main([
            "smart", "--smartctl", os.path.join(self.env.dir, "absent"), "--lsblk", self.env.lsblk,
            "--output", self.output,
            "--disk", f"media1={self.disks['media1']}",
        ])
        self.assertEqual(missing, host_telemetry.COLLECTION_FAILED)
        self.assertEqual(os.stat(self.output).st_mtime, mtime)
        self.assertEqual(os.listdir(self.env.output_dir), ["smart.prom"])


class JellyfinTest(unittest.TestCase):
    def setUp(self):
        self.env = Environment()
        self.addCleanup(self.env.close)
        self.output = os.path.join(self.env.output_dir, "status.prom")
        self.check = os.environ.get("ACCELERATION_CHECK", os.path.join(
            HERE, "../../../docs/operations/jellyfin-acceleration-check.sh"))
        environment = mock.patch.dict(os.environ, COMPUTE_PROJECT="compute", COMPUTE_INSTANCE="compute-1",
                                      PATH=self.env.dir + os.pathsep + os.environ["PATH"])
        environment.start()
        self.addCleanup(environment.stop)

    def collect(self, source):
        args = ["jellyfin-" + source, "--output", self.output]
        if source == "acceleration":
            args += ["--check", self.check]
        with contextlib.redirect_stderr(io.StringIO()) as journal:
            result = host_telemetry.main(args)
        self.assertNotIn("private", journal.getvalue())
        return result

    def assert_stale(self, source):
        before = read(self.output)
        os.utime(self.output, (100, 100))
        self.assertEqual(self.collect(source), host_telemetry.COLLECTION_FAILED)
        self.assertEqual(read(self.output), before)
        self.assertEqual(os.stat(self.output).st_mtime, 100)

    def test_passive_probe_and_transport_failure(self):
        # Exercise the real in-container shell against a harmless character
        # device. No Incus, GPU, real configuration, or ffmpeg involved.
        for name, body in {
            "incus": r'''
                echo private >&2
                case "$*" in *"exec local:compute-1 "*) ;; *) exit 1 ;; esac
                case "$*" in
                  *"get configmap "*) printf '{"encoding":{"hardwareAccelerationType":"%s"}}' "$MODE" ;;
                  *"exec deployment/jellyfin "*)
                    [ "$MODE" = qsv ] && [ "$PROBE" != failed ] || exit 1
                    while [ "$1" != "-c" ] || [ "$2" = jellyfin ]; do shift || exit 1; done
                    sh -c "$2" sh /dev/null "$FAKE_BIN"
                    ;;
                  *) exit 1 ;;
                esac''',
            "stat": 'echo "506 660"',
            "id": 'echo "751 506"',
            "vainfo": '''if [ "$PROBE" = fallback ]; then
                    echo "iHD initialization failed" >&2
                    echo "Driver version: i965"
                    echo VAEntrypointEncSlice
                    exit 0
                fi
                echo "Driver version: private iHD"
                [ "$PROBE" = usable ] && echo VAEntrypointEncSlice
                exit 0''',
        }.items():
            path = os.path.join(self.env.dir, name)
            with open(path, "w") as script:
                script.write("#!" + shutil.which("bash") + "\n" + body + "\n")
            os.chmod(path, 0o755)
        os.environ.update(FAKE_BIN=self.env.dir, MODE="qsv", PROBE="usable")
        required = "homelab_jellyfin_acceleration_required"
        usable = "homelab_jellyfin_acceleration_usable"
        self.assertEqual(self.collect("acceleration"), 0)
        self.assertEqual(parse(self.output), {required: 1, usable: 1})
        for probe in ("degraded", "fallback"):
            os.environ["PROBE"] = probe
            self.assertEqual(self.collect("acceleration"), 0)
            self.assertEqual(parse(self.output), {required: 1, usable: 0})
        os.environ["PROBE"] = "failed"
        self.assert_stale("acceleration")
        os.environ["MODE"] = "private"
        self.assert_stale("acceleration")
        os.environ["MODE"] = "none"
        self.assertEqual(self.collect("acceleration"), 0)
        self.assertEqual(parse(self.output), {required: 0})

    def test_cache_volume_identity_and_freshness(self):
        pod = {"metadata": {"uid": "current"}, "spec": {
            "nodeName": "compute-1", "volumes": [{"name": "cache", "emptyDir": {}}],
            "containers": [{"name": "jellyfin", "volumeMounts": [{"name": "cache", "mountPath": "/cache"}]}],
        }}
        volume = {"name": "cache", "time": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "usedBytes": 42}
        stats = {"podRef": {"uid": "current"}, "volume": [volume],
                 "containers": [{"rootfs": {"usedBytes": 123}}], "ephemeral-storage": {"usedBytes": 456}}
        summary = {"pods": [{"podRef": {"uid": "old"}, "volume": [dict(volume, usedBytes=999)]}, stats]}
        with mock.patch.object(host_telemetry, "jellyfin_command") as command:
            command.side_effect = lambda *args: json.dumps(summary if "--raw" in args else {"items": [pod]})
            self.assertEqual(self.collect("cache"), 0)
            self.assertEqual(parse(self.output), {"homelab_jellyfin_cache_bytes": 42})
            for change in ({"name": "config"}, {"usedBytes": -1}, {"usedBytes": None},
                           {"time": "2000-01-01T00:00:00Z"}):
                with mock.patch.dict(volume, change):
                    self.assert_stale("cache")
            del stats["volume"]
            self.assert_stale("cache")
            command.side_effect = subprocess.TimeoutExpired("private", 25)
            self.assert_stale("cache")


if __name__ == "__main__":
    unittest.main(verbosity=2)
