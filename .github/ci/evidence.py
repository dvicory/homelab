"""Select fresh, independent main executions, never evidence from another PR."""
from datetime import datetime, timezone
from hashlib import sha256
from io import BytesIO
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from zipfile import BadZipFile, ZipFile

REPO = 'dvicory/homelab'
MAX_RUNS = 8


def api(endpoint):
    return subprocess.check_output(['gh', 'api', f'repos/{REPO}/actions/{endpoint}'])


def eligible(run, base, now):
    try:
        created = datetime.fromisoformat(run['created_at'].replace('Z', '+00:00'))
        return (run['event'] in ('push', 'schedule') and run['head_branch'] == 'main'
                and run['head_sha'] == base and run['path'] == '.github/workflows/ci.yml'
                and run['repository']['full_name'] == REPO and run['head_repository']['full_name'] == REPO
                and type(run['run_attempt']) is int and run['run_attempt'] == 1
                and run['status'] == 'completed' and run['conclusion'] == 'success'
                and created.tzinfo is not None and 0 <= now - created.timestamp() < 86400)
    except (AttributeError, KeyError, TypeError, ValueError):
        return False


def _candidates(runs, base, now):
    # GitHub returns newest first. Keep both scheduled and push runner environments.
    candidates = [run for run in runs if isinstance(run, dict) and type(run.get('id')) is int
                  and isinstance(run.get('head_sha'), str) and re.fullmatch('[0-9a-f]{40}', run['head_sha'])
                  and eligible(run, run['head_sha'], now)]
    candidates.sort(key=lambda run: run['head_sha'] != base)
    return candidates[:MAX_RUNS]


def _proof(run, item, data):
    if 'sha256:' + sha256(data).hexdigest() != item['digest']:
        raise ValueError('changed main proof archive')
    with ZipFile(BytesIO(data)) as archive:
        proof = json.loads(archive.read('proof.json'))
    if (proof['run'], proof['source'], proof['event']) != (str(run['id']), run['head_sha'], run['event']):
        raise ValueError('wrong main proof origin')
    if not (isinstance(proof['plan'], dict) and proof['plan'] and isinstance(proof['results'], dict)
            and isinstance(proof['builds'], list) and all(r['role'] in ('build', 'bootstrap')
                                                         and r.get('reusedFrom') is None for r in proof['builds'])):
        raise ValueError('invalid independent proof')
    return proof


def select(base):
    if not re.fullmatch('[0-9a-f]{40}', base or ''):
        return []
    tree = subprocess.check_output(['git', 'rev-parse', 'HEAD:.github'], text=True).strip()
    name = f'ci-proof-{tree}'
    now = datetime.now(timezone.utc).timestamp()
    matches = []
    runs = json.loads(api('workflows/ci.yml/runs?branch=main&status=success&per_page=100'))
    for run in _candidates(runs['workflow_runs'], base, now):
        items = json.loads(api(f"runs/{run['id']}/artifacts?name={name}"))['artifacts']
        if len(items) != 1 or items[0]['expired'] or items[0]['name'] != name:
            continue
        item = items[0]
        matches.append(_proof(run, item, api(f"artifacts/{item['id']}/zip")))
    return matches


def load(root):
    digest = os.getenv('PROOF_DIGEST')
    if not digest:
        return []
    data = (root / 'baseline' / 'evidence.json').read_bytes()
    if os.environ['GITHUB_EVENT_NAME'] != 'pull_request' or sha256(data).hexdigest() != digest:
        raise ValueError('unbound main proof')
    return json.loads(data)


def lookup(proofs, declaration):
    for proof in proofs:
        for receipt in proof['builds']:
            if all(receipt[k] == declaration[k] for k in ('role', 'system', 'group', 'check')):
                build, = receipt['build']
                if declaration['artifact'] == {k: build[k] for k in ('drvPath', 'outputs')}:
                    return receipt | {'reusedFrom': proof['run']}
    return None


def _self_test():
    now = datetime(2026, 1, 2, tzinfo=timezone.utc).timestamp()
    repo = {'full_name': REPO}
    run = dict(id=123, event='push', head_branch='main', head_sha='a' * 40, path='.github/workflows/ci.yml',
               repository=repo, head_repository=repo, run_attempt=1, status='completed', conclusion='success',
               created_at='2026-01-01T23:00:00Z')
    base = 'b' * 40
    exact = run | dict(id=124, event='schedule', head_sha=base)
    assert _candidates([run, exact], base, now) == [exact, run]
    assert _candidates([run, exact], 'c' * 40, now) == [run, exact]
    recent = [run | dict(id=i, head_sha=f'{i:040x}') for i in range(1, MAX_RUNS + 1)]
    assert _candidates(recent + [exact], base, now) == [exact, *recent[:-1]]
    for change in (dict(event='pull_request'), dict(head_branch='topic'), dict(run_attempt=2),
                   dict(head_repository=None), dict(conclusion='failure'), dict(path='other.yml'),
                   dict(created_at='2026-01-01T00:00:00Z'), dict(created_at='2026-01-02T00:00:01Z')):
        assert not _candidates([run | change], base, now)

    identity = dict(role='build', system='x86_64-linux', group='runtime', check='vm')
    artifact = dict(drvPath='/nix/store/a-vm.drv', outputs={'out': '/nix/store/b-vm'})
    declaration = identity | dict(artifact=artifact)
    proof = dict(run='123', source=run['head_sha'], event='push', plan={'x86_64-linux': {}},
                 results={}, builds=[identity | dict(build=[artifact])])
    buf = BytesIO()
    with ZipFile(buf, 'w') as archive:
        archive.writestr('proof.json', json.dumps(proof))
    data = buf.getvalue()
    item = dict(digest='sha256:' + sha256(data).hexdigest())
    proofs = [_proof(run, item, data)]
    for origin, payload in ((run | dict(id=124), data), (run | dict(head_sha=base), data),
                            (run | dict(event='schedule'), data), (run, data + b'changed')):
        try:
            _proof(origin, item, payload)
        except ValueError:
            continue
        raise AssertionError('accepted mismatched origin or digest')
    assert lookup(proofs, declaration)['reusedFrom'] == '123'
    assert not lookup(proofs, declaration | dict(role='bootstrap'))
    assert not lookup(proofs, declaration | dict(artifact=artifact | dict(drvPath='/nix/store/c-vm.drv')))
    print('Main proof origin, freshness, base preference and build identity controls passed.')


if __name__ == '__main__':
    if sys.argv[1:] == ['--self-test']:
        _self_test()
        sys.exit()
    base = os.getenv('BASE')
    try:
        proofs = select(base)
    except (subprocess.CalledProcessError, KeyError, TypeError, json.JSONDecodeError, BadZipFile):
        print('Baseline unavailable; run all current checks.')
        proofs = []
    if proofs:
        data = json.dumps(proofs).encode()
        directory = Path(os.environ['RUNNER_TEMP']) / 'baseline'
        directory.mkdir(exist_ok=True)
        (directory / 'evidence.json').write_bytes(data)
        with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
            print('digest=' + sha256(data).hexdigest(), file=output)
            print('archive=ci-base-' + os.environ['GITHUB_RUN_ATTEMPT'], file=output)
            if proofs[0]['source'] == base:
                print('exact=true', file=output)
            print('run=' + next((p['run'] for p in proofs if p['event'] == 'push'), proofs[0]['run']), file=output)
