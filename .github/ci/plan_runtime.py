"""Resolve bounded batches independently, then dispatch only the misses."""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import quote

from evidence import failed_runtime, load, lookup

CACHE = os.environ.get('HOMELAB_BINARY_CACHE', 'https://dvicory-homelab.cachix.org')


def nix(*args):
    return json.loads(subprocess.check_output(['nix', *args]))


def substitute(entry):
    artifact = entry['artifact']
    paths = list(artifact['outputs'].values())
    # Check the publishing store's signature first. References may come
    # from other trusted stores, so resolve the closure via Nix.
    if not paths or subprocess.run(['nix', 'store', 'verify', '--store', CACHE, '--no-contents',
                                    '--sigs-needed', '1', *paths]).returncode:
        return None
    built = subprocess.run(['nix', 'build', '--no-link', '--json', '--max-jobs', '0', '--builders', '',
                            '--option', 'require-sigs', 'true', artifact['drvPath'] + '^*'], stdout=subprocess.PIPE)
    if built.returncode or subprocess.run(['nix', 'store', 'verify', '--sigs-needed', '1', *paths]).returncode:
        return None
    return json.loads(built.stdout)


def resolve(entries, proofs):
    checks = []
    for entry in entries:
        declaration = dict(role='build', system='x86_64-linux', group='runtime',
                           check=entry['name'], artifact=entry['artifact'])
        if failed_runtime(proofs, declaration):
            # A signed substitute can predate an observed failure too.
            entry.update(fresh=True, alternatives={})
            continue
        hit = lookup(proofs, declaration)
        if hit:
            entry.update(build=hit['build'], reusedFrom=hit['reusedFrom'])
        else:
            checks.append(entry)
    with ThreadPoolExecutor(max_workers=4) as pool:
        for entry, build in zip(checks, pool.map(substitute, checks)):
            if build is not None:
                entry['build'] = build
    misses = [entry for entry in checks if 'build' not in entry]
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
    for entry in misses:
        entry['alternatives'] = ({vendor: tests[entry['name']] for vendor, tests in backends.items()}
                                 if entry['rewind'] else {})


def join(platform, batches):
    entries = sorted((entry for batch in batches for entry in batch), key=lambda e: e['index'])
    inventory = [entry.pop('inventory') for entry in entries]
    actual = [{k: v for k, v in item.items() if k != 'drvPath'} for item in inventory]
    if (actual != platform['inventory']['runtime'] or
            any(e['index'] != i or e['name'] != item['name'] or e['requirements'] != item['requirements']
                or e['artifact']['drvPath'] != item['drvPath']
                for i, (e, item) in enumerate(zip(entries, inventory)))):
        raise ValueError('runtime batches do not match the independent inventory')
    return dict(checks=entries, inventory=inventory)


def dispatch(entries):
    misses = [e for e in entries if 'build' not in e]
    misses.sort(key=lambda entry: -entry['priority'])
    rows = []
    for entry in misses:
        name = entry['name']
        rows.append(dict(system='x86_64-linux', group='runtime', check=name, artifact=quote(name, safe=''),
                         fresh=entry.get('fresh', False), requirements=entry['requirements'],
                         vendors=list(entry['alternatives'])))
    return rows


def read_batch(index):
    # Count and evaluate in the same flake pass, forcing only this batch.
    return nix('eval', '--json', '.#hostedRuntime', '--apply',
               'p: { count = builtins.length (builtins.attrNames p.batches); '
               f'entries = p.batches."{index}" or []; }}')


def batches(lane, workers, read=read_batch):
    if not 0 <= lane < workers:
        raise ValueError('invalid runtime worker')
    first = read(lane)
    yield first['entries']
    for batch in range(lane + workers, first['count'], workers):
        yield read(batch)['entries']


if __name__ == '__main__':
    if sys.argv[1:] == ['--inventory']:
        print(json.dumps([e['inventory'] for batch in batches(0, 1) for e in batch]))
        sys.exit()
    root = Path(os.environ['RUNNER_TEMP'])
    if sys.argv[1] == '--resolve':
        entries = [e for batch in batches(*map(int, sys.argv[2:])) for e in batch]
        resolve(entries, load(root))
        (root / 'batch.json').write_text(json.dumps(entries))
        rows = dispatch(entries)
        reused = sum('reusedFrom' in entry for entry in entries)
        print(f"Verified {reused} main results; {len(entries) - len(rows) - reused} realized here; scheduling {len(rows)} misses")
        with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
            print('matrix=' + json.dumps({'include': rows}), file=output)
            print('dispatch=' + json.dumps(bool(rows)), file=output)
        sys.exit()
    if sys.argv[1:] != ['--join']:
        raise SystemExit('expected --inventory, --resolve INDEX COUNT, or --join')
    platform = json.loads((root / 'required-plan/check-inventory.json').read_bytes())['x86_64-linux']
    projection = join(platform, (json.loads(p.read_bytes()) for p in (root / 'batches').glob('*/batch.json')))
    (root / 'runtime-plan.json').write_text(json.dumps(projection))
