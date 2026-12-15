"""Resolve only the work owned by this worker, using current Nix identities."""
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import quote

from evidence import load, lookup
from plan_runtime import nix
from verify import matches, runners

X86 = 'x86_64-linux'
DARWIN = 'aarch64-darwin'


def output(**values):
    with open(os.environ['GITHUB_OUTPUT'], 'a') as out:
        for key, value in values.items():
            print(f'{key}={json.dumps(value, separators=(",", ":"))}', file=out)


def group_row(system, group):
    return dict(system=system, group=group, check='', artifact='', requirements={})


def resolve_groups(system, groups, proofs):
    bundle = dict(receipts=[], artifacts=[], inventories={})
    misses = []
    for group, artifact in groups.items():
        declaration = dict(role='build', system=system, group=group, check='', artifact=artifact)
        receipt = lookup(proofs, declaration) if artifact else None
        if receipt:
            bundle['receipts'].append(receipt)
            bundle['artifacts'].append(declaration)
        else:
            misses.append(declaration)
    return bundle, misses


def linux_outputs(root, system):
    groups = nix('eval', '--json', f'.#hostedCiArtifacts.{system}.groups',
                 '--apply', 'g: builtins.removeAttrs g ["checks"]')
    bundle, misses = resolve_groups(system, groups, load(root))
    if misses:
        builds = nix('build', '--json', '--no-link', '--keep-going', '--max-jobs', '2',
                     *(d['artifact']['drvPath'] + '^*' for d in misses))
        for declaration in misses:
            result, = [r for r in builds if r['drvPath'] == declaration['artifact']['drvPath']]
            bundle['artifacts'].append(declaration)
            identity = {k: declaration[k] for k in ('system', 'role', 'group', 'check')}
            bundle['receipts'].append(identity | {'build': [result], 'checks': []})
    (root / 'groups.json').write_text(json.dumps(bundle))


def darwin_plan(groups, graph, builder, proofs):
    bundle, misses = resolve_groups(DARWIN, groups, proofs)
    if any(d['group'] == 'checks' for d in bundle['artifacts']):
        bundle['inventories'][DARWIN] = graph['inventory']
    # A configuration build needs the exported closure, not just a receipt.
    if not any(d['group'] == 'darwinConfigurations' for d in misses):
        receipt = lookup(proofs, builder)
        if receipt:
            bundle['receipts'].append(receipt)
            bundle['artifacts'].append(builder)
    return bundle, [group_row(DARWIN, d['group']) for d in misses]


def darwin(root):
    proofs = load(root)
    graph = {}
    # Evaluate the builder and discover group names together. Never force
    # Darwin packages just to decide which groups exist.
    topology = nix('eval', '--json', '.#hostedCiArtifacts', '--apply', '''p: {
      builder = p.aarch64-linux.bootstrap.darwinLinuxBuilder;
      groups = builtins.attrNames p.aarch64-darwin.groups;
    }''')
    # Independent runs already schedule all other groups via inventory.
    names = topology['groups'] if os.environ['GITHUB_EVENT_NAME'] == 'pull_request' else ['darwinConfigurations']
    groups = dict.fromkeys(names)
    if proofs:
        target = f'.#hostedCiArtifacts.{DARWIN}'
        # Missing signed Helm inputs should not discard independent output hits.
        for expr in ('p: { groups = builtins.removeAttrs p.groups ["checks"]; }',
                     'p: { inherit (p) inventory source; artifact = p.groups.checks; }'):
            try:
                graph.update(nix('eval', '--json', '--max-jobs', '0', '--builders', '', target, '--apply', expr))
            except subprocess.CalledProcessError:
                print('Unresolved Darwin outputs will be evaluated on macOS.', file=sys.stderr)
        groups.update(graph.get('groups', {}))
        if 'artifact' in graph:
            groups['checks'] = graph['artifact']
    builder = dict(system='aarch64-linux', role='bootstrap', group='darwinLinuxBuilder', check='',
                   artifact=topology['builder'])
    bundle, rows = darwin_plan(groups, graph, builder, proofs)
    if 'artifact' in graph and DARWIN not in bundle['inventories']:
        (root / 'projection.json').write_text(json.dumps(graph))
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


def partition(plan, event, proofs=(), native=None, environments=()):
    rows, applications, reuse = [], [], {}
    for system, platform in plan.items():
        for application in platform['nativeApplications']:
            name = application['name']
            declared = application | {'system': system}
            for proof in proofs:
                prior = proof['results'].get(name)
                if (system == X86 and prior and prior['runner'] in environments
                        and matches(prior, declared, native[name], prior['runner'])):
                    reuse[name] = dict(artifact=native[name], runner=prior['runner'], run=proof['run'])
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
                        if not (system == DARWIN and group == 'darwinConfigurations'))
    return rows, applications, reuse


def inventory(root):
    plan = json.loads((root / 'check-inventory.json').read_bytes())
    proofs = load(root)
    native = nix('eval', '--json', f'.#hostedCiArtifacts.{X86}.nativeApplications') if proofs else None
    rows, apps, reuse = partition(plan, os.environ['GITHUB_EVENT_NAME'], proofs, native, runners(root))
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
        linux_outputs(root, os.environ['SYSTEM'])
