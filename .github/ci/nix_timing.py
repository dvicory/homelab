"""Time Nix activities and optionally record realized evaluation inputs."""

import heapq
import json
import os
import re
import resource
from pathlib import Path
import subprocess
import sys
from time import monotonic

# nix/util/logging.hh: actBuild, actSubstitute. Neither cache queries nor
# nested actCopyPath events are separate substitutions. Stops imply no success.
KINDS = {105: "Build", 108: "Substitution"}
TOP = 10
STORE_PATH = re.compile(r"/nix/store/[0-9abcdfghijklmnpqrsvwxyz]{32}-[A-Za-z0-9+._?=-]{1,211}")


def consume(lines, stderr, clock=monotonic, builds=None, substitutions=None, sample=None):
    active = {}
    counts = dict.fromkeys(KINDS, 0)
    slowest = {kind: [] for kind in KINDS}
    for line in lines:
        event = None
        if line.startswith("@nix "):
            try:
                event = json.loads(line[5:])
            except json.JSONDecodeError:
                pass
        if not isinstance(event, dict):
            stderr.write(line)  # e.g. /usr/bin/time or a non-JSON diagnostic
            continue

        action = event.get("action")
        kind = event.get("type")
        ident = event.get("id")
        fields = event.get("fields", [])
        if not isinstance(fields, list) or not fields or not isinstance(fields[0], str):
            fields = []
        if action == "start":
            if type(kind) is int and kind in KINDS and type(ident) is int and fields:
                path = fields[0] if STORE_PATH.fullmatch(fields[0]) else "(unknown path)"
                active[ident] = (clock(), kind, path)
            text, level = event.get("text"), event.get("level", 3)
            if isinstance(text, str) and text and isinstance(level, int) and level <= 3:
                print(text + "...", file=stderr)
        elif action == "stop" and type(ident) is int and ident in active:
            start, kind, path = active.pop(ident)
            if builds is not None and kind == 105 and path.endswith(".drv"):
                builds.add(path)
            if substitutions is not None and kind == 108 and STORE_PATH.fullmatch(path) and not path.endswith(".drv"):
                substitutions.add(path)
            counts[kind] += 1
            elapsed = clock() - start
            name = os.path.basename(path)
            if sample is not None:
                field = "buildSeconds" if kind == 105 else "substitutionSeconds"
                sample[field] = sample.get(field, 0) + elapsed
            if sample is not None and kind == 105 and name.endswith(".drv"):
                sample["drvs"].append((name, round(elapsed, 3)))
            heapq.heappush(slowest[kind], (elapsed, name))
            if len(slowest[kind]) > TOP:
                heapq.heappop(slowest[kind])
        elif action == "msg" and isinstance(event.get("msg"), str):
            print(event["msg"], file=stderr)
        elif action == "result" and kind in (101, 107) and type(ident) is int and fields:
            # Keep interleaved build and post-build logs attributable on stderr.
            name = os.path.basename(active[ident][2])[33:] if ident in active else ""
            for part in fields[0].splitlines():
                print(f"{name or 'nix'}> {part}", file=stderr)

    rows = []
    for kind, label in KINDS.items():
        rows.append(f"{label} activities: {counts[kind]} timed")
        for seconds, path in sorted(slowest[kind], reverse=True):
            rows.append(f"- {seconds:.2f}s `{path}`")
        rows.append("")
    if active:
        rows.append(f"Unfinished activities: {len(active)}")
    if sample is not None:
        sample.update(built=counts[105], substituted=counts[108])
        for field in ("buildSeconds", "substitutionSeconds"):
            sample[field] = round(sample.get(field, 0), 3)
    return "\n".join(rows)


def realized_outputs(builds):
    if not builds:
        return []
    # Query only output paths, never derivation environments. A declared
    # output must also be valid locally and belong to an observed build.
    declared = subprocess.check_output(
        ["nix-store", "--query", "--outputs", *sorted(builds)], text=True
    ).splitlines()
    outputs = {p for p in declared if STORE_PATH.fullmatch(p) and not p.endswith(".drv")}
    if not outputs:
        return []
    info = json.loads(subprocess.check_output(["nix", "path-info", "--offline", "--json", *outputs]))
    return sorted(p for p in outputs if info.get(p) and info[p].get("deriver") in builds)


def homelab_inputs(substitutions):
    # A warm IFD may never build. Keep only observed, locally realized
    # Homelab outputs; don't mirror nixpkgs, cache probes or flake sources.
    paths = [p for p in substitutions if os.path.lexists(p)]
    if not paths:
        return set()
    info = json.loads(subprocess.check_output(
        ["nix", "path-info", "--offline", "--json", "--stdin"], input="\n".join(paths) + "\n", text=True
    ))
    return {p for p in paths if info.get(p) and info[p].get("deriver")
            and any(sig.startswith(("dvicory-homelab.cachix.org-1:", "homelab-r2-1:"))
                    for sig in info[p].get("signatures", []))}


def run(args):
    i = args.index("nix") + 1
    command = args[i]
    builds = set() if command == "eval" and os.getenv("RECORD_EVALUATION_PATHS") == "true" else None
    substitutions = set() if builds is not None and os.getenv("HOMELAB_BINARY_CACHE") else None
    args[i:i] = ["--log-format", "internal-json"]
    start = monotonic()
    # Inherit stdout directly: callers consume the exact --json build result.
    sample = {"drvs": []} if os.getenv("NIX_SAMPLE") else None
    with subprocess.Popen(args, stderr=subprocess.PIPE, text=True, errors="replace") as proc:
        report = consume(proc.stderr, sys.stderr, builds=builds, substitutions=substitutions, sample=sample)
        status = proc.wait()
    if sample is not None:
        try:
            if command == "eval":
                rss = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
                sample.update(evaluation=round(monotonic() - start, 3),
                              memory=round(rss / (1048576 if sys.platform == "darwin" else 1024), 1),
                              base=os.getenv("PR_BASE"), cold=not os.getenv("PROOF_DIGEST"))
            # One append per command; two check workers may finish together.
            with open(os.environ["NIX_SAMPLE"], "ab", buffering=0) as out:
                out.write(json.dumps(sample).encode() + b"\n")
        except OSError:
            print("Could not save optional Nix activity sample.", file=sys.stderr)
    if status == 0 and builds is not None:
        try:
            paths = realized_outputs(builds)
            if substitutions:
                paths = sorted(set(paths) | homelab_inputs(substitutions))
            (Path(os.environ["RUNNER_TEMP"]) / "evaluation-paths").write_text(
                "".join(path + "\n" for path in paths)
            )
        except subprocess.CalledProcessError:
            print("Could not resolve evaluation outputs; skipping cache hints.", file=sys.stderr)
    if (summary := os.getenv("GITHUB_STEP_SUMMARY")) and not (sample and command == "build" and not os.getenv("CHECK")):
        try:
            with open(summary, "a", encoding="utf-8") as out:
                print(f"\n### Nix {command} · {monotonic() - start:.2f}s · exit {status}\n", file=out)
                print(f"Slowest {TOP} per activity type (wall time; may overlap)\n\n{report}\n", file=out)
        except OSError as error:
            print(f"Could not append Nix timings: {error}", file=sys.stderr)
    return status if status >= 0 else 128 - status


if __name__ == "__main__":
    sys.exit(run(sys.argv[1:]))
