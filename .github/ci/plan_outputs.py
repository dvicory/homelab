"""Resolve only the work owned by this worker, using current Nix identities."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import quote

from evidence import load, lookup
from plan_runtime import nix
from verify import matches, runners, shared_checks

X86 = 'x86_64-linux'
DARWIN = 'aarch64-darwin'


def output(**values):
    with open(os.environ['GITHUB_OUTPUT'], 'a') as out:
        for key, value in values.items():
            print(f'{key}={json.dumps(value, separators=(",", ":"))}', file=out)


def group_row(system, group):
    return dict(system=system, group=group, check='', artifact='', requirements={})


def declared(system, categories):
    return [dict(role='build', system=system, group=group, check=name, artifact=artifact)
            for group, members in categories.items() for name, artifact in members.items()]


def resolve_outputs(declarations, proofs):
    bundle = dict(receipts=[], artifacts=declarations, inventories={})
    misses = []
    for declaration in declarations:
        receipt = lookup(proofs, declaration)
        if receipt:
            bundle['receipts'].append(receipt)
        else:
            misses.append(declaration)
    return bundle, misses


def record_builds(bundle, misses, results, bindings):
    for d in misses:
        result = results[d['artifact']['drvPath']]
        receipt = {k: d[k] for k in ('system', 'role', 'group', 'check')}
        receipt.update(build=[result], checks=[], attempt=int(os.environ.get('GITHUB_RUN_ATTEMPT', '1')))
        if d['group'] in ('checks', 'runtime'):
            receipt['checks'] = [dict(name=d['check'], drvPath=result['drvPath'])]
            if d['group'] == 'checks' and d['check'] in bindings:
                receipt['binding'] = Path(result['outputs']['out']).read_text().strip()
            if d['group'] == 'runtime':
                receipt.update(vendor=os.getenv('REWIND_VENDOR', ''), fresh=os.getenv('FRESH_RUNTIME') == 'true')
        bundle['receipts'].append(receipt)


def check_members(system, graph):
    members = declared(system, {'checks': graph['fast']})
    for categories in graph.get('outputs', {}).values():
        members.extend(declared(system, categories))
    return members


def build_outputs(root, system, batch):
    projection = root / 'output-projection.json'
    bindings = ()
    check = os.getenv('CHECK')
    if check:
        if os.getenv('FRESH_RUNTIME') == 'true':
            os.environ['NIX_CONFIG'] = os.getenv('NIX_CONFIG', '') + '\nsubstituters = https://cache.nixos.org'
        vendor = os.getenv('REWIND_VENDOR')
        target = f'.#hostedRewind.{vendor}.tests' if vendor else f'.#hostedCiArtifacts.{system}.checks'
        artifact = nix('eval', '--json', f'{target}.{json.dumps(check)}')
        (root / 'artifact.json').write_text(json.dumps(artifact))
        declarations = declared(system, {batch: {check: artifact}})
    elif batch == 'checks':
        graph = json.loads((root / 'check-projection.json').read_bytes())
        declarations = check_members(system, graph)
        bindings = set(shared_checks(graph['inventory']).values())
    elif projection.exists():
        categories = json.loads(projection.read_bytes())
        declarations = declared(system, categories)
    else:
        target = f'.#hostedCiArtifacts.{system}.outputs'
        declarations = declared(system, nix('eval', '--json', f'{target}.{batch}'))
    bundle, misses = resolve_outputs(declarations, load(root))
    failed = []
    if misses:
        expected = {d['artifact']['drvPath']: d['artifact']['outputs'] for d in misses}
        # A failed multi-installable build doesn't identify which member failed.
        def build(i, path):
            args = ['nix', 'build', '-L', '--json', '--max-jobs', '1',
                    '--out-link', str(root / f'result-{i}'), path + '^*']
            if check:
                args.insert(2, '--keep-going')
            if check or os.getenv('NIX_SAMPLE'):
                args = [sys.executable, str(Path(__file__).with_name('nix_timing.py')), *args]
            result, = json.loads(subprocess.check_output(args))
            if result['drvPath'] != path or result['outputs'] != expected[path]:
                raise ValueError('Nix returned a different derivation or outputs')
            return result

        with ThreadPoolExecutor(max_workers=2) as pool:
            jobs = {path: pool.submit(build, i, path) for i, path in enumerate(sorted(expected))}
        results = {}
        for path, job in jobs.items():
            error = job.exception()
            if error is not None:
                print(f'{path}: {error}', file=sys.stderr)
            else:
                results[path] = job.result()
        for d in misses:
            if d['artifact']['drvPath'] not in results:
                failed.append(d)
                continue
            try:
                record_builds(bundle, [d], results, bindings)
            except (OSError, UnicodeError) as error:
                print(f"{d['check']}: {error}", file=sys.stderr)
                failed.append(d)
        if failed:
            (root / 'failed.json').write_text(json.dumps(failed))
            bundle['artifacts'] = [d for d in declarations if d not in failed]
        (root / 'build.json').write_text(json.dumps(list(results.values())))
    (root / 'groups.json').write_text(json.dumps(bundle))
    if failed:
        raise SystemExit(f'{len(failed)} declared builds failed')


def package_batches():
    return {row['system']: row['group'] for row in json.loads(os.getenv('PACKAGE_GROUPS', '[]'))}


def darwin_plan(groups, graph, builder, proofs, delegated=None):
    bundle = dict(receipts=[], artifacts=[], inventories={})
    rows = []
    transfer = {}
    for name, members in groups.items():
        if name == delegated:
            continue
        if members is None:
            rows.append(group_row(DARWIN, name))
            continue
        declarations = declared(DARWIN, members)
        resolved, misses = resolve_outputs(declarations, proofs)
        if misses:
            # The worker accounts for this whole batch, including hits. If
            # transfer fails it can re-evaluate without duplicating receipts.
            rows.append(group_row(DARWIN, name))
            transfer[name] = dict(members=members, paths=[d['artifact']['drvPath'] for d in misses])
        else:
            bundle['receipts'].extend(resolved['receipts'])
            bundle['artifacts'].extend(resolved['artifacts'])
            if name == 'checks':
                bundle['inventories'][DARWIN] = graph['inventory']
    pending = {r['group'] for r in rows}
    needs_builder = 'darwinConfigurations' in pending
    # Only PRs plan checks here. Share a Mac when the graph is complete or
    # wholly unavailable; keep partial transfers independent.
    if 'checks' in pending and len(pending) > 1 and (
            pending == transfer.keys() or all(m is None for m in groups.values())):
        rows = [group_row(DARWIN, 'checks') | dict(includeOutputs=True, linuxBuilder=needs_builder)]
        if transfer:
            # Match the native prBatch fallback, including fully reused groups.
            # The worker owns their receipts too, but only misses need paths.
            bundle = dict(receipts=[], artifacts=[], inventories={})
            transfer = {'checks': dict(
                members=groups['checks'],
                outputs={name: members for name, members in groups.items() if name != 'checks'},
                paths=[path for batch in transfer.values() for path in batch['paths']],
            )}
    if not needs_builder:
        receipt = lookup(proofs, builder)
        if receipt:
            bundle['receipts'].append(receipt)
            bundle['artifacts'].append(builder)
    if 'checks' in groups:
        # A rerun may switch between transferred, native and fully reused
        # groups. GitHub retains run-scoped artifacts from the old layout.
        bundle['inactiveGroups'] = sorted(groups.keys() - {r['group'] for r in rows})
    return bundle, rows, transfer


def darwin(root):
    proofs = load(root)
    graph = {}
    # Evaluate the builder and discover group names together. Never force
    # Darwin packages just to decide which groups exist.
    topology = nix('eval', '--json', '.#hostedCiArtifacts', '--apply', '''p: {
      builder = p.aarch64-linux.bootstrap.darwinLinuxBuilder;
      groups = builtins.attrNames p.aarch64-darwin.outputs;
    }''')
    groups = dict.fromkeys(topology['groups'])
    target = f'.#hostedCiArtifacts.{DARWIN}'
    # Main and nightly checks evaluate natively for independent cache hints.
    # PRs can use a transferred graph even when no prior receipt exists.
    queries = ['p: { inherit (p) source outputs; }']
    if os.environ['GITHUB_EVENT_NAME'] == 'pull_request':
        groups['checks'] = None
        queries.append('p: { inherit (p) inventory source fast; }')
    for expr in queries:
        try:
            args = ['nix', 'eval', '--json', '--max-jobs', '0', '--builders', '', target, '--apply', expr]
            graph.update(json.loads(subprocess.check_output(
                [sys.executable, str(Path(__file__).with_name('nix_timing.py')), *args])))
        except subprocess.CalledProcessError:
            print('Unresolved Darwin outputs will be evaluated on macOS.', file=sys.stderr)
    groups.update(graph.get('outputs', {}))
    if 'fast' in graph:
        groups['checks'] = {'checks': graph['fast']}
    builder = dict(system='aarch64-linux', role='bootstrap', group='darwinLinuxBuilder', check='',
                   artifact=topology['builder'])
    bundle, rows, transfer = darwin_plan(groups, graph, builder, proofs, package_batches().get(DARWIN))
    if transfer:
        if 'checks' in transfer:
            transfer['checks']['inventory'] = graph['inventory']
        projection = dict(source=graph['source'], batches=transfer)
        (root / 'projection.json').write_text(json.dumps(projection))
    (root / 'groups.json').write_text(json.dumps(bundle))
    bootstrap = builder not in bundle['artifacts']
    if bootstrap:
        (root / 'ci-artifact.json').write_text(json.dumps(builder))
    output(matrix={'include': rows}, dispatch=bool(rows), bootstrap=bootstrap)


def check_row(system, entry):
    if not entry['hosted']:
        raise ValueError(entry['reason'])
    return dict(system=system, group='runtime' if entry['runtime'] else 'checks', check=entry['name'],
                artifact=quote(entry['name'], safe=''), requirements=entry['requirements'])


def partition(plan, event, proofs=(), environments=(), delegated=None):
    rows, applications, reuse = [], [], {}
    for system, platform in plan.items():
        for application in platform['nativeApplications']:
            name = application['name']
            declared = application | {'system': system}
            for proof in proofs:
                prior = proof['results'].get(name)
                if (system == X86 and prior and prior['runner'] in environments
                        and matches(prior, declared, platform['nativeArtifacts'][name], prior['runner'])):
                    reuse[name] = dict(runner=prior['runner'], run=proof['run'])
                    break
            else:
                applications.append(declared)
        if event == 'pull_request' and system == X86:
            continue  # Independent KVM worker resolves its inventory and cache hits.
        priority = {name: i for i, name in enumerate(platform['priority'])}
        for entry in sorted(platform['inventory']['runtime'], key=lambda e: priority.get(e['name'], len(priority))):
            rows.append(check_row(system, entry))
        if event != 'pull_request':
            rows.extend(group_row(system, group) for group in platform['groups']
                        if (system != DARWIN or group == 'checks') and group != (delegated or {}).get(system))
    return rows, applications, reuse


def inventory(root):
    plan = json.loads((root / 'check-inventory.json').read_bytes())
    proofs = load(root)
    rows, apps, reuse = partition(plan, os.environ['GITHUB_EVENT_NAME'], proofs, runners(root), package_batches())
    if check := os.environ.get('CHECK'):
        system, = plan
        rows = [check_row(system, e) for e in plan[system]['inventory']['inventory'] if e['name'] == check]
        apps = [a for a in apps if a['name'] == check]
        if len(rows) + len(apps) != 1:
            raise ValueError('check or application is not uniquely registered for the platform')
    (root / 'reuse.json').write_text(json.dumps(reuse))
    print('Verified native applications:', list(reuse))
    output(matrix={'include': rows}, applications={'include': apps}, build=bool(rows), native=bool(apps))


if __name__ == '__main__':
    root = Path(os.environ['RUNNER_TEMP'])
    if sys.argv[1:] == ['--inventory']:
        inventory(root)
    elif sys.argv[1:] == ['--darwin']:
        darwin(root)
    else:
        build_outputs(root, os.environ['SYSTEM'], os.environ['GROUP'])
