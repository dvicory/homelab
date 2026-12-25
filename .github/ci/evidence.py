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
# Bump when a prior verifier's observations are no longer safe to consume.
# Job layout, documentation and dashboard changes do not change this contract.
FORMAT = 'v1'


def proof_name(attempt):
    return f'ci-proof-{FORMAT}-{attempt}'


PACK = f'ci-pack-{FORMAT}'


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
    if proof.get('format') != FORMAT:
        raise ValueError('incompatible verification evidence')
    if (proof['run'], proof['source'], proof['event']) != (str(run['id']), run['head_sha'], run['event']):
        raise ValueError('wrong main proof origin')
    attempt = proof['attempt']
    if type(attempt) is not int or attempt != run['run_attempt']:
        raise ValueError('invalid proof attempt')
    failed = proof.get('failed', [])
    if not isinstance(failed, list) or (failed and attempt == 1 and run['conclusion'] != 'failure'):
        raise ValueError('invalid failure observations')
    if superseded or (run['conclusion'] == 'failure' and not proof.get('partial')):
        # A superseded attempt or downstream release failure cannot grant
        # successes, but must not hide failures carried by a retry.
        if not failed:
            return None
        proof.update(builds=[], results={}, plan={})
    if (not isinstance(proof['plan'], dict) or (not proof['plan'] and not failed)
          or not isinstance(proof['results'], dict) or not isinstance(proof['builds'], list)
          or any(r['role'] not in ('build', 'bootstrap') or r.get('reusedFrom') is not None
                 or len(r['build']) != 1 for r in proof['builds'])):
        raise ValueError('invalid independent proof')
    proof['created'] = _timestamp(run['created_at'])
    return proof


def _history(now, pack=None):
    # Join two paginated GitHub inventories, never a request per historical run.
    # A main-only pack saves round trips, not trust: recheck each original zip
    # against its own live artifact digest, run, attempt and source every time.
    since = datetime.fromtimestamp(now - HISTORY, timezone.utc).date()
    with ThreadPoolExecutor(max_workers=8) as pool:
        originals = {1: pool.submit(_artifacts, proof_name(1))}
        packs = pool.submit(_artifacts, PACK)
        runs = _pages(f'workflows/ci.yml/runs?branch=main&created=%3E%3D{since}', 'workflow_runs')
        runs = {r['id']: r for r in runs}
        # One inventory per attempt number, not one query per historical run.
        for attempt in range(2, max((r['run_attempt'] for r in runs.values()), default=0) + 1):
            originals[attempt] = pool.submit(_artifacts, proof_name(attempt))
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
        blocked = []
        for d in proof.get('failed', []):
            key = _key(d, d['artifact'])
            if key not in seen and d['role'] == 'build' and d['group'] == 'runtime':
                blocked.append(d)
            seen.add(key)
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
        exact = need_plan and proof['source'] == base and bool(proof['plan'])
        if exact:
            need_plan = False
        if exact or builds or results or blocked:
            matches.append(proof | dict(builds=builds, results=results, failed=blocked,
                                        plan=proof['plan'] if exact else {}))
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


def failures(root):
    # A single matching artifact is extracted directly into the destination.
    return [row for path in (root / 'failures').rglob('failed.json')
            for row in json.loads(path.read_bytes())]


def publish(root):
    path = root / 'proof.json'
    failed = failures(root)
    if path.exists():
        proof = json.loads(path.read_bytes())
    elif failed:
        proof = dict(plan={}, builds=[], results={}, partial=True)
    else:
        return
    proof.update(format=FORMAT, run=os.environ['GITHUB_RUN_ID'], attempt=int(os.environ['GITHUB_RUN_ATTEMPT']),
                 source=os.environ['GITHUB_SHA'], event=os.environ['GITHUB_EVENT_NAME'], failed=failed)
    path.write_text(json.dumps(proof))
    with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
        print('name=' + proof_name(proof['attempt']), file=output)
        if not proof['partial']:
            print('pack=' + PACK, file=output)


if __name__ == '__main__':
    root = Path(os.environ['RUNNER_TEMP'])
    if sys.argv[1:] == ['--publish']:
        publish(root)
        sys.exit()
    base = os.getenv('BASE')
    try:
        now = datetime.now(timezone.utc).timestamp()
        if sys.argv[1:] == ['--pack']:
            directory = root / 'history'
            directory.mkdir()
            for _ in _history(now, directory):
                pass
            sys.exit()
        proofs = _select(_history(now), base, now) if re.fullmatch('[0-9a-f]{40}', base or '') else []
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
            baseline = next((p['run'] for p in proofs if p['event'] == 'push' and p['builds']), None)
            if baseline:
                print('run=' + baseline, file=output)
