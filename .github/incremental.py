"""Isolated experiment. No rights to publish or satisfy a real PR check."""
import json
import os
from pathlib import Path
import runpy
import subprocess
import time

root = Path(os.environ['RUNNER_TEMP'])
system = os.environ['SYSTEM']
revision = os.environ['REV']
lane = os.environ['LANE']
ci = runpy.run_path('.github/required-ci.py')
require = ci['require']
base = json.loads((root / 'evidence.json').read_bytes())
original = {ci['key'](item): item['artifact'] for item in base['artifacts']}
require(len(original) == len(base['artifacts']) == 42 and len(base['native']) == 5, 'incomplete proof')
require(base['source'] == '0197308fc850586e4fc2b2d4737de897b99dc695', 'wrong baseline')


def run(*args):
    return subprocess.check_output(args, text=True).strip()


def evaluate(attr, *args):
    start = time.monotonic()
    data = json.loads(run('nix', 'eval', '--json', '.#' + attr, *args))
    print('Evaluated', attr, round(time.monotonic() - start), 's', flush=True)
    return data


def realize(targets, *, warm=False):
    start = time.monotonic()
    args = ['--max-jobs', '0', '--builders', ''] if warm else ['--keep-going', '--max-jobs', '2']
    expected = {a['drvPath']: a['outputs'] for a in targets}
    print('Realizing', sorted(expected), flush=True)
    built = json.loads(run('nix', 'build', '--no-link', '--json', *args, *(d + '^*' for d in expected)))
    require({r['drvPath']: r['outputs'] for r in built} == expected, 'wrong build result')
    print('Realized', len(expected), 'outputs in', round(time.monotonic() - start), 's', flush=True)


def native(artifacts):
    runners = [json.loads(f.read_text()) for f in (root / 'runners').glob('*.json')]
    runners.append(dict(os=os.environ['ImageOS'], image=os.environ['ImageVersion'], kernel=run('uname', '-r'),
                        docker=run('docker', '--host', 'unix:///var/run/docker.sock', 'version', '--format', '{{.Server.Version}}')))
    print('Available native executors', runners, flush=True)
    reports = {}
    for app in base['plan'][system]['nativeApplications']:
        name = app['name']
        result = base['native'][name]
        if name == 'household-sign-in-runtime' and result['runner'] not in runners:
            extra = json.loads(Path('../.github/producer.json').read_bytes())['household']
            require(extra['application'] == result['application'] and extra['artifact'] == result['artifact']
                    and result['report'] is None, 'changed additional execution')
            result = extra
        require(any(ci['matches'](result, app | {'system': system}, artifacts[name], runner) for runner in runners),
                'native miss: ' + name)
        if 'family' in app:
            reports[app['family']] = json.loads(result['report'])
    runpy.run_path('modules/tests/_kubernetes-api/report.py')['check_family_reports'](reports)
    print('Verified all five applications and combined checked API reports')


def verify():
    if revision == base['source']:
        for key in [('build', system, 'checks', ''), ('build', system, 'runtime', 'identity-provision-runtime')]:
            path = original[key]['outputs']['out']
            require(run('nix', 'path-info', path) == path, 'unrealized warm root')
        native({n: proof['artifact'] for n, proof in base['native'].items()})
        print('Verified complete signed receipt set at identical Git revision')
        return
    if lane == 'native':
        require(evaluate('hostedCiPlan') == base['plan'], 'changed registrations or native arguments')
        native(evaluate('hostedCiArtifacts.x86_64-linux.nativeApplications'))
        return
    projection = {
        'checks': '''p: { inherit (p) source; groups = { inherit (p.groups) checks; }; bootstrap = {};
          inventory = { inherit (p.inventory) fast unsupported; };
          checks = builtins.listToAttrs (map (e: { inherit (e) name; value = p.checks.${e.name}; }) p.inventory.fast); }''',
        'runtime': '''p: { inherit (p) source; groups = {}; bootstrap = {};
          inventory = { inherit (p.inventory) runtime; };
          checks = builtins.listToAttrs (map (e: { inherit (e) name; value = p.checks.${e.name}; }) p.inventory.runtime); }''',
        'outputs': 'p: { inherit (p) source bootstrap; groups = builtins.removeAttrs p.groups ["checks"]; }',
        'all': 'p: p',
    }[lane]
    p = evaluate('hostedCiArtifacts.' + system, '--apply', projection)
    require(p['source']['revision'] == revision, 'wrong source')
    current = {('build', system, k, ''): v for k, v in p['groups'].items()}
    current.update({('bootstrap', system, k, ''): v for k, v in p['bootstrap'].items()})
    if lane != 'outputs':
        inventory = p['inventory']
        prior = base['inventories'][system]
        lazy = {k: [{a: v for a, v in e.items() if a != 'drvPath'} for e in entries] for k, entries in inventory.items()}
        require(lazy == {k: base['plan'][system]['inventory'][k] for k in inventory}, 'changed inventory or capabilities')
        changed = []
        for partition in ('fast', 'runtime'):
            if partition not in inventory:
                continue
            for check, before in zip(inventory[partition], prior[partition], strict=True):
                name = check['name']
                require(check['drvPath'] == p['checks'][name]['drvPath'], 'inconsistent check')
                if check['drvPath'] != before['drvPath']:
                    changed.append(name)
        print('Invalidated checks', changed, flush=True)
        current.update({('build', system, 'runtime', e['name']): p['checks'][e['name']] for e in inventory.get('runtime', [])})
    expected = {k for k in original if k[1] == system and k[0] != 'native'
                and (lane == 'all' or lane == (k[2] if k[2] in ('runtime', 'checks') else 'outputs'))}
    require(set(current) == expected, 'changed executor set')
    print('Invalidated outputs', [k[2:] for k, v in current.items() if original[k] != v], flush=True)
    misses = []
    for key, artifact in current.items():
        role, _, group, check = key
        if check == 'identity-provision-runtime' and artifact == original[key]:
            realize([artifact], warm=True)
        if artifact != original[key]:
            require(role != 'bootstrap', 'changed bootstrap requires full fan-out')
            misses.append(artifact)
    if system == 'aarch64-darwin':
        require(misses == [p['groups']['checks']], 'changed non-check group needs native build')
        (root / 'darwin.json').write_text(json.dumps(dict(source=revision, artifact=misses[0], binding=base['policyBinding'])))
        print('All other Darwin declarations match; sending the current check closure to macOS')
        return
    if misses:
        realize(misses)
    if p['groups'].get('checks') in misses:
        binding = (Path(p['groups']['checks']['outputs']['out']) / 'prod-home-policy-binding').read_text().strip()
        require(binding == base['policyBinding'], 'changed shared policy requires full fan-out')
    print('Verified', len(current), 'declared executions on', system, flush=True)


if __name__ == '__main__':
    verify()
