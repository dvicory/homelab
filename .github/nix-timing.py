"""Run [ /usr/bin/time -p ] nix build ... with activity timings on GitHub Actions."""

import heapq
import json
import os
import re
import subprocess
import sys
from time import monotonic

# nix/util/logging.hh: actBuild, actSubstitute. Neither cache queries nor
# nested actCopyPath events are separate substitutions. Stops imply no success.
KINDS = {105: "Build", 108: "Substitution"}
TOP = 10


def consume(lines, stderr, clock=monotonic):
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
        if action == "start":
            if kind in KINDS and fields:
                path = os.path.basename(fields[0])
                if not re.fullmatch(r"[a-z0-9]{32}-[A-Za-z0-9+._?=-]{1,211}", path):
                    path = "(unknown path)"
                active[ident] = (clock(), kind, path)
            if event.get("text") and event.get("level", 3) <= 3:
                print(event["text"] + "...", file=stderr)
        elif action == "stop" and ident in active:
            start, kind, path = active.pop(ident)
            counts[kind] += 1
            heapq.heappush(slowest[kind], (clock() - start, path))
            if len(slowest[kind]) > TOP:
                heapq.heappop(slowest[kind])
        elif action == "msg":
            print(event["msg"], file=stderr)
        elif action == "result" and kind in (101, 107) and fields:
            # Keep interleaved build and post-build logs attributable on stderr.
            name = active[ident][2][33:] if ident in active else ""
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
    return "\n".join(rows)


def run(args):
    i = args.index("nix") + 1
    args[i:i] = ["--log-format", "internal-json"]
    start = monotonic()
    # Inherit stdout directly: callers consume the exact --json build result.
    with subprocess.Popen(args, stderr=subprocess.PIPE, text=True, errors="replace") as proc:
        report = consume(proc.stderr, sys.stderr)
        status = proc.wait()
    if summary := os.getenv("GITHUB_STEP_SUMMARY"):
        try:
            with open(summary, "a", encoding="utf-8") as out:
                print(f"\n### Nix build · {monotonic() - start:.2f}s · exit {status}\n", file=out)
                print(f"Slowest {TOP} per activity type (wall time; may overlap)\n\n{report}\n", file=out)
        except OSError as error:
            print(f"Could not append Nix timings: {error}", file=sys.stderr)
    return status if status >= 0 else 128 - status


def self_test():
    from io import StringIO

    path = "/nix/store/" + "a" * 32 + "-example"
    events = [
        {"action": "start", "type": 105, "id": 1, "fields": [path + ".drv", "", 1, 1]},
        {"action": "start", "type": 108, "id": 2, "fields": [path, "private-url"]},
        {"action": "start", "type": 100, "id": 3, "fields": [path]},
        {"action": "stop", "id": 3},
        {"action": "result", "type": 101, "id": 1, "fields": ["build log"]},
        {"action": "stop", "id": 2},
        {"action": "msg", "level": 0, "msg": "failure"},
        {"action": "stop", "id": 1},
    ]
    stderr = StringIO()
    lines = ["@nix " + json.dumps(event) for event in events] + ["real 5\n"]
    report = consume(lines, stderr, iter([0, 1, 3, 5]).__next__)
    assert stderr.getvalue() == "example.drv> build log\nfailure\nreal 5\n"
    name = os.path.basename(path)
    assert f"Build activities: 1 timed\n- 5.00s `{name}.drv`" in report
    assert f"Substitution activities: 1 timed\n- 2.00s `{name}`" in report
    assert not any(text in report for text in ("private-url", "build log", "failure"))


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        self_test()
    else:
        sys.exit(run(sys.argv[1:]))
