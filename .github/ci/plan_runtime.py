"""Resolve runtime evidence, execute a lone eligible VM here, dispatch other misses."""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import quote

from evidence import load, lookup

CACHE = 'https://dvicory-homelab.cachix.org'


def nix(*args):
    return json.loads(subprocess.check_output(['nix', *args]))


def foreign_hits(proofs):
    # An unavailable cross-evaluation is a miss, never evidence for skipping a job.
    try:
        platforms = nix('eval', '--json', '--max-jobs', '0', '--builders', '', '.#hostedCiArtifacts',
                        '--apply', '''platforms: builtins.mapAttrs (_: p: builtins.listToAttrs
                          (map (e: { name = e.name; value = p.checks.${e.name}; }) p.inventory.runtime))
                          (builtins.removeAttrs platforms ["x86_64-linux"])''')
    except subprocess.CalledProcessError:
        print("Evaluating remaining runtime checks on native runners.", file=sys.stderr)
        return []
    hits = []
    for system, checks in platforms.items():
        for name, artifact in checks.items():
            declaration = dict(role='build', system=system, group='runtime', check=name, artifact=artifact)
            if lookup(proofs, declaration):
                hits.append(declaration)
    return hits


def substitute(entry):
    artifact = entry['artifact']
    paths = list(artifact['outputs'].values())
    # Verify the root on Homelab Cachix, then let Nix resolve its references
    # across the configured signed stores. A Cachix-only copy can miss e.g.
    # Bash from cache.nixos.org even when the VM result is available.
    if not paths or subprocess.run(['nix', 'store', 'verify', '--store', CACHE, '--no-contents',
                                    '--sigs-needed', '1', *paths]).returncode:
        return None
    built = subprocess.run(['nix', 'build', '--no-link', '--json', '--max-jobs', '0', '--builders', '',
                            '--option', 'require-sigs', 'true', artifact['drvPath'] + '^*'], stdout=subprocess.PIPE)
    if built.returncode or subprocess.run(['nix', 'store', 'verify', '--sigs-needed', '1', *paths]).returncode:
        return None
    return json.loads(built.stdout)


def plan(projection, proofs):
    checks = []
    for entry in projection['checks']:
        hit = lookup(proofs, dict(role='build', system='x86_64-linux', group='runtime',
                                  check=entry['name'], artifact=entry['artifact']))
        if hit:
            entry.update(build=hit['build'], reusedFrom=hit['reusedFrom'])
        else:
            checks.append(entry)
    with ThreadPoolExecutor(max_workers=4) as pool:
        for entry, build in zip(checks, pool.map(substitute, checks)):
            if build is not None:
                entry['build'] = build
    misses = [entry for entry in checks if 'build' not in entry]
    # Preserve one VM per worker. Containers and Rewind need dedicated setup.
    if len(misses) == 1:
        entry = misses[0]
        req = entry['requirements']
        if (req['kvm'] and not req['uidRange'] and not req['cgroups'] and not entry['rewind']
                and os.access('/dev/kvm', os.R_OK | os.W_OK)):
            print("Executing single VM on the runtime planner:", entry['name'], flush=True)
            entry['build'] = nix('build', '--no-link', '--json', '-L', '--max-jobs', '1',
                                 entry['artifact']['drvPath'] + '^*')
            return []
    rank = {name: i for i, name in enumerate(projection['priority'])}
    misses.sort(key=lambda entry: rank.get(entry['name'], len(rank)))
    backends = {}
    if any(entry['rewind'] for entry in misses):
        # Only a vendor qualified and published on main may replace a cold
        # QEMU run. The executor identifies its own vendor, not the planner's.
        try:
            bundles = nix('eval', '--json', '.#hostedRewind', '--apply', 'builtins.mapAttrs (_: p: p.qualified.outputs.out)')
            for vendor, path in bundles.items():
                if not subprocess.run(['nix', 'store', 'verify', '--store', CACHE, '--no-contents',
                                       '--sigs-needed', '1', path]).returncode:
                    backends[vendor] = nix('eval', '--json', f'.#hostedRewind.{vendor}.tests')
        except subprocess.CalledProcessError:
            print("Optional Rewind evaluation failed; keeping QEMU for unavailable variants.", file=sys.stderr)
    rows = []
    for entry in misses:
        name = entry['name']
        entry['alternatives'] = {vendor: tests[name] for vendor, tests in backends.items()} if entry['rewind'] else {}
        rows.append(dict(system='x86_64-linux', group='runtime', check=name, artifact=quote(name, safe=''),
                         requirements=entry['requirements'], vendors=list(entry['alternatives'])))
    return rows


if __name__ == '__main__':
    projection = nix('eval', '--json', '.#hostedRuntime')
    rows = plan(projection, load(Path(sys.argv[1])))
    reused = sum('reusedFrom' in entry for entry in projection['checks'])
    print(f"Verified {reused} main results; {len(projection['checks']) - len(rows) - reused} realized here; scheduling {len(rows)} misses")
    (Path(sys.argv[1]) / 'runtime-plan.json').write_text(json.dumps(projection))
    with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
        print('matrix=' + json.dumps({'include': rows}), file=output)
        print('dispatch=' + json.dumps(bool(rows)), file=output)
