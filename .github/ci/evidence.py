"""Index independent main builds and short-lived native executions for PRs."""
from concurrent.futures import ThreadPoolExecutor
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
DAY = 86400
HISTORY = 90 * DAY


def api(endpoint):
    return subprocess.check_output(['gh', 'api', f'repos/{REPO}/actions/{endpoint}'])


def _pages(endpoint, field):
    page = 1
    while True:
        response = json.loads(api(f'{endpoint}&per_page=100&page={page}'))
        rows = response[field]
        if len(rows) < min(100, response['total_count'] - (page - 1) * 100):
            raise ValueError('incomplete history')
        yield from rows
        if page * 100 >= response['total_count']:
            return
        page += 1


def _timestamp(value):
    date = datetime.fromisoformat(value.replace('Z', '+00:00'))
    if date.tzinfo is None:
        raise ValueError('missing timezone')
    return date.timestamp()


def _capacity_only(jobs, run, attempt, gate, unassigned):
    """Only the gate and never-started Mac jobs may be outstanding."""
    gates = []
    missed = False
    for job in jobs:
        if job['run_id'] != run or job['run_attempt'] != attempt:
            return False
        if job['name'] == gate:
            gates.append(job)
        elif job['conclusion'] not in ('success', 'skipped'):
            if not (job['conclusion'] == 'cancelled' and job['name'].endswith(' (aarch64-darwin)')
                    and job['runner_id'] == 0 and job['runner_name'] == '' and job['steps'] == []
                    and unassigned(job['id'])):
                return False
            missed = True
    if not missed or len(gates) != 1:
        return False
    check = gates[0]
    return ((check['status'] == 'in_progress' or check['conclusion'] == 'failure')
            and [s['name'] for s in check['steps'] if s['conclusion'] == 'failure']
            == ['Require full successful executor roles'])


def _capacity(attempts):
    run = int(os.environ['GITHUB_RUN_ID'])
    gate = 'Required CI' if os.environ['GITHUB_EVENT_NAME'] == 'push' else 'Nightly independent CI'

    def unassigned(job):
        notes = subprocess.check_output(['gh', 'api', f'repos/{REPO}/check-runs/{job}/annotations'])
        return any(n['annotation_level'] == 'failure' and
                   n['message'] == 'The job was not acquired by Runner of type hosted even after multiple attempts'
                   for n in json.loads(notes))

    for attempt in attempts:
        jobs = _pages(f'runs/{run}/attempts/{attempt}/jobs?', 'jobs')
        if not _capacity_only(jobs, run, attempt, gate, unassigned):
            return False
    return True


def _trusted(run, now):
    try:
        return (type(run['id']) is int and re.fullmatch('[0-9a-f]{40}', run['head_sha'])
                and run['event'] in ('push', 'schedule') and run['head_branch'] == 'main'
                and run['path'] == '.github/workflows/ci.yml'
                and run['repository']['full_name'] == REPO and run['head_repository']['full_name'] == REPO
                and type(run['run_attempt']) is int and run['run_attempt'] > 0
                and run['status'] == 'completed' and run['conclusion'] in ('success', 'failure')
                and 0 <= now - _timestamp(run['created_at']) < HISTORY)
    except (AttributeError, KeyError, TypeError, ValueError):
        return False


def _artifacts(name):
    by_run = {}
    for item in _pages(f'artifacts?name={name}', 'artifacts'):
        if item['name'] == name and not item['expired'] and item.get('workflow_run'):
            rid = item['workflow_run']['id']
            if rid in by_run:
                raise ValueError('ambiguous history artifact')
            by_run[rid] = item
    return by_run


def _archive(item):
    return api(f"artifacts/{item['id']}/zip")


def _checked(item, data):
    if 'sha256:' + sha256(data).hexdigest() != item['digest']:
        raise ValueError('changed main proof archive')
    return ZipFile(BytesIO(data))


def _proof(run, item, data, *, superseded=False):
    with _checked(item, data) as archive:
        proof = json.loads(archive.read('proof.json'))
    if (proof['run'], proof['source'], proof['event']) != (str(run['id']), run['head_sha'], run['event']):
        raise ValueError('wrong main proof origin')
    attempt = proof['attempt']
    if type(attempt) is not int or attempt != run['run_attempt']:
        raise ValueError('invalid proof attempt')
    # Superseded attempts may invalidate other evidence, never authorize reuse.
    if superseded and 'failed' not in proof:
        return None
    if proof.get('linuxOnly'):
        if (attempt != 1 or run['conclusion'] != 'failure' or 'failed' in proof
                or any(r['role'] != 'build' or not r['system'].endswith('-linux') for r in proof['builds'])
                or any(not r['application']['system'].endswith('-linux') for r in proof['results'].values())):
            raise ValueError('invalid partial proof')
    elif run['conclusion'] == 'failure':
        # Release or qualification can fail after Required CI wrote a
        # success. That run supplies neither a pass nor a failed recipe.
        if 'failed' not in proof:
            return None
        if not isinstance(proof['failed'], list) or not proof['failed']:
            raise ValueError('missing failed declarations')
    if 'failed' not in proof and (not isinstance(proof['plan'], dict) or not proof['plan']
          or not isinstance(proof['results'], dict) or not isinstance(proof['builds'], list)
          or any(r['role'] not in ('build', 'bootstrap') or r.get('reusedFrom') is not None
                 or len(r['build']) != 1 for r in proof['builds'])):
        raise ValueError('invalid independent proof')
    if 'failed' in proof and run['conclusion'] != 'failure':
        raise ValueError('failure does not match attempt')
    proof['created'] = _timestamp(run['created_at'])
    return proof


def _history(tree, now, pack=None):
    # Join two paginated GitHub inventories, never a request per historical run.
    # A main-only pack saves round trips, not trust: recheck each original zip
    # against its own live artifact digest, run, attempt and source every time.
    since = datetime.fromtimestamp(now - HISTORY, timezone.utc).date()
    with ThreadPoolExecutor(max_workers=8) as pool:
        originals = {1: pool.submit(_artifacts, f'ci-proof-{tree}-1')}
        packs = pool.submit(_artifacts, f'ci-pack-{tree}')
        runs = _pages(f'workflows/ci.yml/runs?branch=main&created=%3E%3D{since}', 'workflow_runs')
        runs = {r['id']: r for r in runs}
        # One inventory per attempt number, not one query per historical run.
        for attempt in range(2, max((r['run_attempt'] for r in runs.values()), default=0) + 1):
            originals[attempt] = pool.submit(_artifacts, f'ci-proof-{tree}-{attempt}')
        items = {}
        trusted = {}
        for attempt, inventory in originals.items():
            for rid, item in inventory.result().items():
                if rid not in runs or attempt > runs[rid]['run_attempt']:
                    continue
                run = runs[rid]
                if attempt < run['run_attempt']:
                    run = json.loads(api(f'runs/{rid}/attempts/{attempt}'))
                    if run['id'] != rid or run['head_sha'] != runs[rid]['head_sha']:
                        raise ValueError('wrong attempt origin')
                    # The attempts API dates the retry, not the original run.
                    run['created_at'] = runs[rid]['created_at']
                if run['run_attempt'] == attempt and _trusted(run, now):
                    items[rid, attempt] = item
                    trusted[rid, attempt] = run
        caches = [item for rid, item in packs.result().items()
                  if rid in runs and _trusted(runs[rid], now) and runs[rid]['conclusion'] == 'success']
        cached = {}
        if caches:
            latest = max(caches, key=lambda item: item['id'])
            with _checked(latest, _archive(latest)) as archive:
                for key, item in items.items():
                    filename = f"{item['id']}.zip"
                    if filename in archive.NameToInfo:
                        cached[key] = archive.read(filename)
        pending = {key: pool.submit(_archive, item) for key, item in items.items() if key not in cached}
        # Publication order, not base preference, resolves conflicting observations.
        for key in sorted(items, key=lambda i: items[i]['id'], reverse=True):
            item = items[key]
            data = cached.pop(key) if key in cached else pending.pop(key).result()
            rid, attempt = key
            proof = _proof(trusted[key], item, data, superseded=attempt != runs[rid]['run_attempt'])
            if proof is None:
                continue
            if pack is not None:
                (pack / f"{item['id']}.zip").write_bytes(data)
            yield proof


def _key(identity, artifact):
    return (identity['system'], identity['role'], identity['group'], identity['check'],
            artifact['drvPath'], tuple(sorted(artifact['outputs'].items())))


def _select(history, base, now):
    seen, matches = set(), []
    need_plan = True
    for proof in history:
        age = now - proof['created']
        if not 0 <= age < HISTORY:
            continue
        if 'failed' in proof:
            blocked = []
            for d in proof['failed']:
                key = _key(d, d['artifact'])
                if key not in seen and d['role'] == 'build' and d['group'] == 'runtime':
                    blocked.append(d)
                seen.add(key)
            if blocked:
                matches.append(proof | dict(failed=blocked, plan={}, results={}, builds=[]))
            continue
        builds = []
        for receipt in proof['builds']:
            key = _key(receipt, receipt['build'][0])
            if key not in seen:
                seen.add(key)
                builds.append(receipt)
        results = {}
        if age < DAY:
            for name, prior in proof['results'].items():
                identity = dict(system=prior['application']['system'], role='native', group=name, check='')
                if _key(identity, prior['artifact']) not in seen:
                    results[name] = prior
        exact = need_plan and proof['source'] == base
        if exact:
            need_plan = False
        if exact or builds or results:
            matches.append(proof | dict(builds=builds, results=results, plan=proof['plan'] if exact else {}))
    matches.sort(key=lambda p: not p['plan'])
    return matches


class _Proofs(list):
    def __init__(self, proofs):
        super().__init__(proofs)
        self.index = {_key(r, r['build'][0]): (r, p['run']) for p in self for r in p['builds']}
        self.blocked = {_key(d, d['artifact']) for p in self for d in p.get('failed', [])}


def failed_runtime(proofs, declaration):
    return bool(proofs) and _key(declaration, declaration['artifact']) in (
        proofs if isinstance(proofs, _Proofs) else _Proofs(proofs)
    ).blocked


def load(root):
    digest = os.getenv('PROOF_DIGEST')
    if not digest:
        return []
    data = (root / 'baseline' / 'evidence.json').read_bytes()
    if os.environ['GITHUB_EVENT_NAME'] != 'pull_request' or sha256(data).hexdigest() != digest:
        raise ValueError('unbound main proof')
    # Keep the planner's age decision immutable across all consumers of an
    # attempt. Never silently change its inputs during a partial rerun.
    proofs = json.loads(data)
    if os.environ['PROOF_ARCHIVE'] != 'ci-base-' + os.environ['GITHUB_RUN_ATTEMPT']:
        now = datetime.now(timezone.utc).timestamp()
        if any(now - p['created'] >= (DAY if p['results'] else HISTORY) for p in proofs):
            raise ValueError('expired main evidence; rerun all jobs to refresh the plan')
    return _Proofs(proofs)


def lookup(proofs, declaration):
    if not proofs:
        return None
    if not isinstance(proofs, _Proofs):
        proofs = _Proofs(proofs)
    hit = proofs.index.get(_key(declaration, declaration['artifact']))
    if hit:
        receipt, run = hit
        return receipt | {'reusedFrom': run}
    return None


def _failures(root):
    failed = []
    for path in (root / 'failures').glob('*/failed.json'):
        failed.extend(json.loads(path.read_bytes()))
    if failed:
        proof = dict(run=os.environ['GITHUB_RUN_ID'], attempt=int(os.environ['GITHUB_RUN_ATTEMPT']),
                     source=os.environ['GITHUB_SHA'],
                     event=os.environ['GITHUB_EVENT_NAME'], failed=failed)
        (root / 'failure.json').write_text(json.dumps(proof))


def _self_test():
    now = datetime(2026, 1, 2, tzinfo=timezone.utc).timestamp()
    repo = {'full_name': REPO}
    run = dict(id=123, event='push', head_branch='main', head_sha='a' * 40, path='.github/workflows/ci.yml',
               repository=repo, head_repository=repo, run_attempt=1, status='completed', conclusion='success',
               created_at='2026-01-01T23:00:00Z')
    base = 'b' * 40
    assert _trusted(run, now) and _trusted(run | dict(event='schedule'), now)
    for change in (dict(event='pull_request'), dict(head_branch='topic'), dict(run_attempt=0),
                   dict(head_repository=None), dict(conclusion='cancelled'), dict(path='other.yml'),
                   dict(status='queued'), dict(created_at='2026-01-02T00:00:01Z')):
        assert not _trusted(run | change, now)
    assert not _trusted(run, now + HISTORY)
    identity = dict(role='build', system='x86_64-linux', group='packages', check='vm')
    artifact = dict(drvPath='/nix/store/a-vm.drv', outputs={'out': '/nix/store/b-vm'})
    declaration = identity | dict(artifact=artifact)
    native = declaration | dict(role='native', group='app', check='')
    prior = dict(artifact=artifact, application={'system': identity['system']})
    proof = dict(run='123', attempt=1, source=run['head_sha'], event='push', plan={'x86_64-linux': {}},
                 results={'app': prior}, builds=[identity | dict(build=[artifact])])

    def packed(value):
        buf = BytesIO()
        with ZipFile(buf, 'w') as archive:
            archive.writestr('proof.json', json.dumps(value))
        data = buf.getvalue()
        return dict(digest='sha256:' + sha256(data).hexdigest()), data

    item, data = packed(proof)
    good = _proof(run, item, data)
    inherited = proof | dict(builds=[proof['builds'][0] | dict(reusedFrom='99')])
    try:
        _proof(run, *packed(inherited))
    except ValueError:
        pass
    else:
        raise AssertionError('inherited success accepted as independent')
    for origin, payload in ((run | dict(id=124), data), (run | dict(head_sha=base), data),
                            (run | dict(event='schedule'), data), (run, data + b'changed')):
        try:
            _proof(origin, item, payload)
        except ValueError:
            continue
        raise AssertionError('accepted mismatched origin or digest')
    stale = good | dict(created=now - DAY, source=base)
    recent = [good | dict(run=str(i), builds=[]) for i in range(10)]
    proofs = _select([*recent, stale], base, now)
    assert proofs[0]['source'] == base and not proofs[0]['results'] and proofs[1]['results']
    assert lookup(proofs, declaration)['reusedFrom'] == '123'
    for change in (dict(role='bootstrap'), dict(check='other'), dict(artifact=artifact | dict(outputs={})),
                   dict(artifact=artifact | dict(drvPath='/nix/store/c-vm.drv'))):
        assert not lookup(proofs, declaration | change)
    assert not _select([good | dict(created=now - HISTORY)], base, now)
    assert _proof(run | dict(conclusion='failure'), item, data) is None
    failure = dict(run='123', attempt=1, event='push', source=run['head_sha'], failed=[declaration, native])
    failed = _proof(run | dict(conclusion='failure'), *packed(failure))
    assert lookup(_select([failed | dict(failed=[native]), good], base, now), declaration)
    assert not _select([failed, good], base, now)
    assert lookup(_select([good, failed], base, now), declaration)
    vm = declaration | dict(group='runtime')
    passed = good | dict(builds=[identity | dict(group='runtime', build=[artifact])])
    bad = failed | dict(failed=[vm])
    assert failed_runtime(_select([bad, passed], base, now), vm)
    assert not failed_runtime(_select([passed, bad], base, now), vm)
    missed = dict(run_id=123, run_attempt=1, id=4, name='checks (aarch64-darwin)', runner_id=0,
                  runner_name='', steps=[], conclusion='cancelled')
    gate = missed | dict(name='Required CI', status='completed', conclusion='failure',
                         steps=[dict(name='Require full successful executor roles', conclusion='failure')])
    def capacity(*jobs, confirmed=True):
        return _capacity_only([gate, *jobs], 123, 1, gate['name'], lambda _: confirmed)
    assert capacity(missed) and not capacity(missed, confirmed=False) and not capacity()
    active = gate | dict(status='in_progress', conclusion=None)
    assert _capacity_only([missed, active], 123, 1, gate['name'], lambda _: True)
    extra = active | dict(steps=active['steps'] + [dict(name='Download failures', conclusion='failure')])
    assert not _capacity_only([missed, extra], 123, 1, gate['name'], lambda _: True)
    for change in (dict(steps=[{}]), dict(runner_id=12), dict(conclusion='failure'),
                   dict(run_attempt=2), dict(name='checks (x86_64-linux)')):
        assert not capacity(missed, missed | change)
    partial = proof | dict(linuxOnly=True)
    red = run | dict(conclusion='failure')
    assert lookup([_proof(red, *packed(partial))], declaration)
    retry = run | dict(run_attempt=2)
    assert _proof(red, *packed(partial), superseded=True) is None
    first = _proof(red, *packed(failure), superseded=True)
    second = _proof(red | dict(run_attempt=2), *packed(failure | dict(attempt=2, failed=[vm])))
    history = _select([second, first, good, passed], base, now)
    assert failed_runtime(history, vm) and not lookup(history, declaration)
    try:
        _proof(retry, *packed(partial))
    except ValueError:
        pass
    else:
        raise AssertionError('proof assigned to another attempt')
    assert _proof(retry, *packed(proof | dict(attempt=2)))['builds'] == proof['builds']
    for row in (dict(system='aarch64-darwin'), dict(role='bootstrap')):
        try:
            _proof(red, *packed(partial | dict(builds=[proof['builds'][0] | row])))
        except ValueError:
            continue
        raise AssertionError('non-Linux evidence in a partial result')
    print('Main proof origin, age limits, failure precedence and exact build identity controls passed.')


if __name__ == '__main__':
    if sys.argv[1:] == ['--self-test']:
        _self_test()
        sys.exit()
    root = Path(os.environ['RUNNER_TEMP'])
    if sys.argv[1:] == ['--capacity']:
        current = int(os.environ['GITHUB_RUN_ATTEMPT'])
        attempts = [1] if current == 1 else range(1, current)
        if _capacity(attempts):
            with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
                print('eligible=true', file=output)
        sys.exit()
    if sys.argv[1:] == ['--failures']:
        _failures(root)
        sys.exit()
    base = os.getenv('BASE')
    try:
        tree = subprocess.check_output(['git', 'rev-parse', 'HEAD:.github'], text=True).strip()
        now = datetime.now(timezone.utc).timestamp()
        if sys.argv[1:] == ['--pack']:
            directory = root / 'history'
            directory.mkdir()
            for _ in _history(tree, now, directory):
                pass
            sys.exit()
        proofs = _select(_history(tree, now), base, now) if re.fullmatch('[0-9a-f]{40}', base or '') else []
    except (subprocess.CalledProcessError, KeyError, TypeError, ValueError, BadZipFile):
        print('Baseline unavailable; run all current checks.')
        proofs = []
    if proofs:
        data = json.dumps(proofs).encode()
        directory = root / 'baseline'
        directory.mkdir(exist_ok=True)
        (directory / 'evidence.json').write_bytes(data)
        with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
            print('digest=' + sha256(data).hexdigest(), file=output)
            print('archive=ci-base-' + os.environ['GITHUB_RUN_ATTEMPT'], file=output)
            if proofs[0]['plan']:
                print('exact=true', file=output)
            baseline = next((p['run'] for p in proofs if p['event'] == 'push' and 'failed' not in p), None)
            if baseline:
                print('run=' + baseline, file=output)
