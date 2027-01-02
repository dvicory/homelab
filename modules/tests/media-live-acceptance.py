#!/usr/bin/env python3
"""Pinned native media API acceptance, using only owned Docker Linux volumes.

Requires Python/PyYAML, openssl, Docker Engine 26+ (volume-subpath), and an
explicit local unix Docker socket. Default linux/amd64 matches production;
Docker Desktop/emulation does not prove the Incus/MergerFS/host storage seam.
The Seerr rehearsal restores a stopped pre-upgrade directory, never opens an
old image on migrated data, and does not prove production backup or recovery.
The synthetic HTTPS Secret responder tests bootstrap transport, NOT K8s RBAC.
Bootstrap callers may opt into bounded, escaped failure output with supplied
credentials redacted. Other uncontrolled exceptions report only their class,
fixture source-line numbers and HTTP status, without exception arguments.
"""
import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from copy import deepcopy
from functools import partial
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
from threading import Lock
import time
from urllib.error import HTTPError
from urllib.parse import urlencode, urlsplit

import yaml

ROOT = Path(__file__).resolve().parents[2]
SCENARIOS = ("configuration", "authentication", "playback", "recovery")
DOCKER_HUB_PULL = Lock()


def require(condition, label):
    if not condition:
        raise AssertionError(label)


def state_difference(expected, actual, path=()):
    """Bounded field paths and numeric identities; never print API string values."""
    if expected == actual:
        return []
    result = []
    missing = object()
    if isinstance(expected, dict) and isinstance(actual, dict):
        children = ((str(key)[:80], expected.get(key, missing), actual.get(key, missing))
                    for key in sorted(expected.keys() | actual.keys()))
    elif isinstance(expected, list) and isinstance(actual, list):
        children = ((str(index), expected[index] if index < len(expected) else missing,
                     actual[index] if index < len(actual) else missing)
                    for index in range(max(len(expected), len(actual))))
    else:
        safe = lambda value: value if value is None or type(value) in (int, float, bool) else "missing" if type(value) is object else type(value).__name__
        return [{"path": list(path), "before": safe(expected), "after": safe(actual)}]
    for key, before, after in children:
        result.extend(state_difference(before, after, (*path, key)))
        if len(result) >= 16:
            break
    return result[:16]


def stable_disabled_prefix(items):
    """Only order disabled leaves preceding every selectable quality/group."""
    count = 0
    for item in items:
        if (item.get("allowed") is not False or item.get("items") or
                type(item.get("quality", {}).get("id")) is not int):
            break
        count += 1
    return sorted(items[:count], key=lambda item: item["quality"]["id"]) + items[count:]


def require_application_exit(status, failure, label):
    expected = 1 if failure else 0
    require(status == expected, f"{label} (exit {status}, expected {expected})")


def require_health(app, samples, issues):
    # One sample per native issue, or a single zero when healthy. A stale
    # check can keep an alert firing even when all current issues are present.
    expected = sorted((issue["source"], issue["type"], 1) for issue in issues) or [("", "", 0)]
    observed = []
    for line in samples:
        if line.startswith(app + "_system_health_issues{"):
            labels = dict(re.findall(r'[{,](source|type)="([^"]*)"', line))
            observed.append((labels["source"], labels["type"], float(line.rsplit(None, 1)[1])))
    require(sorted(observed) == expected, f"{app} health metrics disagree with native checks or severity")


def connected_to_api(tables, endpoint):
    # /proc/net/tcp{,6} in the writer's private network namespace.
    remote_port = f":{int(endpoint.rsplit(':', 1)[1]):04X}"
    return any(row[3] == "01" and row[2].endswith(remote_port)
               for row in map(str.split, tables.splitlines()) if len(row) >= 4)


def sab_errors(api, app):
    page = api(app, "/log?level=error&page=1&pageSize=20&sortKey=id&sortDirection=descending")
    return {row["id"]: row["message"] for row in page["records"] if row["logger"] == "Sabnzbd"}


def wait_for_sab_error(api, before, expected=None):
    # Arr flushes its log asynchronously. Compare with the server's own
    # response to the stale credential, never Configarr's console wording.
    deadline = time.monotonic() + 10
    while True:
        for app, prior in before.items():
            for event, message in sab_errors(api, app).items():
                if event > max(prior, default=0) and (expected is None or message == expected[app]):
                    return message
        require(time.monotonic() < deadline, "no new matching Arr rejection of the retired SAB credential")
        time.sleep(0.2)


def require_container_exit(result, failure, name, *, diagnostic_secrets=None):
    # Application output stays private unless the caller opts in with its
    # credential redactions. Keep the exception at the end of bootstrap logs.
    if result.returncode != (1 if failure else 0):
        streams = ("stderr",) if name == "fixture" else (
            ("stdout", "stderr") if diagnostic_secrets is not None else ()
        )
        for stream in streams:
            text = getattr(result, stream)
            if not text:
                continue
            for secret in diagnostic_secrets or ():
                if secret:
                    text = text.replace(secret, "[redacted]")
            # Escape controls before bounding the diagnostic, including its marker.
            output = json.dumps(text, ensure_ascii=True)
            limit = 2048 if name == "fixture" else 8192
            if len(output) > limit:
                output = (output[:limit - 14] + "...[truncated]" if name == "fixture"
                          else "[truncated]..." + output[-(limit - 14):])
            print(f"media-live-acceptance: {name} {stream}: {output}", file=sys.stderr)
    require_application_exit(result.returncode, failure, name)


def failure_label(error):
    if isinstance(error, AssertionError):
        return str(error)
    lines = []
    trace = error.__traceback__
    while trace is not None:
        if trace.tb_frame.f_code.co_filename == __file__ and trace.tb_frame.f_code.co_name != "<module>":
            lines.append(str(trace.tb_lineno))
        trace = trace.tb_next
    location = "media-live-acceptance.py:" + ",".join(lines) if lines else ""
    if isinstance(error, HTTPError):
        status = error.code if type(error.code) is int and 100 <= error.code <= 599 else "unknown"
        return f"HTTPError (HTTP {status}" + ("; " + location if location else "") + ")"
    return type(error).__name__ + (" (" + location + ")" if location else "")


def command(*args, timeout=60, env=None, stdin=None):
    result = subprocess.run(args, input=stdin, text=True, capture_output=True, timeout=timeout, env=env)
    # Do not leak generated credentials or application output on failure.
    require(result.returncode == 0, f"{args[0]} command failed (exit {result.returncode})")
    return result.stdout.strip()


def ensure_image(docker_prefix, env, image, platform, *, platform_inspect=True):
    require(re.fullmatch(r"[A-Za-z0-9./_:-]+@sha256:[a-f0-9]{64}", image),
            "native scenario requires digest-pinned images")
    label = "sha256:" + image[-64:-52]

    def available(reference, *, pulled=False):
        options = ("--platform", platform) if platform_inspect else ()
        local = subprocess.run([*docker_prefix, "image", "inspect", *options, "--format",
                                "{{.Os}}/{{.Architecture}}", reference],
                               capture_output=True, text=True, timeout=30, env=env)
        if local.returncode:
            return False
        # Before API 1.49 inspect can show only the daemon's preferred image.
        # A successful explicit-platform pull, not a cache hit, proves selection.
        return local.stdout.strip() == platform or (pulled and not platform_inspect)

    if available(image):
        return image
    # LinuxServer publishes the same indexes to Docker Hub. Change only
    # the registry, never the repository or the manifest digest.
    mirror = None
    if image.startswith("ghcr.io/linuxserver/"):
        mirror = "docker.io/" + image.removeprefix("ghcr.io/")
        if available(mirror):
            return mirror
    # Only acquisition is idempotent. Never repeat a container or an acceptance assertion.
    for delay in (0, 2, 8, 20):
        if delay:
            print(f"Registry throttled image pull ({label}); waiting {delay}s", file=sys.stderr)
            time.sleep(delay)
        # The GHCR worker can now share a registry with the Docker Hub worker.
        with ExitStack() as stack:
            if image.startswith("docker.io/"):
                stack.enter_context(DOCKER_HUB_PULL)
            pull_env = env
            if image == mirror:
                config = stack.enter_context(tempfile.TemporaryDirectory())
                # An explicit empty Hub entry also prevents auto-discovery of
                # a native credential helper by an otherwise empty Docker CLI.
                Path(config, "config.json").write_text('{"auths":{"https://index.docker.io/v1/":{}}}')
                pull_env = env | {"DOCKER_CONFIG": config}
            result = subprocess.run([*docker_prefix, "pull", "--quiet", "--platform", platform, image],
                                    capture_output=True, text=True, timeout=900, env=pull_env)
        if result.returncode == 0:
            require(available(image, pulled=True), f"pulled image unavailable for {platform} ({label})")
            return image
        require("toomanyrequests:" in result.stderr.lower(), f"image pull failed ({label}, exit {result.returncode})")
        if mirror and image != mirror:
            print(f"GHCR throttled {label}; using LinuxServer's Docker Hub digest", file=sys.stderr)
            image = mirror
    raise AssertionError(f"registry still throttling image pull after four attempts ({label})")


def prefetch_images(docker_prefix, env, images, platform, *, platform_inspect=True):
    # Overlap registries, not requests to a throttled registry. Repeated helper
    # images (including a throttled digest) have exactly one acquisition owner.
    registries = {}
    unique = dict.fromkeys(images)
    for image in unique:
        registries.setdefault(image.partition("/")[0], []).append(image)

    def acquire(group):
        for image in group:
            unique[image] = ensure_image(docker_prefix, env, image, platform, platform_inspect=platform_inspect)

    with ThreadPoolExecutor(max_workers=2) as pool:
        for pending in [pool.submit(acquire, group) for group in registries.values()]:
            pending.result()
    return unique



# Hundreds of native policy probes share one isolated interpreter, not HTTP
# state. Every request still opens a new connection and carries its own auth.
HTTP_WORKER = '''
import base64, json, sys
from urllib.error import HTTPError, URLError
from urllib.request import ProxyHandler, Request, build_opener
for line in sys.stdin:
    value = json.loads(line)
    payload = json.dumps(value["body"]).encode() if value["body"] is not None else None
    try:
        try:
            response = build_opener(ProxyHandler({})).open(
                Request(value["url"], payload, value["headers"], method=value["method"]), timeout=15)
        except HTTPError as error:
            response = error
        with response:
            print(json.dumps({"status": response.status, "cookie": response.headers.get("Set-Cookie"),
                              "body": base64.b64encode(response.read()).decode()}))
    except (URLError, OSError):
        print(json.dumps({"transportError": True}))
'''


def api_transport(stack, argv, env):
    host, child = socket.socketpair()
    stack.enter_context(host)
    host.settimeout(60)
    with child:
        process = stack.enter_context(subprocess.Popen(
            argv, stdin=child, stdout=child, stderr=subprocess.DEVNULL, env=env))
    stack.callback(process.kill)
    responses = stack.enter_context(host.makefile("rb"))

    def exchange(payload):
        host.sendall(payload.encode() + b"\n")
        line = responses.readline()
        require(line, "isolated native API worker exited")
        return json.loads(line)

    return exchange


def request_from_container(exchange, endpoint, path, *, key=None, method="GET", body=None,
                           jellyfin=False, binary=False, session=None, device="fixture"):
    headers = {"Content-Type": "application/json"}
    if session and "cookie" in session:
        headers["Cookie"] = session["cookie"]
    if key:
        headers["X-Api-Key"] = key
    if jellyfin:
        headers["Authorization"] = (
            f'MediaBrowser Client="homelab-acceptance", Device="Fixture", DeviceId="{device}", Version="1"'
            + (f', Token="{key}"' if key else "")
        )
        headers.pop("X-Api-Key", None)
    result = exchange(json.dumps({"url": f"http://{endpoint}{path}", "headers": headers, "method": method, "body": body}))
    if result.get("transportError"):
        raise OSError("isolated native API transport unavailable")
    if result["status"] >= 400:
        raise HTTPError("http://fixture", result["status"], "native API refused request", {}, None)
    if session is not None and result.get("cookie"):
        session["cookie"] = result["cookie"].split(";", 1)[0]
    raw = base64.b64decode(result["body"])
    return raw if binary else (json.loads(raw) if raw else None)


def page_from_container(docker, client, endpoint, path, headers):
    """GET a browser page without following redirects; return status, Location and body."""
    result = json.loads(docker("exec", client, "/lsiopy/bin/python", "-c", '''
import base64, json, sys
from urllib.error import HTTPError, URLError
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener
class Keep(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None
value = json.loads(sys.argv[1])
try:
    try:
        response = build_opener(ProxyHandler({}), Keep()).open(Request(value["url"], headers=value["headers"]), timeout=15)
    except HTTPError as error:
        response = error
    with response:
        print(json.dumps({"status": response.status, "location": response.headers.get("Location"),
                          "body": base64.b64encode(response.read()).decode()}))
except (URLError, OSError):
    print(json.dumps({"transportError": True}))
''', json.dumps({"url": f"http://{endpoint}{path}", "headers": headers})))
    if result.get("transportError"):
        raise OSError("isolated browser transport unavailable")
    result["body"] = base64.b64decode(result["body"])
    return result


def seerr_native_login(docker, client, endpoint, username, password):
    """Use a fresh native Jellyfin login and cookie session, never an API key."""
    result = json.loads(docker("exec", "-i", client, "/lsiopy/bin/python", "-c", '''
import json, sys
from http.cookiejar import CookieJar
from urllib.error import HTTPError
from urllib.request import HTTPCookieProcessor, ProxyHandler, Request, build_opener
value = json.load(sys.stdin)
opener = build_opener(ProxyHandler({}), HTTPCookieProcessor(CookieJar()))
headers = {'Content-Type': 'application/json', 'Origin': value['url']}
try:
    with opener.open(Request(value['url'] + '/api/v1/auth/jellyfin',
                            json.dumps(value['credentials']).encode(), headers), timeout=15) as response:
        logged_in = json.load(response)
    with opener.open(Request(value['url'] + '/api/v1/auth/me', headers=headers), timeout=15) as response:
        me = json.load(response)
    assert me['id'] == logged_in['id'] == 1 and me['jellyfinUsername'] == value['credentials']['username']
    print(json.dumps({'status': 200, 'user': {key: me[key] for key in ('id', 'jellyfinUsername', 'permissions')}}))
except HTTPError as error:
    print(json.dumps({'status': error.code}))
''', stdin=json.dumps({"url": "http://" + endpoint, "credentials": {"username": username, "password": password}})))
    if result["status"] >= 400:
        raise HTTPError("http://fixture", result["status"], "native sign-in refused", {}, None)
    return result["user"]


def ready(request, port, path, *, key=None):
    deadline = time.monotonic() + 180
    while time.monotonic() < deadline:
        try:
            return request(port, path, key=key)
        except HTTPError as error:
            require(error.code >= 500, f"readiness returned HTTP {error.code}")
        except OSError:
            pass
        time.sleep(1)
    raise AssertionError("native API readiness deadline exceeded")


def denied(call, statuses=(401, 403)):
    try:
        call()
    except HTTPError as error:
        require(error.code in statuses, f"unexpected refusal HTTP {error.code}")
        return
    raise AssertionError("native API accepted a forbidden operation")


def rejected(check, label):
    try:
        check()
    except AssertionError:
        return
    raise AssertionError(label + " mutation was not detected")


def one(items, field, value):
    found = [item for item in items if item[field] == value]
    require(len(found) == 1, f"missing or ambiguous native {field}: {value}")
    return found[0]


def fields(item):
    return {field["name"]: field.get("value") for field in item["fields"]}


def specifications(items):
    return sorted((item["name"], item["implementation"], item.get("negate", False),
                   item.get("required", False), json.dumps(
                       fields(item) if isinstance(item["fields"], list) else item["fields"], sort_keys=True))
                  for item in items)


def profile_expectations(configuration, upstream, formats, definitions, app, instance):
    class ConfigarrLoader(yaml.SafeLoader):
        pass

    ConfigarrLoader.add_constructor("!env", lambda loader, node: loader.construct_scalar(node))
    source = yaml.load(configuration, Loader=ConfigarrLoader)[app][instance]
    renames = {item["from"]: item["to"] for item in source.get("renameQualityProfiles", [])}
    overrides = {item["name"]: item for item in source["quality_profiles"]}
    profiles = {}
    for include in source["include"]:
        item = upstream[include["template"]]
        name = renames.get(item["name"], item["name"])
        override = overrides[name]
        qualities = override.get("qualities", [
            {"name": quality["name"], "qualities": quality.get("items", [])}
            for quality in item["items"] if quality["allowed"]
        ])
        configured = {leaf for quality in qualities for leaf in quality.get("qualities") or [quality["name"]]}
        profiles[name] = {
            "name": name,
            "upgradeAllowed": item["upgradeAllowed"],
            "cutoff": override["upgrade"].get("until_quality", item["cutoff"]),
            "minFormatScore": item["minFormatScore"],
            "cutoffFormatScore": item["cutoffFormatScore"],
            "minUpgradeFormatScore": override["upgrade"]["min_format_score"],
            "items": [
                {"name": quality["name"], "allowed": quality.get("enabled", True), "items": quality.get("qualities", [])}
                for quality in qualities
            ] + [
                {"name": quality["quality"]["name"], "allowed": False, "items": []}
                for quality in definitions if quality["quality"]["name"] not in configured
            ],
            "formatScores": {trash_id: formats[trash_id]["trash_scores"]["default"] for trash_id in item["formatItems"].values()},
            **({"language": item["language"]} if "language" in item else {}),
        }
    for group in source["custom_formats"]:
        for assignment in group["assign_scores_to"]:
            for trash_id in group["trash_ids"]:
                score = (formats[trash_id]["trash_scores"]["default"]
                         if assignment.get("use_default_score") else assignment["score"])
                profiles[assignment["name"]]["formatScores"][trash_id] = score
    return profiles


def verify_profile(api, desired, formats):
    profile = one(api("/qualityprofile"), "name", desired["name"])
    for key in ("upgradeAllowed", "minFormatScore", "cutoffFormatScore", "minUpgradeFormatScore"):
        require(profile[key] == desired[key], "native quality profile differs: " + key)
    if "language" in desired:
        require(profile["language"]["name"] == desired["language"], "native profile language differs")
    cutoffs = [item for item in profile["items"] if item.get("id", item.get("quality", {}).get("id")) == profile["cutoff"]]
    require(len(cutoffs) == 1, "native quality cutoff identity is missing or ambiguous")
    cutoff = cutoffs[0]
    require((cutoff.get("name") or cutoff.get("quality", {}).get("name")) == desired["cutoff"], "native quality cutoff differs")
    actual_qualities = {}
    for item in profile["items"]:
        name = item.get("name") or item.get("quality", {}).get("name")
        actual_qualities[name] = (item["allowed"], sorted(child["quality"]["name"] for child in item.get("items", [])))
    expected_qualities = {item["name"]: (item["allowed"], sorted(item.get("items", []))) for item in desired["items"]}
    if actual_qualities != expected_qualities:
        differences = {
            name: {"actual": actual_qualities.get(name), "expected": expected_qualities.get(name)}
            for name in sorted(actual_qualities.keys() | expected_qualities.keys())
            if actual_qualities.get(name) != expected_qualities.get(name)
        }
        detail = {"profile": desired["name"], "qualities": differences}
        prefix = "native allowed qualities/group membership differ: "
        diagnostic = prefix + json.dumps(detail, ensure_ascii=True, sort_keys=True)
        if len(diagnostic) > 4000:
            first = next(iter(differences))
            detail["qualities"] = {first: differences[first]}
            detail["omittedQualityCount"] = len(differences) - 1
            diagnostic = prefix + json.dumps(detail, ensure_ascii=True, sort_keys=True)
        raise AssertionError(diagnostic)
    actual_formats = api("/customformat")
    scores = {item["format"]: item["score"] for item in profile["formatItems"]}
    identities = {}
    for trash_id, expected in formats.items():
        name = expected["name"]
        # Formats shared by several profiles still have one native identity;
        # formats owned only by another profile must retain score zero here.
        if not any(item["name"] == name for item in actual_formats):
            require(trash_id not in desired["formatScores"], "native custom format is missing: " + name)
            continue
        actual = one(actual_formats, "name", name)
        require(actual["includeCustomFormatWhenRenaming"] == expected["includeCustomFormatWhenRenaming"], "native custom format rename behavior differs")
        require(specifications(actual["specifications"]) == specifications(expected["specifications"]), "native custom format identity/specifications differ: " + name)
        require(scores.get(actual["id"]) == desired["formatScores"].get(trash_id, 0), "native custom format score differs: " + desired["name"] + " / " + name)
        identities[trash_id] = actual["id"]
    return profile["id"], identities


def verify_quality_menu(api, app):
    profiles = api("/qualityprofile")
    uhd = app == "sonarr-4k"
    menu = {
        "preferred": one(profiles, "name", "UHD Preferred" if uhd else "HD Preferred"),
        "web": one(profiles, "name", "WEB-2160p" if uhd else "WEB 1080p" if app == "radarr" else "WEB-1080p"),
        "remux": one(profiles, "name", "Remux + WEB 2160p" if uhd else "Remux + WEB 1080p"),
    }
    remux = "Remux-1080p" if app == "radarr" else "Bluray-1080p Remux"
    cases = [
        ("1080p.WEB-DL.DDP5.1.H.264", "WEBDL-1080p", {"preferred", "web", "remux"}),
        ("1080p.WEBRip.DDP5.1.x264", "WEBRip-1080p", {"preferred", "web", "remux"}),
        ("1080p.BluRay.DTS.x264", "Bluray-1080p", {"preferred"}),
        ("1080p.HDTV.x264", "HDTV-1080p", {"preferred"}),
        ("720p.BluRay.DTS.x264", "Bluray-720p", {"preferred"}),
        ("720p.WEB-DL.AAC2.0.H.264", "WEBDL-720p", {"preferred"}),
        ("720p.WEBRip.AAC2.0.x264", "WEBRip-720p", {"preferred"}),
        ("720p.HDTV.x264", "HDTV-720p", {"preferred"}),
        ("480p.DVDRip.x264", "DVD", {"preferred"}),
        ("480p.WEB-DL.AAC2.0.H.264", "WEBDL-480p", {"preferred"}),
        ("480p.WEBRip.AAC2.0.x264", "WEBRip-480p", {"preferred"}),
        ("480p.SDTV.x264", "SDTV", {"preferred"}),
        ("1080p.BluRay.REMUX.AVC.DTS-HD.MA.5.1", remux, {"remux"}),
        ("2160p.WEB-DL.DDP5.1.H.265", "WEBDL-2160p", set()),
        ("2160p.WEBRip.DDP5.1.x265", "WEBRip-2160p", set()),
        ("2160p.BluRay.DTS.x265", "Bluray-2160p", set()),
        ("2160p.BluRay.REMUX.HEVC.DTS-HD.MA.5.1",
         "Remux-2160p" if app == "radarr" else "Bluray-2160p Remux", set()),
        ("2160p.HDTV.H.265", "HDTV-2160p", set()),
    ]
    if uhd:
        roles = {
            "WEBDL-2160p": {"preferred", "web", "remux"},
            "WEBRip-2160p": {"preferred", "web", "remux"},
            "Bluray-2160p": {"preferred"},
            "Bluray-2160p Remux": {"remux"},
        }
        cases = [(suffix, quality, roles.get(quality, set())) for suffix, quality, _ in cases]
    for role, profile in menu.items():
        allowed = {leaf["quality"]["name"]
                   for item in profile["items"] if item["allowed"]
                   for leaf in (item.get("items") or [item])}
        expected = {quality for _, quality, wanted in cases if role in wanted}
        require(allowed == expected, app + " native allowed-quality set differs: " + role)
    preferred = menu["preferred"]
    positions = {leaf["quality"]["name"]: rank
                 for rank, item in enumerate(preferred["items"])
                 for leaf in (item.get("items") or [item])}
    bands = (
        {"SDTV"},
        {"DVD", "WEBDL-480p", "WEBRip-480p"},
        {"Bluray-720p", "WEBDL-720p", "WEBRip-720p", "HDTV-720p"},
        {"Bluray-1080p", "WEBDL-1080p", "WEBRip-1080p", "HDTV-1080p"},
    )
    if uhd:
        bands = ({"WEBRip-2160p", "WEBDL-2160p"}, {"Bluray-2160p"})
        require(positions["WEBRip-2160p"] == positions["WEBDL-2160p"], "UHD Preferred split the WEB group")
    for lower, higher in zip(bands, bands[1:]):
        require(max(positions[name] for name in lower) < min(positions[name] for name in higher),
                app + " native preferred-quality priority bands differ")
    cutoff = next(item for item in preferred["items"]
                  if item.get("id", item.get("quality", {}).get("id")) == preferred["cutoff"])
    cutoff_members = {leaf["quality"]["name"] for leaf in (cutoff.get("items") or [cutoff])}
    require(preferred["upgradeAllowed"] and cutoff_members <= bands[-1] and cutoff["allowed"],
            app + " native preferred upgrade target is not in the highest enabled band")
    for suffix, quality, wanted in cases:
        title = ("Fixture.Movie.2024." if app == "radarr" else "Fixture.Series.S01E01.") + suffix + "-Fixture"
        parsed = api("/parse?" + urlencode({"title": title}))
        info = parsed["parsedMovieInfo" if app == "radarr" else "parsedEpisodeInfo"]
        require(info["quality"]["quality"]["name"] == quality, app + " native parser classified release unexpectedly")
        # This checks the persisted native quality gate, not a complete download
        # decision: /parse cannot evaluate a profile without a catalogue item.
        for role, profile in menu.items():
            items = [item for item in profile["items"]
                     if item.get("quality", {}).get("name") == quality or
                     any(child["quality"]["name"] == quality for child in item.get("items", []))]
            require(len(items) == 1, app + " native quality is missing or ambiguous: " + quality)
            require(items[0]["allowed"] == (role in wanted), app + " native quality gate differs: " + role + " / " + quality)


def verify_format_policy(api, app, profile_names):
    formats = api("/customformat")
    uhd = app == "sonarr-4k"
    unwanted = {name: one(formats, "name", name)["id"] for name in ("x265 (HD)", "AV1")}
    if app != "radarr":
        excluded = "HD Streaming Boost" if uhd else "UHD Streaming Boost"
        require(not any(item["name"] == excluded for item in formats), app + " includes " + excluded)
    profiles = api("/qualityprofile")
    for profile in profiles:
        if profile["name"] in profile_names:
            for name, format_id in unwanted.items():
                require(one(profile["formatItems"], "format", format_id)["score"] == -10000,
                        app + " native unwanted-codec penalty differs: " + profile["name"] + " / " + name)
            # Independent anchors catch per-profile assignment mistakes even
            # when the rendered configuration makes the same mistake.
            scores = {
                "WEB Tier 01": 1700,
                "AMZN": 0 if app == "radarr" else 75,
                "Remux Tier 01": (1950 if app == "radarr" else 1900) if profile["name"].startswith("Remux + WEB ") else 0,
                **({"UHD Streaming Boost": 75, "HDR": 500, "DV (w/o HDR fallback)": -10000} if uhd else {}),
                **({"HD Streaming Boost": 75} if app == "sonarr" else {}),
                **({"HD Bluray Tier 01": 1800 if profile["name"] == "HD Preferred" else 0} if app == "radarr" else {}),
            }
            for name, score in scores.items():
                format_id = one(formats, "name", name)["id"]
                require(one(profile["formatItems"], "format", format_id)["score"] == score,
                        app + " native per-profile tier assignment differs: " + profile["name"] + " / " + name)
    for suffix, matches in (
        ("1080p.BluRay.DTS.x264", set()),
        ("1080p.BluRay.DTS.x265", {"x265 (HD)"}),
        ("1080p.BluRay.DTS.AV1", {"AV1"}),
        ("2160p.BluRay.DTS.x265", set()),
        ("480p.WEB-DL.AAC2.0.H.264", set()),
        ("480p.WEB-DL.AAC2.0.x265", {"x265 (HD)"}),
        ("480p.WEB-DL.AAC2.0.AV1", {"AV1"}),
    ):
        title = ("Fixture.Movie.2024." if app == "radarr" else "Fixture.Series.S01E01.") + suffix + "-Fixture"
        parsed = api("/parse?" + urlencode({"title": title}))
        actual = {item["name"]: item["id"] for item in parsed["customFormats"] if item["name"] in unwanted}
        require(actual == {name: unwanted[name] for name in matches},
                app + " native custom-format matching failed a codec counterfactual")
        if not uhd and suffix.startswith("480p."):
            preferred = one(profiles, "name", "HD Preferred")
            scores = {item["format"]: item["score"] for item in preferred["formatItems"]}
            # Compose native matched IDs with persisted profile scores, not
            # /parse.customFormatScore: it is not a catalogue-backed decision.
            effective = sum(scores.get(item["id"], 0) for item in parsed["customFormats"])
            require(preferred["minFormatScore"] == 0, app + " native preferred minimum score changed")
            require(effective < preferred["minFormatScore"] if matches else effective == 0,
                    app + " native SD matched-format/profile-score gate differs")


def daemon_identity(docker, container, marker, expected):
    # Read the daemon's /proc status, not the root docker-exec process identity.
    raw = docker("exec", container, "sh", "-ec", '''for p in /proc/[0-9]*; do
      [ -r "$p/cmdline" ] && [ -r "$p/status" ] || continue
      printf '\\nPROCESS\\n'; tr '\\000' ' ' < "$p/cmdline" || continue; printf '\\n'; cat "$p/status" || true
    done''')
    matches = []
    for block in ("\n" + raw).split("\nPROCESS\n"):
        lines = block.splitlines()
        if not lines or marker not in lines[0] or lines[0].startswith("sh -ec"):
            continue
        status = dict(line.split(":", 1) for line in lines[1:] if ":" in line)
        name = status.get("Name", "").strip()
        # s6-notifyoncheck repeats the daemon's argv, and its readiness poller
        # can outlive the first successful API request. The kernel truncates
        # its Name to "s6-notifyonchec".
        if name.startswith("s6-"):
            continue
        if not marker.endswith(".py") and name != Path(marker).name:
            continue
        if "Uid" in status:
            matches.append((lines[0], tuple(map(int, status["Uid"].split())), tuple(map(int, status["Gid"].split())), set(map(int, status["Groups"].split()))))
    require(len(matches) == 1, f"cannot uniquely identify actual {marker} daemon: {[match[0] for match in matches]}")
    _, uid, gid, groups = matches[0]
    require(set(uid) == {expected[0]} and set(gid) == {expected[1]}, f"{marker} daemon UID/GID differs: {uid}/{gid}")
    require(set(expected[2]) <= groups, f"{marker} daemon loses declared supplemental groups: actual={sorted(groups)}, required={expected[2]}")


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--docker-host", required=True, help="explicit local unix:// Docker socket")
    parser.add_argument("--platform", default="linux/amd64", choices=("linux/amd64", "linux/arm64"))
    parser.add_argument("--fixture", required=True, type=Path, help="Nix-rendered Jellyfin administrator and Seerr phase fixture")
    parser.add_argument("--seerr-baseline", required=True, type=Path, help="frozen 90920 source tree supplied by Nix")
    parser.add_argument("--scenario", choices=SCENARIOS, help="run one scenario on fresh state (default: all in sequence)")
    return parser.parse_args(argv)


def main():
    from media_request import request_media, start_catalog

    args = parse_args()
    selected = set(SCENARIOS) if args.scenario is None else {args.scenario}
    # Playback must still work on the same fixture after credential
    # replacement, the historical restore and return to the current Seerr.
    if args.scenario == "playback":
        selected.add("recovery")
    require(args.docker_host.startswith("unix:///") and Path(args.docker_host[7:]).is_socket(), "only an existing explicit local Unix Docker socket is allowed")
    require(not os.environ.get("PYTHONOPTIMIZE"), "acceptance cannot run with Python optimization")
    for executable in ("docker", "openssl"):
        require(shutil.which(executable), executable + " is required")
    docker_env = {key: value for key, value in os.environ.items() if key not in ("DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH")}
    docker_prefix = ("docker", "--host", args.docker_host)
    docker = lambda *items, **kwargs: command(*docker_prefix, *items, env=docker_env, **kwargs)
    versions = json.loads(docker("version", "--format", "{{json .}}"))
    api = min(tuple(map(int, versions[side]["ApiVersion"].split("."))) for side in ("Client", "Server"))
    require(api >= (1, 45), "Docker API 1.45+ is required for Linux volume subpaths")
    fixture = json.loads(args.fixture.read_text())

    def manifest(group, name):
        return yaml.safe_load((Path(fixture["manifests"]) / group / name).read_text())

    def pod(group, name):
        return manifest(group, name)["spec"]["template"]["spec"]

    cm = fixture["configuration"]
    policy = json.loads(cm["seerr.json"])
    configarr_pod = pod("media-configuration", "Job-media-configarr.yaml")
    configarr = one(configarr_pod["containers"], "name", "configarr")
    periodic_configarr_pod = manifest("media-configuration", "CronJob-media-configarr.yaml")["spec"]["jobTemplate"]["spec"]["template"]["spec"]
    periodic_configarr = one(periodic_configarr_pod["containers"], "name", "configarr")
    seerr_phases = fixture["seerrPhases"]
    initial_job = seerr_phases["initial"]["spec"]
    initial_pod = initial_job["template"]["spec"]
    initial_configure = one(initial_pod["containers"], "name", "configure")
    seerr_job = seerr_phases["ready"]["spec"]
    seerr_pod = seerr_job["template"]["spec"]
    configure = one(seerr_pod["containers"], "name", "configure")
    periodic_job = manifest("media-configuration", "CronJob-media-config-seerr.yaml")["spec"]["jobTemplate"]["spec"]
    periodic_pod = periodic_job["template"]["spec"]
    periodic_configure = one(periodic_pod["containers"], "name", "configure")
    arrs = {
        "radarr": policy["arr"]["radarr"]["standard"],
        "sonarr": policy["arr"]["sonarr"]["standard"],
        "sonarr-4k": policy["arr"]["sonarr"]["4k"],
    }
    require(arrs["sonarr-4k"]["root"] == "/data/library/tv-4k" and arrs["sonarr-4k"]["category"] == "tv-4k",
            "4K Sonarr does not have its own root and download category")
    acquisition = {app: app.removesuffix("-4k") for app in (*arrs, "prowlarr", "sabnzbd")}
    pods = {app: pod(app, f"Deployment-{app}.yaml") for app in acquisition}
    pods["jellyfin"] = fixture["jellyfinPod"]
    pods["seerr"] = pod("seerr", "StatefulSet-seerr.yaml")
    apps = {app: one(value["containers"], "name", "jellyfin" if app == "jellyfin" else "main") for app, value in pods.items()}
    provisioner = one(pods["jellyfin"]["initContainers"], "name", "provision")
    jellarr_pod = fixture["jellarrPod"]
    jellarr_bootstrap = one(jellarr_pod["initContainers"], "name", "bootstrap")
    jellarr = one(jellarr_pod["containers"], "name", "jellarr")
    required = [apps[app] for app in apps if app != "seerr" or selected != {"configuration"}]
    required.extend((configarr, periodic_configarr, configure, provisioner, jellarr_bootstrap))
    if selected.intersection(("configuration", "authentication")):
        exporters = {}
        for app in acquisition if "configuration" in selected else ("radarr", "sabnzbd"):
            template = manifest("media-acquisition", f"Deployment-exportarr-{app}.yaml")["spec"]["template"]
            exporter, = template["spec"]["containers"]
            require(exporter["name"] == "exportarr" and exporter["args"] == [acquisition[app]] and not exporter.get("command"),
                    f"{app} exporter must use its native entrypoint")
            exporters[app] = template, exporter
            required.append(exporter)
    if selected != {"configuration"}:
        required.extend((initial_configure, periodic_configure, jellarr))
    if "recovery" in selected:
        baseline_root = args.seerr_baseline
        old_seerr = one(yaml.safe_load((baseline_root / "generated/manifests/prod-home/seerr/StatefulSet-seerr.yaml").read_text())["spec"]["template"]["spec"]["containers"], "name", "main")
        old_helper = (baseline_root / "modules/den/aspects/kubernetes/services/seerr.mjs").read_text()
        require("@sha256:" in old_seerr["image"] and old_seerr["image"] != apps["seerr"]["image"],
                "Seerr upgrade requires a distinct immutable historical image")
        required.append(old_seerr)
    identities = {}
    for app, container in apps.items():
        declared = {item["name"]: item["value"] for item in container.get("env", []) if "value" in item}
        security = {**pods[app].get("securityContext", {}), **container.get("securityContext", {})}
        identities[app] = (int(security.get("runAsUser", declared.get("PUID", 0))), int(security.get("runAsGroup", declared.get("PGID", 0))), security.get("supplementalGroups", []))
    media_gid, = identities["radarr"][2]
    for app in ("sonarr", "sonarr-4k"):
        require(identities[app][2] == [media_gid], "shared media group declarations differ")
    policy_source = json.loads((ROOT / "assets/media-policy/source.json").read_text())
    required_formats = json.loads((ROOT / "assets/media-policy/required-formats.json").read_text())
    cache_root = one(configarr["env"], "name", "CUSTOM_REPO_ROOT")["value"]
    # Immutable parent of the compatible template pin; that commit changes only
    # a CI action, so both revisions retain the native legacy includes layout.
    # https://github.com/recyclarr/config-templates/commit/4ae377bb704fc7fd69a544ad04e91357e0b09f62
    previous_template_revision = "86bed2fded1acbe364e165c1d7d60be0d5473e63"
    previous_cache_root = cache_root.replace(policy_source["templateRevision"], previous_template_revision)
    libraries = json.loads(fixture["jellarrData"]["config.yml"])["library"]["virtualFolders"]
    shows_4k = one(libraries, "name", "Shows 4K")
    require(shows_4k["collectionType"] == "tvshows" and
            [item["path"] for item in shows_4k["libraryOptions"]["pathInfos"]] == ["/media/tv-4k"],
            "4K Shows does not have its own Jellyfin TV library")
    # Match the api-key generator: Exportarr validates the native Arr key format.
    keys = {app: secrets.token_hex(16) for app in ("radarr", "sonarr", "prowlarr", "seerr")}
    sab_init = one(pods["sabnzbd"]["initContainers"], "name", "config")
    runtime = {app.upper() + "_API_KEY": value for app, value in keys.items()}
    keys["sonarr-4k"] = keys["sonarr"]
    seerr_keys = ("SEERR_API_KEY", "RADARR_API_KEY", "SONARR_API_KEY")
    runtime["SABNZBD_API_KEY"] = secrets.token_hex(16)
    # Each admin app sits behind its Gateway route; its own login is off.
    gateway_hosts = {}
    for app in acquisition:
        route = manifest("identity-gateway", f"HTTPRoute-{app}.yaml")["spec"]
        backend, = route["rules"][0]["backendRefs"]
        require((backend["namespace"], backend["name"]) == ("media", app), f"{app} route does not reach the {app} Service")
        require(manifest("identity-gateway", f"SecurityPolicy-{app}-admin.yaml")["spec"]["targetRefs"][0]["name"] == app,
                f"{app} route has no Kanidm sign-in policy")
        gateway_hosts[app] = route["hostnames"][0]
    for item in sab_init["env"]:
        runtime.setdefault(item["valueFrom"]["secretKeyRef"]["key"], "synthetic-provider-credential")
    prepared = prefetch_images(docker_prefix, docker_env, (c["image"] for c in required), args.platform,
                               platform_inspect=api >= (1, 49))
    network = "homelab-media-live-" + secrets.token_hex(6)
    volume = network + "-fixture"
    source_network = network + "-sources"
    owned_containers = []
    network_created = source_network_created = volume_created = False
    with tempfile.TemporaryDirectory(prefix=network + "-", dir=Path.home()) as directory, ExitStack() as stack:
        root = Path(directory)
        try:
            network_created = True
            docker("network", "create", "--internal", network)
            source_network_created = True
            docker("network", "create", source_network)
            require(json.loads(docker("network", "inspect", network))[0]["Internal"], "application network is not internal")
            volume_created = True
            docker("volume", "create", volume)
            def security_options(pod_spec, container):
                security = {**pod_spec.get("securityContext", {}), **container.get("securityContext", {})}
                options = []
                if "runAsUser" in security:
                    options += ["--user", str(security["runAsUser"]) + (":" + str(security["runAsGroup"]) if "runAsGroup" in security else "")]
                for group in security.get("supplementalGroups", []):
                    options += ["--group-add", str(group)]
                if security.get("allowPrivilegeEscalation") is False:
                    options += ["--security-opt", "no-new-privileges=true"]
                for action in ("drop", "add"):
                    for capability in security.get("capabilities", {}).get(action, []):
                        options += ["--cap-" + action, capability]
                if security.get("readOnlyRootFilesystem"):
                    options += ["--read-only"]
                return options


            def mount(subpath, target, readonly=False):
                # Kubernetes volumes do not copy image-directory contents or ownership.
                return ("--mount", f"type=volume,src={volume},dst={target},volume-subpath={subpath},volume-nocopy" + (",readonly" if readonly else ""))

            def run(name, image, *options, argv=(), environment=None, detached=False, failure=False,
                    timeout=900, diagnostic_secrets=None, stdin=None):
                require(image in prepared, "native image missing from prefetch inventory")
                container = network + "-" + name
                owned_containers.append(container)  # Register before run: timeouts must not orphan containers.
                parameters = [*docker_prefix, "run", "--pull=never", "--name", container,
                              "--platform", args.platform, "--network", network]
                # Detached helpers remain inspectable until their real exit
                # status is collected; all containers use owned cleanup below.
                if not detached:
                    parameters.append("--rm")
                if detached:
                    parameters.append("-d")
                parameters.extend(options)
                env = {**docker_env, **(environment or {})}
                for key in environment or {}:
                    parameters += ["-e", key]
                result = subprocess.run([*parameters, prepared[image], *argv], input=stdin, capture_output=True,
                                        text=True, timeout=timeout, env=env)
                require_container_exit(result, failure, name, diagnostic_secrets=diagnostic_secrets)
                return container if detached else result

            # The setup helper owns only this new Linux volume; application
            # daemons retain production entrypoints, IDs and supplemental groups.
            keeper = run("fixture", apps["sabnzbd"]["image"], "-v", volume + ":/fixture", "--entrypoint", "/lsiopy/bin/python", argv=("-c", "import time; time.sleep(86400)"), detached=True)
            exchange = api_transport(stack, [*docker_prefix, "exec", "-i", keeper, "/lsiopy/bin/python", "-u", "-c", HTTP_WORKER], docker_env)
            request = partial(request_from_container, exchange)
            page = partial(page_from_container, docker, keeper)

            def gateway_headers(app):
                # The HTTP shape of a request the Gateway forwards after Kanidm
                # sign-in: the route's public Host and an outside client in
                # X-Forwarded-For. Caller admission is proved separately by
                # media-ingress-runtime, not by this Docker network.
                return {"Host": gateway_hosts[app], "X-Forwarded-For": "203.0.113.7", "X-Forwarded-Proto": "https"}
            setup = {
                "identities": identities, "media_gid": media_gid,
                "directories": [desired["root"].removeprefix("/data/") for desired in arrs.values()]
            }
            docker("exec", keeper, "/lsiopy/bin/python", "-c", '''import json, os, sys
from pathlib import Path
s = json.loads(sys.argv[1]); root = Path('/fixture')
for app, (uid, gid, groups) in s['identities'].items():
    p = root / app; p.mkdir(); os.chown(p, uid, gid); p.chmod(0o750 if app == 'jellyfin' else 0o700)
data = root / 'data'; data.mkdir(); os.chown(data, 0, s['media_gid']); data.chmod(0o2770)
for name in s['directories'] + ['library/movies-ui', 'downloads/usenet/incomplete', 'downloads/usenet/complete']:
    path = data / name; path.mkdir(parents=True, exist_ok=True)
    for p in [path, *path.parents]:
        if p == root: break
        os.chown(p, 0, s['media_gid']); p.chmod(0o2770)
private = data / 'private'; private.mkdir(); os.chown(private, 0, 999); private.chmod(0o700)
for name in ['config', 'seerr-inputs', 'secrets', 'kube', 'jellarr-inputs', 'seerr-owner-change-inputs']:
    p = root / name; p.mkdir(); os.chown(p, 1000, 1000); p.chmod(0o755)
coordination = root / 'coordination'; coordination.mkdir(); os.chown(coordination, 1000, 1000); coordination.chmod(0o700)
inputs = root / 'jellyfin-inputs'; inputs.mkdir(); os.chown(inputs, 751, 751); inputs.chmod(0o700)
for name in ['seerr-drift-inputs', 'seerr-failure-secrets']:
    p = root / name; p.mkdir(); os.chown(p, 1000, 1000); p.chmod(0o755)
''', json.dumps(setup))

            def copy_text(subpath, content):
                source = root / "payload"
                source.write_text(content)
                source.chmod(0o644)
                docker("cp", str(source), keeper + ":/fixture/" + subpath)

            copy_text("config/config.yml", cm["config.yml"])
            copy_text("config/invalid.yml", "radarr: [broken\n")
            copy_text("config/previous-pin.yml", cm["config.yml"].replace(
                policy_source["templateRevision"], previous_template_revision))
            catalog_options = start_catalog(root, command, copy_text, run, mount, apps["sabnzbd"]["image"])
            ports, containers = {}, {}

            def start(app, port, restart=False, image=None, state=None):
                hostname = policy["jellyfin"]["ip"] if app == "jellyfin" else app + ".media.svc"
                options = [*mount(state or app, "/app/config" if app == "seerr" else "/config"), "--network-alias", hostname]
                if app in catalog_options:
                    options += catalog_options[app]
                if app in arrs or app == "sabnzbd":
                    options += mount("data", "/data")
                if app == "jellyfin":
                    options += mount("data/library", "/media", True)
                    options += ["--tmpfs", "/cache:mode=0777,size=4g"]
                for hook in apps[app].get("volumeMounts", []):
                    if not hook["mountPath"].startswith("/custom-cont-init.d/"):
                        continue
                    source = one(pods[app]["volumes"], "name", hook["name"])["configMap"]
                    content = manifest(app, "ConfigMap-" + source["name"] + ".yaml")["data"][hook["subPath"]]
                    subpath = "hooks/" + app + "/" + hook["subPath"]
                    docker("exec", keeper, "/lsiopy/bin/python", "-c",
                           "from pathlib import Path; import sys; Path('/fixture', sys.argv[1]).parent.mkdir(parents=True, exist_ok=True)", subpath)
                    copy_text(subpath, content)
                    docker("exec", keeper, "/lsiopy/bin/python", "-c",
                           "import os, sys; p='/fixture/'+sys.argv[1]; os.chown(p,0,0); os.chmod(p,int(sys.argv[2]))",
                           subpath, str(source.get("defaultMode", 420)))
                    options += mount(subpath, hook["mountPath"], hook.get("readOnly", False))
                options += security_options(pods[app], apps[app])
                environment = {item["name"]: item.get("value", runtime.get(item.get("valueFrom", {}).get("secretKeyRef", {}).get("key"))) for item in apps[app].get("env", [])}
                require(all(value is not None for value in environment.values()), "unresolved synthetic container environment")
                containers[app] = run(app + ("-rotated" if restart else ""), image or apps[app]["image"], *options, environment=environment, detached=True)
                ports[app] = f"{hostname}:{port}"

            def api(app, path, method="GET", body=None, key=None):
                return request(ports[app], f"/api/v{1 if app == 'prowlarr' else 3}" + path, key=keys[app] if key is None else key, method=method, body=body)

            for app, port in (("radarr", 7878), ("sonarr", 8989), ("sonarr-4k", 8989), ("prowlarr", 9696)):
                start(app, port)
                ready(request, ports[app], f"/api/v{1 if app == 'prowlarr' else 3}/system/status", key=keys[app])
                denied(lambda app=app: api(app, "/system/status", key=keys["radarr" if app.startswith("sonarr") else "sonarr"]))
                # Browser sign-in is the Gateway's alone. A request shaped like
                # one the Gateway forwards gets the app shell, not /login, and
                # the browser receives the API key; the API itself still
                # refuses a request without a key.
                version = 1 if app == "prowlarr" else 3
                require(api(app, "/system/status")["authentication"] == "external", f"{app} does not use External authentication")
                shell = page(ports[app], "/", gateway_headers(app))
                require(shell["status"] == 200 and not shell["location"] and b"<html" in shell["body"].lower(),
                        f"{app} web UI asked for its own login (HTTP {shell['status']} -> {shell['location']})")
                initialize = page(ports[app], "/initialize.json", gateway_headers(app))
                require(initialize["status"] == 200 and json.loads(initialize["body"])["apiKey"] == keys[app],
                        f"{app} web UI did not start without a login")
                require(page(ports[app], f"/api/v{version}/system/status", gateway_headers(app))["status"] == 401,
                        f"{app} API answered without a key")
            unmanaged_application = api("prowlarr", "/applications", "POST", {
                "name": "UI-owned Radarr", "implementation": "Radarr", "configContract": "RadarrSettings", "syncLevel": "addOnly", "tags": [],
                "fields": [{"name": "prowlarrUrl", "value": "http://prowlarr.media.svc:9696"}, {"name": "baseUrl", "value": policy["arr"]["radarr"]["standard"]["url"]}, {"name": "apiKey", "value": keys["radarr"]}],
            })
            unmanaged_profiles, unmanaged_formats = {}, {}
            for app in arrs:
                call = lambda path, method="GET", body=None, app=app: api(app, path, method, body)
                # Native root admission probes daemon access to the real Linux volume.
                denied(lambda: call("/rootfolder", "POST", {"path": "/data/private"}), statuses=(400,))
                try:
                    call("/rootfolder", "POST", {"path": arrs[app]["root"]})
                except HTTPError as error:
                    daemon_identity(docker, containers[app], "Radarr" if app == "radarr" else "Sonarr", identities[app])
                    raise AssertionError(f"{app} daemon cannot admit declared Linux media root: HTTP {error.code}") from None
                daemon_identity(docker, containers[app], "Radarr" if app == "radarr" else "Sonarr", identities[app])
                ui_profile = deepcopy(call("/qualityprofile")[0]); ui_profile.pop("id"); ui_profile["name"] = "UI-owned profile"
                unmanaged_profiles[app] = call("/qualityprofile", "POST", ui_profile)
                unmanaged_formats[app] = call("/customformat", "POST", {
                    "name": "UI-owned custom format", "includeCustomFormatWhenRenaming": False,
                    "specifications": [{
                        "name": "UI-owned match", "implementation": "ReleaseTitleSpecification",
                        "negate": False, "required": False,
                        "fields": [{"name": "value", "value": "NEVERMATCHUI"}],
                    }],
                })
            api("radarr", "/rootfolder", "POST", {"path": "/data/library/movies-ui"})

            def initialize_sab(name):
                environment = {item["name"]: runtime[item["valueFrom"]["secretKeyRef"]["key"]] for item in sab_init["env"]}
                run(name, apps["sabnzbd"]["image"], *security_options(pods["sabnzbd"], sab_init), *mount("sabnzbd", "/config"), *mount("data", "/data"), "--entrypoint", sab_init["command"][0], argv=tuple(sab_init["command"][1:]), environment=environment)

            initialize_sab("sab-init")
            start("sabnzbd", 8080)
            sab_query = "/api?" + urlencode({"mode": "get_config", "output": "json", "apikey": runtime["SABNZBD_API_KEY"]})
            ready(request, ports["sabnzbd"], "/api?" + urlencode({"mode": "version", "output": "json", "apikey": runtime["SABNZBD_API_KEY"]}))
            daemon_identity(docker, containers["sabnzbd"], "SABnzbd.py", identities["sabnzbd"])
            require(docker("exec", containers["sabnzbd"], "stat", "-c", "%a", "/config", "/config/sabnzbd.ini").splitlines()
                    == ["700", "600"], "SAB settings must stay private to the downloader")
            sab_config = request(ports["sabnzbd"], sab_query)["config"]
            if selected.intersection(("configuration", "authentication")):
                def start_exporter(app, *, wrong_key=False, rotated=False):
                    template, exporter = exporters[app]
                    labels = template["metadata"]["labels"]
                    name = labels["app.kubernetes.io/name"]
                    require(name == "exportarr-" + app, f"{app} exporter identity differs")
                    if wrong_key:
                        name += "-wrong-key"
                    if rotated:
                        name += "-rotated"
                    host = name + ".media.svc"
                    key = acquisition[app].upper() + "_API_KEY"
                    ref = one(exporter["env"], "name", "API_KEY")["valueFrom"]["secretKeyRef"]
                    require(ref == {"name": "media-runtime", "key": key}, f"{app} exporter credential differs")
                    environment = {item["name"]: item["value"] for item in exporter["env"] if item["name"] != "API_KEY"}
                    require(environment["URL"] == "http://" + ports[app], f"{app} exporter target differs")
                    environment["API_KEY"] = keys["sonarr"] if wrong_key else runtime[key]
                    run(name, exporter["image"], *security_options(template["spec"], exporter),
                        *(f"--label={k}={v}" for k, v in labels.items()), "--network-alias", host, "--log-driver=none",
                        argv=exporter["args"], detached=True, environment=environment)
                    return host + ":9707"

                endpoints = {app: start_exporter(app) for app in exporters}

                def scrape(endpoint):
                    metrics = ready(partial(request, binary=True), endpoint, "/metrics").decode()
                    require(not any(value in metrics for value in runtime.values()), "acquisition scrape exposed credentials")
                    return metrics.splitlines()

                def gauge(samples, app, metric, expected):
                    # The instance is selected by endpoint, not by URL or label order.
                    name = f"{acquisition[app]}_{metric}"
                    values = [float(line.split()[-1]) for line in samples if line.startswith(name + "{")]
                    require(values == [expected], f"{app}: {name} missing, ambiguous or incorrect")

            if "configuration" in selected:
                # Exercise each native entrypoint before Configarr adds a download client.
                bad_key = start_exporter("radarr", wrong_key=True)
                failed = scrape(bad_key)
                gauge(failed, "radarr", "system_status", 0)
                gauge(failed, "radarr", "queue_collector_error", 1)
                require(not any(line.startswith("radarr_queue_total{") for line in failed),
                        "failed queue scrape reported an empty queue")
                for app in (*arrs, "prowlarr"):
                    samples = scrape(endpoints[app])
                    gauge(samples, app, "system_status", 1)
                    require_health(acquisition[app], samples, api(app, "/health"))
                    if app in arrs:
                        gauge(samples, app, "queue_total", 0)

                def sab_action(mode):
                    request(ports["sabnzbd"], "/api?" + urlencode({"mode": mode, "output": "json", "apikey": runtime["SABNZBD_API_KEY"]}))

                sab = endpoints["sabnzbd"]
                samples = scrape(sab)
                gauge(samples, "sabnzbd", "queue_length", 0)
                gauge(samples, "sabnzbd", "paused", 0)
                sab_action("pause")
                try:
                    gauge(scrape(sab), "sabnzbd", "paused", 1)
                finally:
                    sab_action("resume")
                gauge(scrape(sab), "sabnzbd", "paused", 0)
            require(sab_config["misc"]["download_dir"] == "/data/downloads/usenet/incomplete" and sab_config["misc"]["complete_dir"] == "/data/downloads/usenet/complete", "SAB native data paths differ")
            completed_downloads = {}
            for app in arrs:
                category = arrs[app]["category"]
                actual_dir = one(sab_config["categories"], "name", category)["dir"]
                require(actual_dir == category, f"SAB category {category!r}: native directory {actual_dir!r}, expected {category!r}")
                # Exercise SAB's real directory/post-processing code as its daemon user.
                downloaded = docker("exec", containers["sabnzbd"], "/command/s6-setuidgid", "abc", "/lsiopy/bin/python", "-c", '''
import subprocess, sys, tempfile
from pathlib import Path
sys.path.insert(0, '/app/sabnzbd')
import sabnzbd.cfg
from sabnzbd.filesystem import create_all_dirs, set_permissions
sabnzbd.cfg.permissions.set(sys.argv[1])
release = Path(sys.argv[2]) / sys.argv[3] / 'shared-permission-fixture'
assert create_all_dirs(str(release), apply_permissions=True)
# Include a directory entry without setgid, not just a file with a nested path.
with tempfile.TemporaryDirectory() as tmp:
    folder = Path(tmp) / 'Season 1'
    folder.mkdir()
    folder.chmod(0o770)
    (folder / 'fixture.mkv').write_bytes(b'shared download payload')
    subprocess.run(['7zz', 'a', 'show.7z', folder.name], cwd=tmp, check=True, stdout=subprocess.DEVNULL)
    subprocess.run(['7zz', 'x', '-o' + str(release), 'show.7z'], cwd=tmp, check=True, stdout=subprocess.DEVNULL)
video = release / folder.name / 'fixture.mkv'
set_permissions(str(release))
assert release.stat().st_gid == video.parent.stat().st_gid == video.stat().st_gid == int(sys.argv[4]), 'download lost the shared media group'
assert release.stat().st_mode & 0o2000, 'download directory lost setgid'
assert video.stat().st_mode & 0o7117 == 0, 'download permits world access or execution'
print(video)
''', str(sab_config["misc"]["permissions"]), sab_config["misc"]["complete_dir"], category, str(media_gid))
                completed_downloads[app] = downloaded
                require(docker("exec", containers[app], "/command/s6-setuidgid", "abc", "/bin/cat", downloaded) == "shared download payload",
                        f"{app} cannot read SAB's completed download")
            denied(lambda: request(ports["sabnzbd"], "/api?" + urlencode({"mode": "get_config", "output": "json", "apikey": keys["radarr"]})), statuses=(403,))
            # SABnzbd's web login is off; the Gateway's Kanidm sign-in is the only one.
            require(sab_config["misc"]["username"] == "" and sab_config["misc"]["password"] == "", "SAB still has a web login")
            require(int(sab_config["misc"]["inet_exposure"]) == 4, "SAB does not give Gateway clients its full web interface")
            sab_home = page(ports["sabnzbd"], "/", gateway_headers("sabnzbd"))
            require("/login" not in (sab_home["location"] or ""), f"SAB web UI asked for its own login (HTTP {sab_home['status']})")
            for headers in (gateway_headers("sabnzbd"), {}):
                # Through the Gateway's Host and the internal Service name alike.
                sab_main = page(ports["sabnzbd"], "/?skip_wizard=1", headers)
                require(sab_main["status"] == 200 and b"<html" in sab_main["body"].lower(), f"SAB web UI did not open without a login (HTTP {sab_main['status']})")
            require(page(ports["sabnzbd"], "/?skip_wizard=1", {"Host": "rebind.example.test"})["status"] == 403, "SAB accepted an unlisted Host without a login")
            require(page(ports["sabnzbd"], "/api?" + urlencode({"mode": "queue", "output": "json"}), gateway_headers("sabnzbd"))["status"] == 403, "SAB API answered without a key")

            def lock_held(name="seerr"):
                return docker("exec", keeper, "/lsiopy/bin/python", "-c", '''import fcntl, sys
with open('/fixture/coordination/' + sys.argv[1] + '.lock', 'r') as lock:
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print('held')
    else:
        print('free')
''', name) == "held"
            # /proc/locks filters PID namespaces. This read-only fixture observer
            # uses daemon-host PIDs; neither producer entry point is changed.
            lock_observer = run(
                "lock-observer", configure["image"], "--pid", "host",
                "--user", "1000:1000", "--cap-drop", "ALL",
                "--security-opt", "no-new-privileges=true", "--read-only",
                *mount("coordination", "/coordination", True),
                argv=("node", "-e", "setInterval(() => {}, 1000)"), detached=True,
            )
            sequence = 0
            def reconcile_configarr(failure=False, overrides=None, periodic=False, detached=False, fetch=True):
                nonlocal sequence
                sequence += 1
                source_pod = periodic_configarr_pod if periodic else configarr_pod
                source = periodic_configarr if periodic else configarr
                environment = {item["name"]: item.get("value", runtime.get(item.get("valueFrom", {}).get("secretKeyRef", {}).get("key"))) for item in source["env"]}
                environment.update(overrides or {})
                return run("configarr-" + str(sequence), source["image"], *security_options(source_pod, source),
                           *mount("config", "/app/config", True), *mount("coordination", "/coordination"),
                           *(("--network", source_network) if fetch else ()),
                           "--entrypoint", source["command"][0], argv=tuple(source["command"][1:]),
                           environment=environment, failure=failure, detached=detached,
                           diagnostic_secrets=(*runtime.values(), *(overrides or {}).values()))

            def verify_arr(app):
                desired = arrs[app]
                call = lambda path: api(app, path)
                require([item["path"] for item in call("/rootfolder")] == [desired["root"]], "native managed root folders differ")
                require({item["name"] for item in call("/customformat")} ==
                        {item["name"] for item in expected_formats[app].values()} | {"UI-owned custom format"},
                        "native CF groups added or removed an unapproved format")
                for profile in expected_profiles[app].values():
                    verify_profile(call, profile, expected_formats[app])
                verify_quality_menu(call, app)
                verify_format_policy(call, app, expected_profiles[app])
                unmanaged = call("/qualityprofile/" + str(unmanaged_profiles[app]["id"]))
                require({key: value for key, value in unmanaged.items() if key != "formatItems"} == {key: value for key, value in unmanaged_profiles[app].items() if key != "formatItems"}, "unmanaged quality profile changed")
                old_scores = {item["format"]: item["score"] for item in unmanaged_profiles[app]["formatItems"]}
                actual_scores = {item["format"]: item["score"] for item in unmanaged["formatItems"]}
                require(all(actual_scores.get(key) == value for key, value in old_scores.items()), "unmanaged profile scores changed")
                require(call("/customformat/" + str(unmanaged_formats[app]["id"])) == unmanaged_formats[app], "unmanaged custom format changed")
                client = one(call("/downloadclient"), "name", "SABnzbd (Homelab)")
                require(client["implementation"] == "Sabnzbd" and client["enable"] is True, "native SAB client not enabled")
                values = fields(client)
                expected = {"host": policy["sab"]["host"], "port": policy["sab"]["port"], "useSsl": False, "urlBase": "", "username": "", "movieCategory" if app == "radarr" else "tvCategory": desired["category"]}
                require(all(values.get(name) == value for name, value in expected.items()), "native SAB mapping differs in fields: " + ", ".join(name for name, value in expected.items() if values.get(name) != value))
                # Native provider APIs redact credentials. Prove their use by
                # the real handshake and denial with another instance's key.
                api(app, "/downloadclient/test", "POST", client)
                wrong_client = deepcopy(client)
                next(item for item in wrong_client["fields"] if item["name"] == "apiKey")["value"] = keys["prowlarr"]
                denied(lambda: api(app, "/downloadclient/test", "POST", wrong_client), statuses=(400,))
                require(not any("search" in item["name"].lower() or "upgrade" in item["name"].lower() for item in call("/command")), "reconciliation launched search/upgrade commands")
                verify_preserved()

            def verify_prowlarr():
                current = api("prowlarr", "/applications")
                require(one(current, "name", "UI-owned Radarr") == unmanaged_application, "unmanaged Prowlarr application changed")
                for app, desired in arrs.items():
                    application = one(current, "name", "homelab-" + app)
                    require(application["implementation"].lower() == app.partition("-")[0] and application["syncLevel"] == "fullSync", "Prowlarr native application/sync mapping differs")
                    values = fields(application)
                    require(values["baseUrl"] == desired["url"] and values["prowlarrUrl"] == "http://prowlarr.media.svc:9696", "Prowlarr native endpoint mapping differs")
                    api("prowlarr", "/applications/test", "POST", application)
                    wrong_application = deepcopy(application)
                    next(item for item in wrong_application["fields"] if item["name"] == "apiKey")["value"] = runtime["SABNZBD_API_KEY"]
                    denied(lambda: api("prowlarr", "/applications/test", "POST", wrong_application), statuses=(400,))

            def arr_snapshot():
                snapshot = {app: {path: [{key: value for key, value in item.items() if key != "freeSpace"} for item in api(app, path)] for path in ("/rootfolder", "/qualityprofile", "/customformat", "/downloadclient")} for app in arrs}
                # Score updates can reorder formatItems; format IDs and scores,
                # not this presentation order, are the preservation boundary.
                for app, resources in snapshot.items():
                    kind = app.partition("-")[0]
                    managed = {policy_source["profiles"][kind][key]["name"] for key in arrs[app]["qualityProfiles"]}
                    for profile in resources["/qualityprofile"]:
                        profile["formatItems"].sort(key=lambda item: item["format"])
                        if profile["name"] in managed:
                            # Configarr can reorder disabled leaves on a cache hit, not enabled ranks or groups.
                            profile["items"] = stable_disabled_prefix(profile["items"])
                return snapshot

            owner_password = secrets.token_hex(32)
            copy_text("jellyfin-inputs/password", owner_password + "\n")
            docker("exec", keeper, "/lsiopy/bin/python", "-c",
                   "import os; p='/fixture/jellyfin-inputs/password'; os.chown(p,751,751); os.chmod(p,0o400)")
            run("jellyfin-provision", provisioner["image"],
                *security_options(pods["jellyfin"], provisioner),
                *mount("jellyfin", "/config"),
                *mount("jellyfin-inputs/password", "/run/secrets/password", True),
                # Jellyfin 12.1 checks for at least 2 GiB free in /cache even
                # in Provision mode; use the stock-runtime fixture's 4 GiB cap.
                "--tmpfs", "/cache:uid=751,gid=751,mode=0700,size=4g",
                "--tmpfs", "/run/provision:uid=751,gid=751,mode=0700,size=16m",
                "--entrypoint", provisioner["command"][0],
                argv=(*provisioner["command"][1:], *provisioner.get("args", [])),
                environment={item["name"]: item["value"] for item in provisioner["env"]},
                diagnostic_secrets=(owner_password,))
            start("jellyfin", policy["jellyfin"]["port"])
            ready(request, ports["jellyfin"], "/Users/Public")
            def jellyfin(path, method="GET", body=None, key=None, binary=False):
                return request(ports["jellyfin"], path, key=key, method=method, body=body, jellyfin=True, binary=binary)
            require(jellyfin("/System/Info/Public")["StartupWizardCompleted"] is True,
                    "rendered provisioner did not initialize fresh Jellyfin")
            # Account creation must not take its username from the policy under test.
            administrator = one(provisioner["env"], "name", "JELLYFIN_ADMINISTRATOR")["value"]
            authenticated = jellyfin("/Users/AuthenticateByName", "POST", {"Username": administrator, "Pw": owner_password})
            require(authenticated["User"]["Name"] == administrator and authenticated["User"]["Policy"]["IsAdministrator"],
                    "the provisioned nondefault administrator cannot authenticate")
            owner_token = authenticated["AccessToken"]
            denied(lambda: jellyfin("/Users/AuthenticateByName", "POST", {"Username": administrator, "Pw": "wrong-" + owner_password}))
            copy_text("jellarr-inputs/bootstrap.mjs", fixture["jellarrData"]["bootstrap.mjs"])
            run("jellarr-bootstrap", jellarr_bootstrap["image"],
                *security_options(jellarr_pod, jellarr_bootstrap),
                *mount("jellarr-inputs", "/config", True),
                *mount("jellyfin-inputs/password", "/run/secrets/password", True),
                "--tmpfs", "/run/jellarr:uid=751,gid=751,mode=0700,size=1m",
                "--entrypoint", jellarr_bootstrap["command"][0],
                argv=(*jellarr_bootstrap["command"][1:], *jellarr_bootstrap.get("args", [])),
                environment={item["name"]: item["value"] for item in jellarr_bootstrap["env"]},
                timeout=600, diagnostic_secrets=(owner_password,))
            jellarr_key = one(jellyfin("/Auth/Keys", key=owner_token)["Items"], "AppName", "Jellarr")["AccessToken"]
            require(isinstance(jellyfin("/Library/VirtualFolders", key=jellarr_key), list),
                    "the rendered Jellarr bootstrap did not produce a usable native API key")
            denied(lambda: jellyfin("/Library/VirtualFolders", key=keys["radarr"]))
            daemon_identity(docker, containers["jellyfin"], "/jellyfin/jellyfin", identities["jellyfin"])

            def add_library(library):
                jellyfin("/Library/VirtualFolders?" + urlencode({"name": library["name"], "collectionType": library["collectionType"], "refreshLibrary": "false"}), "POST", {"LibraryOptions": {"PathInfos": [{"Path": item["path"]} for item in library["libraryOptions"]["pathInfos"]]}}, key=owner_token)
            for library in libraries:
                if library != shows_4k:
                    add_library(library)
            # This native item is unmanaged by Arr and survives root-record deletion.
            # Jellyfin's own ffmpeg makes a legal local-only video, not a host echo.
            run("legal-video", apps["jellyfin"]["image"], *mount("data", "/data"), "--entrypoint", "/usr/lib/jellyfin-ffmpeg/ffmpeg", argv=("-nostdin", "-f", "lavfi", "-i", "color=c=black:s=64x64:d=1", "-c:v", "mpeg4", "/data/library/movies-ui/Fixture.mp4"))
            docker("exec", keeper, "/lsiopy/bin/python", "-c", "import os; p='/fixture/data/library/movies-ui/Fixture.mp4'; os.chown(p,0,int(__import__('sys').argv[1])); os.chmod(p,0o660)", str(media_gid))
            # Populate more than one 20-item batch for Seerr's native library sync.
            movie_batch = 21
            docker("exec", keeper, "/lsiopy/bin/python", "-c", '''import os, shutil, sys
for index in range(int(sys.argv[2])):
    p = '/fixture/data/library/movies/Scan Fixture %02d.mp4' % index
    shutil.copyfile('/fixture/data/library/movies-ui/Fixture.mp4', p); os.chown(p, 0, int(sys.argv[1])); os.chmod(p, 0o660)''', str(media_gid), str(movie_batch))
            unmanaged_library = {"name": "UI-owned library", "collectionType": "movies", "libraryOptions": {"pathInfos": [{"path": "/media/movies-ui"}]}}
            add_library(unmanaged_library)
            jellyfin("/Library/Refresh", "POST", key=owner_token)
            deadline = time.monotonic() + 180
            preserved_item = None
            while time.monotonic() < deadline:
                items = jellyfin("/Items?Recursive=true&Fields=Path&IncludeItemTypes=Movie", key=owner_token)["Items"]
                matches = [item for item in items if item.get("Path") == "/media/movies-ui/Fixture.mp4"]
                movies = [item for item in items if item.get("Path", "").startswith("/media/movies/")]
                if len(matches) == 1 and len(movies) == movie_batch:
                    preserved_item = matches[0]["Id"]; break
                time.sleep(2)
            require(preserved_item is not None, "Jellyfin daemon could not read unmanaged legal media and the Movies batch")
            # Synthetic metadata IDs let Seerr import real local media without TMDb access.
            movie_ids = {1000000 + index: movie["Id"] for index, movie in enumerate(movies)}
            for tmdb_id, jellyfin_id in movie_ids.items():
                movie = jellyfin("/Items/" + jellyfin_id, key=owner_token)
                movie["ProviderIds"] = {"Tmdb": str(tmdb_id)}
                jellyfin("/Items/" + jellyfin_id, "POST", movie, key=owner_token)
            stream_path = "/Videos/" + preserved_item + "/stream.mp4?Static=true"
            preserved_digest = hashlib.sha256(jellyfin(stream_path, key=owner_token, binary=True)).digest()
            def verify_preserved():
                require(hashlib.sha256(jellyfin(stream_path, key=owner_token, binary=True)).digest() == preserved_digest, "Jellyfin daemon cannot serve preserved unmanaged media")

            if "configuration" in selected:
                reconcile_configarr(failure=True, overrides={"CONFIG_LOCATION": "/app/config/invalid.yml"})
            # Read native Git state and upstream inputs, not the policy Configarr
            # happened to persist in Arr. Both repositories must be the pinned SHAs.
            def cache_state(repository_root=cache_root):
                return json.loads(docker("exec", keeper, "/lsiopy/bin/python", "-c", '''
import json, sys
from pathlib import Path
root = Path('/fixture' + sys.argv[1])
print(json.dumps({name: {'head': (root / name / '.git/HEAD').read_text().strip(),
                         'locked': any((root / name / '.git').glob('*.lock'))}
                  for name in ['trash-guides', 'recyclarr-config']}))
''', repository_root))
            if "configuration" in selected:
                # A genuine shallow A-only upstream cache must lack B, even though
                # a full clone made today would already contain both commits.
                run("previous-policy-cache", configarr["image"], *security_options(configarr_pod, configarr),
                    *mount("coordination", "/coordination"), "--network", source_network,
                    "--entrypoint", "/bin/sh", argv=("-ec", '''
set -eu
repo="$1/recyclarr-config"
git init -q "$repo"
git -C "$repo" remote add origin "$2"
git -C "$repo" fetch --quiet --depth=1 origin "$3"
git -C "$repo" checkout --quiet --detach FETCH_HEAD
test "$(git -C "$repo" rev-parse HEAD)" = "$3"
test "$(git -C "$repo" rev-parse --is-shallow-repository)" = true
test "$(printf '%s\\n' "$4" | GIT_NO_LAZY_FETCH=1 git -C "$repo" cat-file --batch-check)" = "$4 missing"
''', "previous-policy-cache", previous_cache_root, policy_source["templateRepository"],
                    previous_template_revision, policy_source["templateRevision"]))
                # Populate a real older pin pair first. Switching to the production
                # pair must succeed natively without deleting or rewriting that cache.
                reconcile_configarr(overrides={
                    "CONFIG_LOCATION": "/app/config/previous-pin.yml",
                    "CUSTOM_REPO_ROOT": previous_cache_root,
                })
                previous_cache = cache_state(previous_cache_root)
                require(previous_cache["trash-guides"]["head"] == policy_source["revision"], "previous native guide pin differs")
                require(previous_cache["recyclarr-config"]["head"] == previous_template_revision, "previous native template pin differs")
                run("previous-pin-missing", configarr["image"], *security_options(configarr_pod, configarr),
                    *mount("coordination", "/coordination", True), "--entrypoint", "/bin/sh",
                    argv=("-ec", '''
set -eu
repo="$1/recyclarr-config"
test "$(git -C "$repo" rev-parse --is-shallow-repository)" = true
test "$(printf '%s\\n' "$2" | GIT_NO_LAZY_FETCH=1 git -C "$repo" cat-file --batch-check)" = "$2 missing"
''', "previous-pin-missing", previous_cache_root, policy_source["templateRevision"]))
                previous_policy = arr_snapshot()
                reconcile_configarr()
                require(cache_state(previous_cache_root) == previous_cache, "pin change altered the older native cache")
                current_policy = arr_snapshot()
                if current_policy != previous_policy:
                    raise AssertionError("native pin change altered application identities or data: " +
                                         json.dumps(state_difference(previous_policy, current_policy), ensure_ascii=True))
            else:
                reconcile_configarr()
            cold_cache = cache_state()
            require(cold_cache["trash-guides"]["head"] == policy_source["revision"], "native TRaSH checkout is not pinned")
            require(cold_cache["recyclarr-config"]["head"] == policy_source["templateRevision"], "native template checkout is not pinned")
            upstream = json.loads(docker("exec", keeper, "/lsiopy/bin/python", "-c", '''
import json, sys
from pathlib import Path
source, required = json.loads(sys.argv[1]), json.loads(sys.argv[2])
root = Path('/fixture' + sys.argv[3]) / 'trash-guides/docs/json'
result = {}
for app in ['radarr', 'sonarr']:
    profiles = {value['trash_id']: value for path in (root / app / 'quality-profiles').glob('*.json')
                for value in [json.loads(path.read_text())]
                if value['trash_id'] in {item['id'] for item in source['profiles'][app].values()}}
    ids = set(required[app]['default'] + required[app]['zero'])
    for tier in required[app].get('tiers', {}).values():
        ids.update(tier['default'])
    ids.update(trash_id for profile in profiles.values() for trash_id in profile['formatItems'].values())
    formats = {value['trash_id']: value for path in (root / app / 'cf').glob('*.json')
               for value in [json.loads(path.read_text())] if value['trash_id'] in ids}
    assert set(formats) == ids
    result[app] = {'profiles': profiles, 'formats': formats}
print(json.dumps(result))
''', json.dumps(policy_source), json.dumps(required_formats), cache_root))
            expected_formats, expected_profiles = {}, {}
            for app, desired in arrs.items():
                kind = app.partition("-")[0]
                source = upstream[kind]
                profiles = profile_expectations(cm["config.yml"], source["profiles"], source["formats"],
                                                api(app, "/qualitydefinition"), kind, desired["name"])
                selected_profiles = {policy_source["profiles"][kind][key]["name"] for key in desired["qualityProfiles"]}
                require(profiles.keys() == selected_profiles, app + " Configarr menu differs from selected profiles")
                catalogue = {item["name"] for item in policy_source["profiles"][kind].values()}
                native = {item["name"] for item in api(app, "/qualityprofile")}
                require(native & catalogue == selected_profiles, app + " native managed menu differs from selected profiles")
                expected_profiles[app] = profiles
                required = required_formats[kind]
                mandatory = set(required["default"] + required["zero"])
                if kind == "sonarr":
                    mandatory.update(required["tiers"]["uhd" if app == "sonarr-4k" else "hd"]["default"])
                require(all(mandatory <= profile["formatScores"].keys() for profile in profiles.values()),
                        app + " omitted required custom format assignments")
                expected_formats[app] = {key: source["formats"][key] for profile in profiles.values()
                                         for key in profile["formatScores"]}
                verify_arr(app)
            verify_prowlarr()
            # A UI-owned profile may score a managed/shared format differently.
            # Reconciliation must preserve that deliberate user assignment.
            for app in arrs:
                shared_ids = [one(api(app, "/customformat"), "name", name)["id"] for name in ("WEB Tier 01", "AMZN")]
                profile = api(app, "/qualityprofile/" + str(unmanaged_profiles[app]["id"]))
                for shared_id in shared_ids:
                    one(profile["formatItems"], "format", shared_id)["score"] = 73
                api(app, "/qualityprofile/" + str(profile["id"]), "PUT", profile)
                unmanaged_profiles[app] = api(app, "/qualityprofile/" + str(profile["id"]))
                require(all(one(unmanaged_profiles[app]["formatItems"], "format", shared_id)["score"] == 73
                            for shared_id in shared_ids),
                        "native UI-owned profile did not retain its independent shared-format scores")
            baseline = arr_snapshot()
            prowlarr_ids = {item["name"]: item["id"] for item in api("prowlarr", "/applications")}
            # A different ordinary Job reuses the same cache with no source-network
            # attachment: a warm detached pin must not need another repository clone.
            reconcile_configarr(periodic=True, fetch=False)
            require(cache_state() == cold_cache, "warm internal-only Job changed pinned repository revisions")
            require(arr_snapshot() == baseline, "second reconcile changed native Arr identities/state")
            verify_prowlarr()
            require({item["name"]: item["id"] for item in api("prowlarr", "/applications")} == prowlarr_ids, "second reconcile changed Prowlarr identities")

            if "configuration" in selected:
                # Exercise both producer entry points, including release after a
                # failed API write. Observe genuine score drift while the contender
                # is queued on the same kernel inode, then prove reconciliation.
                for failed_holder in (False, True):
                    for app in (*arrs, "prowlarr"):
                        docker("pause", containers[app])
                    holder = reconcile_configarr(periodic=failed_holder, detached=True,
                                                 overrides={"SONARR_API_KEY": keys["radarr"]} if failed_holder else None)
                    deadline = time.monotonic() + 10
                    while not lock_held("configarr"):
                        require(time.monotonic() < deadline, "Configarr producer did not acquire its shared lock")
                        time.sleep(0.05)
                    docker("pause", holder)
                    for app in (*arrs, "prowlarr"):
                        docker("unpause", containers[app])
                    desired_profile = expected_profiles["radarr"][policy["arr"]["radarr"]["standard"]["profile"]]
                    profile = one(api("radarr", "/qualityprofile"), "name", desired_profile["name"])
                    wrong = deepcopy(profile)
                    owned_id = verify_profile(lambda path: api("radarr", path), desired_profile, expected_formats["radarr"])[1][next(iter(desired_profile["formatScores"]))]
                    one(wrong["formatItems"], "format", owned_id)["score"] += 1
                    api("radarr", "/qualityprofile/" + str(profile["id"]), "PUT", wrong)
                    waiter = reconcile_configarr(periodic=not failed_holder, detached=True)
                    waiter_pid = docker("inspect", "--format", "{{.State.Pid}}", waiter)
                    require(waiter_pid.isdigit() and int(waiter_pid) > 0, "Configarr contender has no daemon-host PID")
                    deadline = time.monotonic() + 10
                    while True:
                        waiting = docker("exec", lock_observer, "node", "-e", '''const fs = require('node:fs');
const pid = process.argv[1];
const inode = String(fs.statSync('/coordination/configarr.lock', {bigint: true}).ino);
const queued = fs.readFileSync('/proc/locks', 'utf8').split('\\n').some(line => {
  const row = line.trim().split(/\\s+/);
  if (row[1] !== '->' || row[2] !== 'FLOCK' || row[6].split(':').at(-1) !== inode) return false;
  return fs.readFileSync('/proc/' + row[5] + '/status', 'utf8').match(/^PPid:\\s+(\\d+)$/m)?.[1] === pid;
});
console.log(queued);''', waiter_pid)
                        if waiting == "true":
                            break
                        require(time.monotonic() < deadline, "Configarr contender did not block on the shared inode")
                        time.sleep(0.05)
                    for _ in range(3):
                        actual_score = one(api("radarr", "/qualityprofile/" + str(profile["id"]))["formatItems"], "format", owned_id)["score"]
                        require(actual_score == one(wrong["formatItems"], "format", owned_id)["score"],
                                "waiting Configarr entry point changed native policy while lock held")
                        require(lock_held("configarr"), "paused Configarr producer lost its lock")
                        time.sleep(0.1)
                    docker("unpause", holder)
                    for helper, failure in ((holder, failed_holder), (waiter, False)):
                        status = int(docker("wait", helper, timeout=900))
                        require_application_exit(status, failure, "serialized Configarr producer")
                    require(not lock_held("configarr"), "Configarr producer exit retained its lock")
                    for app in arrs:
                        verify_arr(app)
                    verify_prowlarr()
                    require(arr_snapshot() == baseline, "serialized Configarr repair changed native identities/unmanaged state")
                reconcile_configarr(failure=True, overrides={"SONARR_API_KEY": keys["radarr"]})
                require(arr_snapshot() == baseline, "wrong native credential changed Arr state")
                # An unavailable UHD server must fail the job without blocking
                # HD repair. Bring it back and retry the same configuration.
                hd = one(api("sonarr", "/qualityprofile"), "name", arrs["sonarr"]["profile"])
                tier_id = one(api("sonarr", "/customformat"), "name", "WEB Tier 01")["id"]
                one(hd["formatItems"], "format", tier_id)["score"] += 1
                api("sonarr", "/qualityprofile/" + str(hd["id"]), "PUT", hd)
                docker("stop", "--time", "30", containers["sonarr-4k"])
                try:
                    reconcile_configarr(failure=True, fetch=False)
                    verify_arr("sonarr")
                    # Shared credentials must not mask an exporter pointed at the other Sonarr.
                    gauge(scrape(endpoints["sonarr"]), "sonarr", "queue_total", 0)
                    offline = scrape(endpoints["sonarr-4k"])
                    gauge(offline, "sonarr-4k", "queue_collector_error", 1)
                    require(not any(line.startswith(("sonarr_queue_total{", "sonarr_system_health_issues{")) for line in offline),
                            "unreachable UHD server still reported a queue or health reading")
                finally:
                    docker("start", containers["sonarr-4k"])
                ready(request, ports["sonarr-4k"], "/api/v3/system/status", key=keys["sonarr"])
                gauge(scrape(endpoints["sonarr-4k"]), "sonarr-4k", "queue_total", 0)
                reconcile_configarr(periodic=True, fetch=False)
                verify_arr("sonarr-4k")
                require(arr_snapshot() == baseline, "retry after 4K outage changed native identities or policy")
                # Drift each selected profile in turn, including formats shared by
                # all profiles. Repair must not copy scores between profiles or
                # replace any sibling/UI-owned record.
                for app in arrs:
                    owned_id = one(api(app, "/customformat"), "name", "WEB Tier 01")["id"]
                    for desired_profile in expected_profiles[app].values():
                        profile = one(api(app, "/qualityprofile"), "name", desired_profile["name"])
                        wrong = deepcopy(profile)
                        one(wrong["formatItems"], "format", owned_id)["score"] += 1
                        quality = ("Bluray-1080p" if app == "sonarr-4k" else
                                   "Bluray-720p" if desired_profile["name"] == "HD Preferred" else
                                   "Bluray-2160p" if desired_profile["name"].startswith("Remux") else "Bluray-1080p")
                        item = next(item for item in wrong["items"] if item.get("quality", {}).get("name") == quality)
                        original_allowed = item["allowed"]
                        quality_id = item["quality"]["id"]
                        item["allowed"] = not original_allowed
                        api(app, "/qualityprofile/" + str(profile["id"]), "PUT", wrong)
                        rejected(lambda: verify_format_policy(lambda path: api(app, path), app, expected_profiles[app]),
                                 "wrong native custom format score")
                        rejected(lambda: verify_quality_menu(lambda path: api(app, path), app), "wrong native quality gate")
                        # Clean up only the quality probe; Configarr must still
                        # repair the independent score drift below.
                        current = api(app, "/qualityprofile/" + str(profile["id"]))
                        next(item for item in current["items"] if item.get("quality", {}).get("id") == quality_id)["allowed"] = original_allowed
                        api(app, "/qualityprofile/" + str(profile["id"]), "PUT", current)
                        verify_quality_menu(lambda path: api(app, path), app)
                        rejected(lambda: verify_format_policy(lambda path: api(app, path), app, expected_profiles[app]),
                                 "quality probe cleanup restored native score drift")
                        for sibling in expected_profiles[app].values():
                            if sibling["name"] != desired_profile["name"]:
                                verify_profile(lambda path: api(app, path), sibling, expected_formats[app])
                        reconcile_configarr()
                        verify_arr(app)
                        require(arr_snapshot() == baseline, "per-profile score repair replaced native identities or sibling/unmanaged state")
                # Radarr's required AMZN marker has an explicit guide score zero,
                # not an upstream default. Sonarr's same-named marker scores 75.
                # Drift every native profile, then repair them in one ordinary run.
                for app in arrs:
                    format_id = one(api(app, "/customformat"), "name", "AMZN")["id"]
                    for name in expected_profiles[app]:
                        profile = one(api(app, "/qualityprofile"), "name", name)
                        one(profile["formatItems"], "format", format_id)["score"] = 49
                        api(app, "/qualityprofile/" + str(profile["id"]), "PUT", profile)
                        rejected(lambda: verify_format_policy(lambda path: api(app, path), app, [name]),
                                 "wrong native AMZN zero/default score")
                reconcile_configarr()
                for app in arrs:
                    verify_arr(app)
                require(arr_snapshot() == baseline, "AMZN score repair lost native identities or UI-owned scores")
                for app in ("sonarr", "sonarr-4k"):
                    root_record = api(app, "/rootfolder")[0]
                    api(app, "/rootfolder/" + str(root_record["id"]), "DELETE")
                    rejected(lambda: verify_arr(app), "missing native root folder")
                reconcile_configarr()
                for app in ("sonarr", "sonarr-4k"):
                    verify_arr(app)
                if args.scenario:
                    return

            def verify_libraries():
                folders = jellyfin("/Library/VirtualFolders", key=owner_token)
                for desired in [*libraries, unmanaged_library]:
                    actual = one(folders, "Name", desired["name"])
                    require(actual["CollectionType"] == desired["collectionType"] and sorted(actual["Locations"]) == sorted(item["path"] for item in desired["libraryOptions"]["pathInfos"]), "native Jellyfin library type/path differs")
                item = jellyfin("/Items/" + preserved_item, key=owner_token)
                require(item["Id"] == preserved_item and item["Path"] == "/media/movies-ui/Fixture.mp4", "unmanaged media was lost or replaced")
                verify_preserved()
                return {item["Name"]: item["ItemId"] for item in folders}

            # Seerr refreshes this mapping before any library scan and aborts
            # the scan when the download fails, as it does on this internal
            # network. A fresh copy stands in for a successful download, so the
            # full sync really scans the declared libraries.
            copy_text("seerr/anime-list.xml", '<anime-list><anime anidbid="1"/></anime-list>\n')
            start("seerr", 5055)
            public = ready(request, ports["seerr"], "/api/v1/settings/public")
            require(public["mediaServerType"] == 4 and public["initialized"] is False, "fixture Seerr unexpectedly claimed")
            seerr_api = lambda path, key=None: request(ports["seerr"], "/api/v1" + path, key=keys["seerr"] if key is None else key)
            denied(lambda: seerr_api("/auth/me", key=keys["radarr"]))
            copy_text("seerr-inputs/seerr.json", cm["seerr.json"])
            copy_text("seerr-inputs/seerr.mjs", cm["seerr.mjs"])
            for name in seerr_keys:
                copy_text("secrets/" + name, runtime[name] + "\n")
            copy_text("kube/password", owner_password + "\n")
            token = secrets.token_hex(32)
            copy_text("kube/token", token + "\n")
            command("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", str(root / "key"), "-out", str(root / "cert"), "-days", "1", "-subj", "/CN=kubernetes.default.svc", "-addext", "subjectAltName=DNS:kubernetes.default.svc")
            (root / "cert").chmod(0o644)
            docker("cp", str(root / "key"), keeper + ":/fixture/kube/key")
            docker("cp", str(root / "cert"), keeper + ":/fixture/kube/cert")
            docker("cp", str(root / "cert"), keeper + ":/fixture/kube/ca.crt")
            copy_text("kube/server.py", '''import base64, json, ssl
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != '/api/v1/namespaces/jellyfin/secrets/jellyfin-admin' or self.headers.get('Authorization') != 'Bearer ' + Path('/fixture/token').read_text().strip():
            self.send_error(403); return
        body = json.dumps({'data': {'password': base64.b64encode(Path('/fixture/password').read_bytes()).decode()}}).encode()
        self.send_response(200); self.send_header('Content-Type', 'application/json'); self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *args): pass
server = ThreadingHTTPServer(('0.0.0.0', 443), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); context.load_cert_chain('/fixture/cert', '/fixture/key')
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
''')
            def start_secret_server():
                return run("synthetic-secret", apps["sabnzbd"]["image"], "--network-alias", "kubernetes.default.svc", *mount("kube", "/fixture", True), "--entrypoint", "/lsiopy/bin/python", argv=("/fixture/server.py",), detached=True)
            secret_server = start_secret_server()
            def secret_ready():
                run("secret-ready", initial_configure["image"], *security_options(initial_pod, initial_configure), *mount("kube", "/fixture", True), argv=("node", "-e", '''const fs = require('node:fs');
            const target = 'https://kubernetes.default.svc/api/v1/namespaces/jellyfin/secrets/jellyfin-admin';
            (async () => {
              for (let attempt = 0; attempt < 30; attempt++) {
                try {
                  const response = await fetch(target, {headers: {Authorization: 'Bearer ' + fs.readFileSync('/fixture/token', 'utf8').trim()}});
                  if (response.ok && typeof (await response.json()).data?.password === 'string') return;
                } catch {}
                await new Promise(resolve => setTimeout(resolve, 1000));
              }
              process.exitCode = 1;
            })().catch(() => { process.exitCode = 1; });'''), environment={"NODE_EXTRA_CA_CERTS": "/fixture/cert"})
            secret_ready()
            seerr_sequence = 0
            def reconcile_seerr(failure=False, periodic=False, detached=False, inputs_name="seerr-inputs", secrets_name="secrets", initial=False, state_name="seerr"):
                nonlocal seerr_sequence
                seerr_sequence += 1
                job = initial_job if initial else periodic_job if periodic else seerr_job
                source_pod = job["template"]["spec"]
                source = one(source_pod["containers"], "name", "configure")
                subpaths = {
                    "configuration": inputs_name, "secrets": secrets_name,
                    "seerr-state": state_name, "coordination": "coordination",
                    "kubernetes-api": "kube",
                }
                options = security_options(source_pod, source)
                for declared in source["volumeMounts"]:
                    options += mount(subpaths[declared["name"]], declared["mountPath"], declared.get("readOnly", False))
                environment = {item["name"]: item["value"] for item in source.get("env", [])}
                return run("seerr-reconcile-" + str(seerr_sequence), source["image"], *options,
                           argv=tuple(source["command"]), environment=environment, failure=failure, detached=detached,
                           timeout=job["activeDeadlineSeconds"])

            # Neither ready PostSync nor periodic delivery may claim pristine state.
            reconcile_seerr(failure=True)
            require(seerr_api("/settings/public") == public, "ready delivery changed unclaimed Seerr")
            reconcile_seerr(failure=True, periodic=True)
            require(seerr_api("/settings/public") == public, "periodic delivery changed unclaimed Seerr")

            copy_text("kube/password", "wrong-" + owner_password)
            reconcile_seerr(failure=True, initial=True)
            require(seerr_api("/settings/public") == public, "wrong owner credential changed unclaimed Seerr")
            copy_text("kube/password", owner_password + "\n")
            reconcile_seerr(failure=True, initial=True)  # Required Shows 4K library is genuinely absent.
            partial_owner = seerr_api("/auth/me")
            require(seerr_api("/settings/public")["initialized"] is False and
                    partial_owner["id"] == 1 and partial_owner["jellyfinUsername"] == administrator,
                    "missing native library must leave the valid first owner claimed but Seerr uninitialized")
            require(not seerr_api("/settings/sonarr") and not seerr_api("/settings/radarr"),
                    "Seerr published request servers before all libraries were available")
            # One drifted library and one absent library. The isolated fixture
            # has no LDAP server; leave plugin installation to household-sign-in.
            config = json.loads(fixture["jellarrData"]["config.yml"])
            config.pop("plugins")
            copy_text("jellarr-inputs/config.yml", json.dumps(config))
            copy_text("jellarr-inputs/jellarr.mjs", fixture["jellarrData"]["jellarr.mjs"])
            def configure_libraries(label):
                run("jellarr-" + label, jellarr["image"], *security_options(jellarr_pod, jellarr),
                    *mount("jellarr-inputs", "/config", True), "-i",
                    "--tmpfs", "/run/jellarr:uid=751,gid=751,mode=0700,size=1m",
                    "--entrypoint", jellarr["command"][0],
                    argv=("-e", '''
const fs = require("node:fs");
fs.writeFileSync("/run/jellarr/api-key", fs.readFileSync(0), { mode: 0o400 });
import(process.argv[1]);
''', *jellarr["args"]), stdin=jellarr_key + "\n",
                    environment={item["name"]: item["value"] for item in jellarr["env"]})

            folders = jellyfin("/Library/VirtualFolders", key=owner_token)
            existing = one(folders, "Name", "Movies")
            unmanaged = one(folders, "Name", unmanaged_library["name"])["LibraryOptions"]
            jellyfin("/Library/VirtualFolders/LibraryOptions", "POST", {
                "Id": existing["ItemId"], "LibraryOptions": {
                    **existing["LibraryOptions"], "EnableRealtimeMonitor": False, "PreferredMetadataLanguage": "fr",
                },
            }, key=owner_token)
            configure_libraries("repair")
            folders = jellyfin("/Library/VirtualFolders", key=owner_token)
            for library in libraries:
                require(one(folders, "Name", library["name"])["LibraryOptions"]["EnableRealtimeMonitor"],
                        library["name"] + " lost automatic discovery")
            repaired = one(folders, "Name", "Movies")
            require(repaired["ItemId"] == existing["ItemId"] and
                    repaired["LibraryOptions"]["PreferredMetadataLanguage"] == "fr",
                    "discovery repair replaced Movies or reset unrelated options")
            require(one(folders, "Name", unmanaged_library["name"])["LibraryOptions"] == unmanaged,
                    "managed discovery changed an unrelated library")
            library_ids = verify_libraries()
            reconcile_seerr(initial=True)
            claimed_owner = seerr_api("/auth/me")
            require(claimed_owner["id"] == 1 and claimed_owner["jellyfinUsername"] == administrator,
                    "initial delivery did not claim the provisioned nondefault Jellyfin owner")
            scan = seerr_api("/settings/jellyfin/sync")
            require(scan["running"] is False, "initial delivery left Jellyfin library synchronization running")
            synced = seerr_api("/media?take=" + str(movie_batch))
            require(synced["pageInfo"]["results"] == movie_batch and
                    {item["tmdbId"]: item["jellyfinMediaId"] for item in synced["results"]} == movie_ids,
                    "initial delivery did not import every native Jellyfin fixture movie into Seerr")

            def verify_seerr():
                owner = seerr_api("/auth/me")
                require(seerr_api("/settings/public")["initialized"] is True and
                        (owner["id"], owner["jellyfinUsername"]) == (claimed_owner["id"], claimed_owner["jellyfinUsername"]),
                        "reconciliation changed Seerr initialization or retained owner")
                enabled = {item["id"]: (item["name"], item["type"]) for item in seerr_api("/settings/jellyfin")["libraries"] if item["enabled"]}
                expected = {library_ids[item["name"]]: (item["name"], {"movies": "movie", "tvshows": "show"}[item["collectionType"]]) for item in policy["jellyfin"]["libraries"]}
                require(enabled == expected, "Seerr native library identity/type/enable mapping differs")
                result = {}
                for app, desired in arrs.items():
                    kind = app.partition("-")[0]
                    uhd = app == "sonarr-4k"
                    label = "Sonarr 4K" if uhd else kind.capitalize()
                    server = one(seerr_api("/settings/" + kind), "name", label + " (Homelab)")
                    url = urlsplit(desired["url"])
                    default_name = "UHD Preferred" if uhd else "HD Preferred"
                    profile_id = one(api(app, "/qualityprofile"), "name", default_name)["id"]
                    expected = {"hostname": url.hostname, "port": url.port, "useSsl": url.scheme == "https", "baseUrl": url.path.rstrip("/"), "apiKey": keys[app], "activeProfileId": profile_id, "activeProfileName": default_name, "activeDirectory": desired["root"], "isDefault": True, "is4k": uhd, "syncEnabled": True, "preventSearch": False}
                    require(all(server.get(key) == value for key, value in expected.items()), "Seerr native Arr/profile/root/key mapping differs")
                    # Exercise Seerr's own native connection validator against real Arr.
                    request(ports["seerr"], "/api/v1/settings/" + kind + "/test", key=keys["seerr"], method="POST", body=server)
                    # This is the request selector's real Arr-backed consumer,
                    # not just a readback of the settings written by our helper.
                    selector = seerr_api("/service/" + kind + "/" + str(server["id"]))
                    require(selector["server"]["activeProfileId"] == profile_id and
                            selector["server"]["isDefault"] is True and selector["server"]["is4k"] is uhd,
                            "Seerr request selector does not default to " + default_name)
                    for name in expected_profiles[app]:
                        native_id = one(api(app, "/qualityprofile"), "name", name)["id"]
                        require(one(selector["profiles"], "name", name)["id"] == native_id,
                                "Seerr request selector lost an actual Arr profile")
                    result[app] = server
                require(verify_libraries() == library_ids, "native library identities changed")
                return result
            seerr_baseline = verify_seerr()
            docker("rm", "-f", "-v", secret_server)
            changed_configuration = fixture["changedAdministratorConfiguration"]
            require(json.loads(changed_configuration["seerr.json"])["jellyfin"]["username"] != administrator,
                    "retained-owner scenario must change the administrator declaration")
            copy_text("seerr-owner-change-inputs/seerr.json", changed_configuration["seerr.json"])
            copy_text("seerr-owner-change-inputs/seerr.mjs", changed_configuration["seerr.mjs"])
            # The Secret responder is gone: initialized reconciliation must not
            # authenticate the new declaration or depend on bootstrap credentials.
            reconcile_seerr(initial=True, inputs_name="seerr-owner-change-inputs")
            require(verify_seerr() == seerr_baseline, "changed administrator declaration altered initialized Seerr state")
            seerr_write = lambda path, method, body: request(ports["seerr"], "/api/v1" + path, key=keys["seerr"], method=method, body=body)
            if selected.intersection(("authentication", "playback")):
                # Existing-state rotation: fence the old writers BEFORE publication.
                # Docker exercises the native processes/retained volumes, not Argo
                # scheduling or Kubernetes foreground Job garbage collection.
                rotation_state = arr_snapshot()
                rotation_tag = api("radarr", "/tag", "POST", {"label": "rotation-preserved"})
                old_radarr_key, old_sab_key = keys["radarr"], runtime["SABNZBD_API_KEY"]
                if "authentication" in selected:
                    gauge(scrape(endpoints["radarr"]), "radarr", "system_status", 1)
                    gauge(scrape(endpoints["sabnzbd"]), "sabnzbd", "paused", 0)
                old_ids = {app: docker("inspect", "--format", "{{.Id}}", containers[app])
                           for app in ("radarr", "sabnzbd")}
                # Empty SAB provider inventories have no registered servers section.
                # Seed a genuine retained UI-owned provider so preservation is
                # non-vacuous. Disabled providers never start NNTP connections.
                request(ports["sabnzbd"], "/api?" + urlencode({
                    "mode": "set_config", "section": "servers", "output": "json",
                    "apikey": old_sab_key, "keyword": "rotation-preserved",
                    "host": "rotation-preserved.invalid", "port": 119,
                    "connections": 1, "enable": 0, "notes": "UI-owned rotation fixture",
                }))
                def sab_retained():
                    return {section: request(ports["sabnzbd"], "/api?" + urlencode({
                        "mode": "get_config", "section": section, "output": "json",
                        "apikey": runtime["SABNZBD_API_KEY"],
                    }))["config"][section] for section in ("categories", "servers")}
                sab_before = sab_retained()
                provider = one(sab_before["servers"], "name", "rotation-preserved")
                require(provider["host"] == "rotation-preserved.invalid" and provider["enable"] == 0
                        and provider["notes"] == "UI-owned rotation fixture",
                        "native retained provider fixture differs or is enabled")
                # Hold actual old-generation helpers inside native API requests.
                # Process-held locks serialize writes but do not fence generations.
                for app in ("radarr", "seerr"):
                    docker("pause", containers[app])
                old_writers = (reconcile_configarr(detached=True, fetch=False),
                               reconcile_seerr(detached=True))
                # The writer takes its flock *before* updating the pinned Git cache.
                # Killing it then can strand an index.lock. Wait for the paused API.
                for writer, lock, target in zip(old_writers, ("configarr", "seerr"), ("radarr", "seerr"), strict=True):
                    deadline = time.monotonic() + 15
                    while not connected_to_api(docker("exec", writer, "sh", "-ec", "cat /proc/net/tcp*"), ports[target]):
                        require(time.monotonic() < deadline, f"{lock} did not reach the paused {target} API")
                        time.sleep(0.05)
                    require(lock_held(lock), f"{lock} reached the paused API without its writer lock")
                for writer in old_writers:
                    docker("rm", "-f", "-v", writer)
                    inspected = subprocess.run([*docker_prefix, "container", "inspect", writer],
                                               capture_output=True, timeout=30, env=docker_env)
                    require(inspected.returncode == 1, "old-generation writer survived removal")
                for app in ("radarr", "seerr"):
                    docker("unpause", containers[app])
                require(not lock_held("configarr") and not lock_held("seerr"),
                        "retired generation retained a writer lock")
                require(cache_state() == cold_cache, "retiring Configarr changed or locked its pinned Git cache")

                keys["radarr"] = runtime["RADARR_API_KEY"] = secrets.token_hex(16)
                runtime["SABNZBD_API_KEY"] = secrets.token_hex(16)
                copy_text("secrets/RADARR_API_KEY", runtime["RADARR_API_KEY"] + "\n")
                # Publication alone cannot change a running Arr environment or
                # SAB's retained INI. Both replacement keys are still refused.
                denied(lambda: api("radarr", "/system/status"))
                denied(lambda: request(ports["sabnzbd"], "/api?" + urlencode({
                    "mode": "get_config", "output": "json", "apikey": runtime["SABNZBD_API_KEY"]})),
                       statuses=(403,))
                api("radarr", "/system/status", key=old_radarr_key)
                request(ports["sabnzbd"], "/api?" + urlencode({
                    "mode": "get_config", "output": "json", "apikey": old_sab_key}))
                for app in ("radarr", "sabnzbd"):
                    docker("stop", "--time", "30", containers[app])
                    docker("rm", "-v", containers[app])
                initialize_sab("sab-init-rotated")  # A main-container restart omits this.
                start("radarr", 7878, restart=True)
                start("sabnzbd", 8080, restart=True)
                ready(request, ports["radarr"], "/api/v3/system/status", key=keys["radarr"])
                ready(request, ports["sabnzbd"], "/api?" + urlencode({
                    "mode": "get_config", "output": "json", "apikey": runtime["SABNZBD_API_KEY"]}))
                for app in ("radarr", "sabnzbd"):
                    require(docker("inspect", "--format", "{{.Id}}", containers[app]) != old_ids[app],
                            "rotation did not replace an affected application")
                denied(lambda: api("radarr", "/system/status", key=old_radarr_key))
                denied(lambda: request(ports["sabnzbd"], "/api?" + urlencode({
                    "mode": "get_config", "output": "json", "apikey": old_sab_key})), statuses=(403,))
                if "authentication" in selected:
                    # A TCP-ready exporter still holds the original key until replaced.
                    for app, fault, signal in (("radarr", "queue_collector_error", "queue_total"),
                                               ("sabnzbd", "collector_error", "paused")):
                        stale = scrape(endpoints[app])
                        gauge(stale, app, fault, 1)
                        require(not any(line.startswith(f"{app}_{signal}{{") for line in stale),
                                f"{app} exporter reported data using the retired key")
                        endpoints[app] = start_exporter(app, rotated=True)
                        gauge(scrape(endpoints[app]), app, signal, 0)
                # Persisted dependent connections still carry the old generation.
                stale_errors = {}
                for app in arrs:
                    stale_client = one(api(app, "/downloadclient"), "name", "SABnzbd (Homelab)")
                    before = {app: sab_errors(api, app)}
                    denied(lambda: api(app, "/downloadclient/test", "POST", stale_client), statuses=(400,))
                    stale_errors[app] = wait_for_sab_error(api, before)
                stale_application = one(api("prowlarr", "/applications"), "name",
                                        "homelab-" + policy["arr"]["radarr"]["standard"]["name"])
                denied(lambda: api("prowlarr", "/applications/test", "POST", stale_application), statuses=(400,))
                stale_server = one(seerr_api("/settings/radarr"), "name", "Radarr (Homelab)")
                denied(lambda: request(ports["seerr"], "/api/v1/settings/radarr/test",
                                       key=keys["seerr"], method="POST", body=stale_server),
                       statuses=(500,))
                # An unchanged enabled provider PUT is a native no-op, not a
                # handshake. Disable the retained clients so the declared enabled
                # state requires a real transition, tested against SAB on update.
                for app in arrs:
                    stale_client = one(api(app, "/downloadclient"), "name", "SABnzbd (Homelab)")
                    stale_client["enable"] = False
                    api(app, "/downloadclient/" + str(stale_client["id"]), "PUT", stale_client)
                refused_state = arr_snapshot()
                require(all(one(refused_state[app]["/downloadclient"], "name", "SABnzbd (Homelab)")["enable"] is False
                            for app in arrs), "native clients were not disabled before adoption probe")
                before = {app: sab_errors(api, app) for app in stale_errors}
                reconcile_configarr(failure=True, overrides={"SABNZBD_API_KEY": old_sab_key}, fetch=False)
                wait_for_sab_error(api, before, stale_errors)
                require(arr_snapshot() == refused_state, "retired SAB credential enabled or changed retained clients")
                for app in arrs:
                    refused_client = one(api(app, "/downloadclient"), "name", "SABnzbd (Homelab)")
                    denied(lambda: api(app, "/downloadclient/test", "POST", refused_client), statuses=(400,))
                reconcile_configarr(fetch=False)
                require(cache_state() == cold_cache, "rotation changed retained policy repository revisions")
                # Configarr 1.32 treats a masked Prowlarr API key as unchanged.
                # Key-only rotation needs a native credential PUT, not a no-op
                # reconcile or an unrelated sync-level change to force a diff.
                application = one(api("prowlarr", "/applications"), "name", stale_application["name"])
                next(item for item in application["fields"] if item["name"] == "apiKey")["value"] = keys["radarr"]
                api("prowlarr", "/applications/" + str(application["id"]), "PUT", application)
                api("prowlarr", "/applications/test", "POST",
                    api("prowlarr", "/applications/" + str(application["id"])))
                reconcile_seerr()
                adopted_state = arr_snapshot()
                for app in arrs:
                    verify_arr(app)  # Includes native SAB connection tests.
                    for path in ("/rootfolder", "/qualityprofile", "/customformat"):
                        require(adopted_state[app][path] == rotation_state[app][path],
                                "rotation changed retained Arr catalogue/policy records")
                    require(one(api(app, "/downloadclient"), "name", "SABnzbd (Homelab)")["id"] ==
                            one(rotation_state[app]["/downloadclient"], "name", "SABnzbd (Homelab)")["id"],
                            "rotation replaced the native download-client identity")
                verify_prowlarr()  # Native Arr connection tests, not Secret equality.
                require({item["name"]: item["id"] for item in api("prowlarr", "/applications")} == prowlarr_ids,
                        "rotation replaced Prowlarr connection identities")
                require(api("radarr", "/tag/" + str(rotation_tag["id"])) == rotation_tag,
                        "rotation lost retained Arr application data")
                sab_after = sab_retained()
                require(sab_after == sab_before,
                        "rotation changed retained SAB categories/providers")
                for app, downloaded in completed_downloads.items():
                    require(docker("exec", containers[app], "/command/s6-setuidgid", "abc",
                                   "/bin/cat", downloaded) == "shared download payload",
                            "rotation lost SAB's completed " + app + " download")
                rotated_seerr = verify_seerr()  # Native Arr-backed request selector too.
                require(all(rotated_seerr[app]["id"] == seerr_baseline[app]["id"] for app in rotated_seerr),
                        "rotation replaced Seerr connection identities")
                seerr_baseline = rotated_seerr

            # Household requests must select the managed targets even with UI-owned alternatives.
            if selected.intersection(("authentication", "playback")):
                # Keep UI-owned connections, remove the undeclared marked Radarr
                # 4K role and repair the declared Sonarr 4K role in place.
                unmanaged_connections = {}
                for app in ("radarr", "sonarr"):
                    label = "Radarr" if app == "radarr" else "Sonarr"
                    template = {key: value for key, value in seerr_baseline[app].items() if key != "id"}
                    created = [seerr_write("/settings/" + app, "POST", {**template, **overrides})["id"] for overrides in (
                        {"name": label, "isDefault": False},
                        {"name": label + " 4K", "is4k": True, "isDefault": app == "radarr"},
                    )]
                    if app == "radarr":
                        seerr_write("/settings/radarr", "POST", {**template, "name": "Radarr 4K (Homelab)", "is4k": True, "isDefault": False})
                    else:
                        server = dict(seerr_baseline["sonarr-4k"])
                        server_id = server.pop("id")
                        server["activeDirectory"] = arrs["sonarr"]["root"]
                        seerr_write("/settings/sonarr/" + str(server_id), "PUT", server)
                        drifted = one(seerr_api("/settings/sonarr"), "id", server_id)
                        require(drifted["activeDirectory"] == arrs["sonarr"]["root"], "Seerr did not retain 4K root drift")
                    unmanaged_connections[app] = [item for item in seerr_api("/settings/" + app) if item["id"] in created]
                    require(len(unmanaged_connections[app]) == 2, "fixture Seerr did not retain unmanaged connections")
                reconcile_seerr()
                require(verify_seerr() == seerr_baseline, "unmanaged Seerr connections changed managed identities/state")
                seerr_connections = {}
                for app in ("radarr", "sonarr"):
                    seerr_connections[app] = seerr_api("/settings/" + app)
                    managed_ids = {server["id"] for service, server in seerr_baseline.items() if service.partition("-")[0] == app}
                    require([item for item in seerr_connections[app] if item["id"] not in managed_ids] == unmanaged_connections[app],
                            "reconciliation changed, deleted or kept stale unmarked/marked Seerr connections")

            if "authentication" in selected:
                copy_text("secrets/RADARR_API_KEY", keys["sonarr"] + "\n")
                reconcile_seerr(failure=True, periodic=True)
                require({app: seerr_api("/settings/" + app) for app in ("radarr", "sonarr")} == seerr_connections, "wrong Arr credential changed native Seerr connections")
                copy_text("secrets/RADARR_API_KEY", keys["radarr"] + "\n")
                reconcile_seerr(periodic=True)  # No bootstrap Secret mount or authority.
                require(verify_seerr() == seerr_baseline, "second reconcile changed native Seerr connection identities/state")

                # Pause the real Seerr API only long enough for a producer-derived
                # holder to acquire its kernel lock, then freeze that helper. The
                # native API runs normally while the other entry point is waiting:
                # it must not repair genuine settings drift until the holder exits.
                drift_policy = deepcopy(policy)
                drift_policy["seerr"]["applicationUrl"] = "https://serialized.fixture.invalid"
                copy_text("seerr-drift-inputs/seerr.json", json.dumps(drift_policy))
                copy_text("seerr-drift-inputs/seerr.mjs", cm["seerr.mjs"])
                for name in seerr_keys:
                    copy_text("seerr-failure-secrets/" + name, (keys["sonarr"] if name == "RADARR_API_KEY" else runtime[name]) + "\n")



                def wait_helper(container, failure=False, periodic=False):
                    status = int(docker("wait", container, timeout=(periodic_job if periodic else seerr_job)["activeDeadlineSeconds"]))
                    require_application_exit(status, failure, "serialized native helper")

                for failed_holder in (False, True):
                    before = seerr_api("/settings/main")
                    connections_before = {app: seerr_api("/settings/" + app) for app in ("radarr", "sonarr")}
                    require(before["applicationUrl"] != drift_policy["seerr"]["applicationUrl"], "serialized fixture requires genuine settings drift")
                    docker("pause", containers["seerr"])
                    holder = reconcile_seerr(periodic=failed_holder, detached=True,
                                             secrets_name="seerr-failure-secrets" if failed_holder else "secrets")
                    deadline = time.monotonic() + 10
                    while not lock_held():
                        require(time.monotonic() < deadline, "native helper did not acquire the shared coordination lock")
                        time.sleep(0.05)
                    docker("pause", holder)
                    docker("unpause", containers["seerr"])
                    waiter = reconcile_seerr(periodic=not failed_holder, detached=True, inputs_name="seerr-drift-inputs")
                    waiter_pid = docker("inspect", "--format", "{{.State.Pid}}", waiter)
                    require(waiter_pid.isdigit() and int(waiter_pid) > 0, "native contender has no daemon-host PID")
                    # Establish that the contender has opened the actual lock
                    # inode before observing native state, not merely been launched.
                    deadline = time.monotonic() + 10
                    while True:
                        waiting = docker("exec", lock_observer, "node", "-e", '''const fs = require('node:fs');
const pid = process.argv[1];
const inode = String(fs.statSync('/coordination/seerr.lock', {bigint: true}).ino);
const queued = fs.readFileSync('/proc/locks', 'utf8').split('\\n').some(line => {
  const row = line.trim().split(/\\s+/);
  return row[1] === '->' && row[2] === 'FLOCK' && row[5] === pid &&
    row[6].split(':').at(-1) === inode;
});
console.log(queued);''', waiter_pid)
                        if waiting == "true":
                            break
                        require(time.monotonic() < deadline, "native contender did not block on the shared coordination inode")
                        time.sleep(0.05)
                    for _ in range(3):
                        require(seerr_api("/settings/main") == before, "waiting entry point changed native Seerr settings while lock held")
                        require({app: seerr_api("/settings/" + app) for app in ("radarr", "sonarr")} == connections_before, "waiting entry point changed native Seerr connections while lock held")
                        require(lock_held(), "paused native helper lost its process-owned lock")
                        time.sleep(0.1)
                    docker("unpause", holder)
                    wait_helper(holder, failure=failed_holder, periodic=failed_holder)
                    wait_helper(waiter, periodic=not failed_holder)
                    require(not lock_held(), "helper exit left the shared coordination lock held")
                    require(seerr_api("/settings/main")["applicationUrl"] == drift_policy["seerr"]["applicationUrl"], "waiting native entry point did not reconcile drift after holder exit")
                    require(verify_seerr() == seerr_baseline, "serialized reconciliation replaced native connection identities/state")
                    reconcile_seerr(periodic=True)
                    require(seerr_api("/settings/main")["applicationUrl"] == policy["seerr"]["applicationUrl"], "ordinary periodic reconciliation did not restore declared settings")
                    require(verify_seerr() == seerr_baseline, "post-contention reconciliation lost native idempotence")

            if "recovery" in selected:
                # The fresh-state and security-negative cases above remain on the
                # selected image. Use a separate owned directory for the historical
                # real application, with its own frozen GET-write helper.
                def stop_seerr():
                    docker("stop", "--time", "60", containers["seerr"], timeout=90)
                    stopped = json.loads(docker("inspect", containers["seerr"]))[0]["State"]
                    require(stopped["Status"] == "exited" and not stopped["OOMKilled"] and stopped["ExitCode"] != 137,
                            "Seerr did not stop without forced kill before cold state capture/restore")
                    docker("rm", "-v", containers["seerr"])

                stop_seerr()
                docker("exec", keeper, "/lsiopy/bin/python", "-c", '''import os
os.mkdir('/fixture/seerr-upgrade', 0o700)
os.chown('/fixture/seerr-upgrade', 1000, 1000)''')
                copy_text("seerr-upgrade/anime-list.xml", '<anime-list><anime anidbid="1"/></anime-list>\n')
                start("seerr", 5055, image=old_seerr["image"], state="seerr-upgrade")
                old_public = ready(request, ports["seerr"], "/api/v1/settings/public")
                require(old_public["initialized"] is False and old_public["mediaServerType"] == 4,
                        "historical Seerr fixture was not pristine")
                copy_text("seerr-inputs/seerr.mjs", old_helper)
                # The historical helper reads retained settings during first-owner
                # delivery; mount the historical directory, not the fresh fixture.
                secret_server = start_secret_server()
                secret_ready()
                reconcile_seerr(initial=True, state_name="seerr-upgrade")
                docker("rm", "-f", "-v", secret_server)
                claimed_owner = seerr_api("/auth/me")
                require(claimed_owner["id"] == 1 and claimed_owner["jellyfinUsername"] == administrator,
                        "historical initial delivery did not claim the provisioned Jellyfin owner")
                old_managed = verify_seerr()
                for app in ("radarr", "sonarr"):
                    template = {key: value for key, value in old_managed[app].items() if key != "id"}
                    seerr_write("/settings/" + app, "POST", {**template, "name": "UI-owned recovery " + app, "isDefault": False})

                def recovery_snapshot():
                    denied(lambda: request(ports["seerr"], "/api/v1/auth/me"))
                    denied(lambda: seerr_native_login(docker, keeper, ports["seerr"],
                                                      administrator, "wrong-" + owner_password))
                    return {
                        "owner": seerr_native_login(docker, keeper, ports["seerr"], administrator, owner_password),
                        "managed": verify_seerr(),
                        "connections": {app: seerr_api("/settings/" + app) for app in ("radarr", "sonarr")},
                        "libraries": sorted(
                            ({key: item[key] for key in ("id", "name", "type", "enabled")}
                             for item in seerr_api("/settings/jellyfin")["libraries"]), key=lambda item: item["id"]),
                        "applicationUrl": seerr_api("/settings/main")["applicationUrl"],
                        "media": {item["tmdbId"]: item["jellyfinMediaId"]
                                  for item in seerr_api("/media?take=" + str(movie_batch))["results"]},
                    }

                old_state = recovery_snapshot()
                require(old_state["media"] == movie_ids, "historical Seerr did not persist every native Jellyfin fixture movie")
                reconcile_seerr(periodic=True, state_name="seerr-upgrade")
                require(recovery_snapshot() == old_state, "historical helper was not idempotent before upgrade")
                stop_seerr()
                # tar records original ownership/modes as well as SQLite, settings,
                # sessions and sidecars. No writer is running during either copy.
                backup_digest = docker("exec", keeper, "/lsiopy/bin/python", "-c", '''import hashlib, tarfile
from pathlib import Path
backup = Path('/fixture/seerr-upgrade-backup.tar')
with tarfile.open(backup, 'w') as archive:
    archive.add('/fixture/seerr-upgrade', arcname='seerr-upgrade')
backup.chmod(0o600)
with backup.open('rb') as stream:
    print(hashlib.file_digest(stream, 'sha256').hexdigest())''')
                copy_text("seerr-inputs/seerr.mjs", cm["seerr.mjs"])
                start("seerr", 5055, image=apps["seerr"]["image"], state="seerr-upgrade")
                ready(request, ports["seerr"], "/api/v1/settings/public")
                require(recovery_snapshot() == old_state, "selected Seerr lost retained state or native login before reconciliation")
                reconcile_seerr(state_name="seerr-upgrade")
                require(recovery_snapshot() == old_state, "paired new helper changed retained native state")
                library_state = seerr_api("/settings/jellyfin")["libraries"]
                for _ in range(2):
                    seerr_api("/settings/jellyfin/library")
                    require(seerr_api("/settings/jellyfin")["libraries"] == library_state,
                            "new Seerr library GET changed retained selection")
                reconcile_seerr(periodic=True, state_name="seerr-upgrade")
                require(recovery_snapshot() == old_state, "paired new helper lost retained-state idempotence")
                stop_seerr()
                # Never run the old image against the new-touched database. Replace
                # the entire stopped directory from the untouched cold archive first.
                docker("exec", keeper, "/lsiopy/bin/python", "-c", '''import hashlib, shutil, sys, tarfile
from pathlib import Path
backup = Path('/fixture/seerr-upgrade-backup.tar')
with backup.open('rb') as stream:
    if hashlib.file_digest(stream, 'sha256').hexdigest() != sys.argv[1]:
        raise SystemExit('Seerr cold backup digest mismatch')
shutil.rmtree('/fixture/seerr-upgrade')
with tarfile.open(backup) as archive:
    archive.extractall('/fixture', filter='fully_trusted')
''', backup_digest)
                copy_text("seerr-inputs/seerr.mjs", old_helper)
                start("seerr", 5055, image=old_seerr["image"], state="seerr-upgrade")
                ready(request, ports["seerr"], "/api/v1/settings/public")
                require(recovery_snapshot() == old_state, "old image plus cold backup did not recover native state/login")
                reconcile_seerr(periodic=True, state_name="seerr-upgrade")
                require(recovery_snapshot() == old_state, "restored historical helper changed recovered native state")
                print("media-live-acceptance: Seerr retained-state upgrade and cold-backup restore passed " +
                      json.dumps({"baseline": "90920bac376c6640478c1c45feaf6afa2c1c3900",
                                  "oldImage": old_seerr["image"], "newImage": apps["seerr"]["image"]}, sort_keys=True))

                # Household imports change the library used by the recovery proof.
                # Return to the original selected instance before adding them.
                stop_seerr()
                copy_text("seerr-inputs/seerr.mjs", cm["seerr.mjs"])
                start("seerr", 5055)
                ready(request, ports["seerr"], "/api/v1/settings/public")
                require(verify_seerr() == seerr_baseline, "household requests lost the original Seerr targets")

            if "playback" not in selected:
                return

            # The explicit household requests below may trigger searches. Keep
            # them after the checks that reconciliation alone never does so.
            user_token, requested = request_media(
                ports, request, api, owner_token, seerr_api, seerr_write, policy, require, denied)

            def completed_scan(previous=None):
                deadline = time.monotonic() + 180
                while time.monotonic() < deadline:
                    task = one(jellyfin("/ScheduledTasks", key=owner_token), "Key", "RefreshLibrary")
                    result = task.get("LastExecutionResult") or {}
                    if (task["State"] == "Idle" and result.get("Status") == "Completed"
                            and result["EndTimeUtc"] != previous):
                        return task
                    time.sleep(2)
                raise AssertionError("Jellyfin library scan did not finish before import")

            def import_download(app, title, scan, files):
                before = completed_scan()
                record = requested[app]
                desired = policy["arr"][app]["standard"]
                require(record["path"].startswith(desired["root"] + "/"),
                        app + " selected the wrong library")
                require(not api(app, files), app + " request already has an imported file")
                # Both importers reject samples and files with no audio track.
                # A static frame per second and silent AAC keep direct play small.
                source = f"/data/{app}.mp4"
                color = "blue" if app == "radarr" else "green"
                run("encode-" + app, apps["jellyfin"]["image"], *mount("data", "/data"),
                    "--entrypoint", "/usr/lib/jellyfin-ffmpeg/ffmpeg",
                    argv=("-nostdin", "-f", "lavfi", "-i", f"color=c={color}:s=1920x1080:r=1:d=610",
                          "-f", "lavfi", "-i", "anullsrc=r=16000:cl=mono:d=610", "-c:a", "aac",
                          "-c:v", "libx264", "-preset", "ultrafast", "-threads", "2", source))
                # Substitute only the provider payload. SAB's native directory
                # and permission code runs as the real service user.
                release = title + ".1080p.WEB-DL.H264-Homelab"
                directory = f'{sab_config["misc"]["complete_dir"]}/{desired["category"]}/{release}'
                digest = docker("exec", containers["sabnzbd"], "/command/s6-setuidgid", "abc",
                                "/lsiopy/bin/python", "-c", '''
import hashlib, shutil, sys
from pathlib import Path
sys.path.insert(0, "/app/sabnzbd")
import sabnzbd.cfg
from sabnzbd.filesystem import create_all_dirs, set_permissions
source, directory, permissions, gid = sys.argv[1:]
sabnzbd.cfg.permissions.set(permissions)
assert create_all_dirs(directory, apply_permissions=True)
video = Path(directory) / (Path(directory).name + ".mp4")
shutil.copyfile(source, video)
set_permissions(directory)
assert video.stat().st_gid == int(gid) and video.stat().st_mode & 0o777 == 0o660
print(hashlib.sha256(video.read_bytes()).hexdigest())
''', source, directory, str(sab_config["misc"]["permissions"]), str(media_gid))
                command_id = api(app, "/command", "POST", {"name": scan, "path": directory})["id"]
                deadline = time.monotonic() + 120
                while time.monotonic() < deadline:
                    status = api(app, "/command/" + str(command_id))["status"]
                    require(status not in ("failed", "aborted", "cancelled"), app + " rejected import")
                    if status == "completed":
                        break
                    time.sleep(1)
                else:
                    raise AssertionError(app + " import timed out")
                imported = api(app, files)
                require(len(imported) == 1, app + " did not import the requested file")
                path = imported[0]["path"]
                require(path.startswith(record["path"] + "/"), app + " imported outside requested directory")
                path = "/media/" + path.removeprefix("/data/library/")
                deadline = time.monotonic() + 180
                while time.monotonic() < deadline:
                    items = jellyfin("/Items?Recursive=true&Fields=Path&IncludeItemTypes=Movie,Episode",
                                     key=owner_token)["Items"]
                    if any(item.get("Path") == path for item in items):
                        break
                    time.sleep(2)
                else:
                    raise AssertionError("automatic discovery missed " + app + " import")
                after = one(jellyfin("/ScheduledTasks", key=owner_token), "Key", "RefreshLibrary")
                require(after["State"] == "Idle" and
                        after["LastExecutionResult"]["EndTimeUtc"] == before["LastExecutionResult"]["EndTimeUtc"],
                        "a full library scan overlapped import; watcher-only discovery was not proven")
                return one(items, "Path", path)["Id"], digest

            # Exercise the repaired watcher before any scheduled recovery.
            movie = import_download("radarr", "Fixture.Harbor.2024", "DownloadedMoviesScan",
                                    "/moviefile?movieId=" + str(requested["radarr"]["id"]))

            # Jellyfin 12.1 skips completely empty roots. Prove that its own
            # periodic scan picks up the first episode, then restore the normal
            # schedule so a scan cannot stand in for either import watcher.
            cold = completed_scan()
            trigger_path = f"/ScheduledTasks/{cold['Id']}/Triggers"
            interval = one(cold["Triggers"], "Type", "IntervalTrigger")
            docker("exec", keeper, "/lsiopy/bin/python", "-c", '''
import os, shutil, sys
series = "/fixture/data/library/tv/Scan Fixture"
os.mkdir(series, 0o750)
os.chown(series, 0, int(sys.argv[1]))
episode = series + "/Scan Fixture S01E01.mp4"
shutil.copyfile("/fixture/data/library/movies-ui/Fixture.mp4", episode)
os.chown(episode, 0, int(sys.argv[1]))
os.chmod(episode, 0o660)
''', str(media_gid))
            jellyfin(trigger_path, "POST", [{**interval, "IntervalTicks": 10_000_000}], key=owner_token)
            completed_scan(cold["LastExecutionResult"]["EndTimeUtc"])
            jellyfin(trigger_path, "POST", cold["Triggers"], key=owner_token)
            episodes = jellyfin("/Items?Recursive=true&Fields=Path&IncludeItemTypes=Episode", key=owner_token)
            one(episodes["Items"], "Path", "/media/tv/Scan Fixture/Scan Fixture S01E01.mp4")

            episode = import_download("sonarr", "Fixture.Valley.S01E01", "DownloadedEpisodesScan",
                                      "/episodefile?seriesId=" + str(requested["sonarr"]["id"]))

            def check_playback():
                visible = request(ports["jellyfin"], "/Items?Recursive=true&IncludeItemTypes=Movie,Episode",
                                  jellyfin=True, key=user_token, device="household")["Items"]
                for kind, (item_id, digest) in (("Movie", movie), ("Episode", episode)):
                    require(one(visible, "Id", item_id)["Type"] == kind, "wrong household media type")
                    content = request(ports["jellyfin"], f"/Videos/{item_id}/stream.mp4?Static=true",
                                      jellyfin=True, key=user_token, device="household", binary=True)
                    require(hashlib.sha256(content).hexdigest() == digest, kind + " playback differs from download")

            check_playback()
            docker("restart", containers["jellyfin"])
            ready(request, ports["jellyfin"], "/Users/Public")
            configure_libraries("repeat")
            reconcile_configarr(periodic=True, fetch=False)
            reconcile_seerr(periodic=True)
            require(verify_seerr() == seerr_baseline, "reconciliation changed request targets")
            check_playback()
            print("media-live-acceptance: household movie and episode imported, discovered and streamed before and after restart")
        finally:
            # Register resources before creation; exhaust cleanup even on timeout.
            first_error = sys.exc_info()[1]
            errors = []
            resources = [("container", name, True) for name in reversed(owned_containers)]
            resources += [("network", network, network_created), ("network", source_network, source_network_created),
                          ("volume", volume, volume_created)]
            for kind, name, attempted in resources:
                if not attempted:
                    continue
                try:
                    inspected = subprocess.run([*docker_prefix, kind, "inspect", name], capture_output=True, timeout=30, env=docker_env)
                    if inspected.returncode == 0:
                        removal = [*docker_prefix, "rm", "-f", "-v", name] if kind == "container" else [*docker_prefix, kind, "rm", name]
                        removed = subprocess.run(removal, capture_output=True, timeout=30, env=docker_env)
                        if removed.returncode:
                            errors.append("owned " + kind + " cleanup failed")
                except (OSError, subprocess.TimeoutExpired):
                    errors.append("owned " + kind + " cleanup timed out/unavailable")
            try:
                remaining = docker("container", "ls", "--all", "--filter", "name=" + network + "-", "--format", "{{.Names}}")
                require(not remaining, "owned containers remain after cleanup")
                for kind, name in (("network", network), ("network", source_network), ("volume", volume)):
                    remaining = docker(kind, "ls", "--filter", "name=" + name, "--format", "{{.Name}}")
                    require(name not in remaining.splitlines(), "owned " + kind + " remains after cleanup")
            except (AssertionError, OSError, subprocess.TimeoutExpired) as error:
                errors.append(str(error) if isinstance(error, AssertionError) else type(error).__name__)
            if errors:
                first = failure_label(first_error) + "; " if first_error else ""
                raise AssertionError(first + "; ".join(errors))
            if first_error is None:
                print(f"media-live-acceptance: {args.scenario or 'all scenarios'} and owned cleanup passed ({args.platform})")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        # Never print API URLs, response bodies, uncontrolled messages or locals.
        print("media-live-acceptance: " + failure_label(error), file=sys.stderr)
        sys.exit(1)
