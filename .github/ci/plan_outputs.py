"""Select executors from current Nix identities, never from changed file names."""
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import quote

from evidence import load, lookup
from plan_runtime import nix, plan as plan_runtime
from verify import matches

X86 = 'x86_64-linux'
DARWIN = 'aarch64-darwin'


def cold_outputs(root, system):
    # No proof: keep the non-check builds on a single worker per platform.
    groups = nix('eval', '--json', f'.#hostedCiArtifacts.{system}.groups',
                 '--apply', 'g: builtins.removeAttrs g ["checks"]')
    builds = nix('build', '--json', '--no-link', '--keep-going', '--max-jobs', '2',
                 *(artifact['drvPath'] + '^*' for artifact in groups.values()))
    receipts, artifacts = [], []
    for group, artifact in groups.items():
        identity = dict(system=system, role='build', group=group, check='')
        result, = [r for r in builds if r['drvPath'] == artifact['drvPath']]
        artifacts.append(identity | {'artifact': artifact})
        receipts.append(identity | {'build': [result], 'checks': []})
    (root / 'groups.json').write_text(json.dumps(dict(receipts=receipts, artifacts=artifacts)))


def project(system, runtime):
    target = f'.#hostedCiArtifacts.{system}'
    if system == X86:
        # Keep the VM, manifest and system heaps separate. Do not evaluate
        # the entire VM graph again just to populate the check inventory.
        current = nix('eval', '--json', target, '--apply', '''p: {
          inherit (p) nativeApplications;
          groups = builtins.removeAttrs p.groups ["checks"];
        }''')
        fast = nix('eval', '--json', target, '--apply', '''p: {
          inherit (p.inventory) fast unsupported; artifact = p.groups.checks;
        }''')
        current['groups']['checks'] = fast.pop('artifact')
        fast['runtime'] = runtime['inventory']
        fast['inventory'] = sorted(fast['fast'] + fast['runtime'] + fast['unsupported'], key=lambda e: e['name'])
        current['inventory'] = fast
        return current

    # A new import-from-derivation may require a native builder. Do not
    # discard unrelated output hits if only the check projection is missing.
    current = {}
    for expr in ['''p: { inherit (p) bootstrap;
                     groups = builtins.removeAttrs p.groups ["checks"];
                     runtime = builtins.listToAttrs (map (e: {
                       name = e.name; value = p.checks.${e.name};
                     }) p.inventory.runtime); }''',
                 'p: { inherit (p) inventory source; artifact = p.groups.checks; }']:
        try:
            current.update(nix('eval', '--json', '--max-jobs', '0', '--builders', '', target, '--apply', expr))
        except subprocess.CalledProcessError:
            print(f'Native execution needed for unresolved {system} outputs.', file=sys.stderr)
    if 'artifact' in current:
        current.setdefault('groups', {})['checks'] = current['artifact']
    return current


def partition(plan, event, proofs=(), projections=None, environments=(), runtime_rows=()):
    rows = list(runtime_rows)
    applications, artifacts, inventories, reuse = [], [], {}, {}
    cold = event == 'pull_request' and not proofs
    darwin = False

    def covered(system, group, artifact, check='', role='build'):
        declaration = dict(system=system, role=role, group=group, check=check, artifact=artifact)
        if artifact and lookup(proofs, declaration):
            artifacts.append(declaration)
            return True
        return False

    for system, platform in plan.items():
        current = (projections or {}).get(system, {})
        for application in platform['nativeApplications']:
            name = application['name']
            declared = application | {'system': system}
            artifact = current.get('nativeApplications', {}).get(name)
            for proof in proofs:
                prior = proof['results'].get(name)
                if (system == X86 and prior and prior['runner'] in environments
                        and matches(prior, declared, artifact, prior['runner'])):
                    reuse[name] = dict(artifact=artifact, runner=prior['runner'], run=proof['run'])
                    break
            else:
                applications.append(declared)
        if not (event == 'pull_request' and system == X86):
            priority = {name: i for i, name in enumerate(platform['priority'])}
            for entry in sorted(platform['inventory']['runtime'], key=lambda e: priority.get(e['name'], len(priority))):
                name = entry['name']
                if not covered(system, 'runtime', current.get('runtime', {}).get(name), name):
                    rows.append(check_row(system, entry))
        if cold and system.endswith('-linux'):
            continue
        for group in platform['groups']:
            if covered(system, group, current.get('groups', {}).get(group)):
                if group == 'checks':
                    inventories[system] = current['inventory']
            elif system == DARWIN and group == 'darwinConfigurations':
                darwin = True
            else:
                rows.append(dict(system=system, group=group, check='', artifact='', requirements={}))

    # A Darwin configuration miss needs the actual exported builder, not
    # just its receipt. The builder is independently accounted for either way.
    builder = (projections or {}).get('aarch64-linux', {}).get('bootstrap', {}).get('darwinLinuxBuilder')
    bootstrap = DARWIN in plan and (darwin or not covered(
        'aarch64-linux', 'darwinLinuxBuilder', builder, role='bootstrap'))
    return (dict(matrix={'include': rows}, applications={'include': applications}, darwin=darwin,
                 bootstrap=bootstrap, build=bool(rows), native=bool(applications)),
            dict(artifacts=artifacts, inventories=inventories), reuse)


def check_row(system, entry):
    if not entry['hosted']:
        raise ValueError(entry['reason'])
    return dict(system=system, group='runtime' if entry['runtime'] else 'checks', check=entry['name'],
                artifact=quote(entry['name'], safe=''), requirements=entry['requirements'])


def inventory(root):
    plan = json.loads((root / 'check-inventory.json').read_bytes())
    proofs = load(root)
    projections, environments, runtime_rows = {}, [], []
    if proofs:
        runtime = nix('eval', '--json', '.#hostedRuntime')
        runtime_rows = plan_runtime(runtime, proofs, in_place=False)
        (root / 'runtime-plan.json').write_text(json.dumps(runtime))
        projections = {system: project(system, runtime) for system in plan}
        environments = [json.loads((root / 'runner.json').read_bytes())]
    dispatch, resolved, reuse = partition(plan, os.environ['GITHUB_EVENT_NAME'], proofs,
                                          projections, environments, runtime_rows)
    if check := os.environ.get('CHECK'):
        system, = plan
        platform = plan[system]
        checks = [check_row(system, e) for e in platform['inventory']['inventory'] if e['name'] == check]
        apps = [a for a in dispatch['applications']['include'] if a['name'] == check]
        if len(checks) + len(apps) != 1:
            raise ValueError('check or application is not uniquely registered for the platform')
        dispatch = dict(matrix={'include': checks}, applications={'include': apps}, darwin=False,
                        bootstrap=False, build=bool(checks), native=bool(apps))
    if proofs and any(r['system'] == DARWIN and r['group'] == 'checks' for r in dispatch['matrix']['include']):
        graph = projections[DARWIN]
        if 'artifact' in graph:
            (root / 'projection.json').write_text(json.dumps(graph))
    (root / 'reuse.json').write_text(json.dumps(reuse))
    (root / 'resolved.json').write_text(json.dumps(resolved))
    print('Verified prior groups:', [(a['system'], a['group'], a['check']) for a in resolved['artifacts']])
    print('Verified native applications:', list(reuse))
    with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
        for key, value in dispatch.items():
            print(f'{key}={json.dumps(value, separators=(",", ":"))}', file=output)


if __name__ == '__main__':
    root = Path(os.environ['RUNNER_TEMP'])
    if sys.argv[1:] == ['--inventory']:
        inventory(root)
    else:
        cold_outputs(root, os.environ['SYSTEM'])
