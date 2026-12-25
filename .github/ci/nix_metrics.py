"""Read optional CI observations, never execution evidence for the verifier."""
from collections import Counter
from io import BytesIO
import json
import re
from zipfile import BadZipFile, ZipFile, ZIP_DEFLATED, ZIP_STORED
import zlib
from urllib.parse import quote

from verify import executed

DRV = re.compile(r'[0-9abcdfghijklmnpqrsvwxyz]{32}-([A-Za-z0-9+._?=-]{1,207})\.drv')
CHECK_NAME = re.compile(r'(?!.*nix/store/)[A-Za-z0-9+._@=-][A-Za-z0-9+._@=/:-]{0,127}')
INVALID = (AttributeError, KeyError, TypeError, ValueError, RecursionError, IndexError)


def _artifacts(api, rid):
    items = {}
    for page in range(1, 11):
        result = api(f'actions/runs/{rid}/artifacts?per_page=100&page={page}')
        items.update((a['id'], a) for a in result['artifacts'])
        if len(items) == result['total_count']:
            return {a['name']: aid for aid, a in items.items()
                    if not a['expired'] and 0 < a['size_in_bytes'] <= 262144}
        if not result['artifacts']:
            break
    raise ValueError(f'Incomplete artifact history for {rid}')


def _read(api, aid, filename):
    if not aid:
        return None, []
    data = api(f'actions/artifacts/{aid}/zip', binary=True)
    if len(data) > 262144:
        return None, []
    result = None
    try:
        with ZipFile(BytesIO(data)) as archive:
            names = archive.namelist()
            if len(names) > 8 or len(set(names)) != len(names):
                return None, []
            def member(name):
                info = archive.getinfo(name)
                if info.file_size > 1048576 or info.compress_type not in (ZIP_DEFLATED, ZIP_STORED):
                    raise ValueError('unexpected artifact member')
                return archive.read(info)
            if filename == 'groups.json' and filename not in names:
                # Older group receipts recorded individual identities under checks.
                result = {'receipts': [json.loads(member('ci-receipt.json'))]}
            else:
                result = json.loads(member(filename))
            lines = []
            if filename == 'groups.json' and 'nix.jsonl' in names:
                raw = member('nix.jsonl')
                if raw.count(b'\n') <= 2048:
                    lines = list(BytesIO(raw))
            return result, lines
    except INVALID + (BadZipFile, RuntimeError, EOFError, zlib.error):
        return result, []  # A damaged optional sidecar doesn't erase the receipt.


def _inventory(api, rid, artifacts):
    plan, _ = _read(api, artifacts.get(f'required-check-inventory-{rid}'), 'check-inventory.json')
    try:
        if not isinstance(plan, dict) or len(plan) > 8:
            return {}, {}
        checks, runtime = {}, {}
        for system, platform in plan.items():
            if not re.fullmatch('[a-z0-9_]+-[a-z0-9_]+', system) or len(system) > 48:
                return {}, {}
            inventory = platform['inventory']
            checks[system] = {e['name'] for e in executed(inventory, system) if e['hosted']}
            runtime[system] = {e['name'] for e in inventory['runtime'] if e['hosted']}
            if not all(CHECK_NAME.fullmatch(n) for n in runtime[system]):
                return {}, {}
        return checks, runtime
    except INVALID:
        return {}, {}


def _checks(api, rid, artifacts, expected, samples=None):
    # A fully reused Darwin group is recorded by the bootstrap planner instead.
    checks = {}
    misses = set()
    for system in expected:
        names = [f'ci-receipt-{system}-checks-group-{rid}']
        if system == 'aarch64-darwin' and (samples is not None or names[0] not in artifacts):
            names.append(f'ci-receipt-bootstrap-{rid}')
        for name in names:
            bundle, lines = _read(api, artifacts.get(name), 'groups.json')
            if samples is not None:
                samples.extend((system, row) for row in valid_samples(lines))
            if not bundle:
                continue
            try:
                for row in bundle['receipts']:
                    if row['role'] != 'build' or row['group'] != 'checks':
                        continue
                    if row['system'] != system:
                        return {}, None
                    if not row['check']:
                        misses = None  # Aggregate receipts predate per-check reuse.
                    else:
                        if len(row['checks']) != 1 or row['check'] != row['checks'][0]['name']:
                            return {}, None
                        if misses is not None and row.get('reusedFrom') is None:
                            misses.add((system, row['check']))
                    for check in row['checks']:
                        key = system, check['name']
                        drv = check['drvPath']
                        if (key in checks or not CHECK_NAME.fullmatch(key[1])
                                or not drv.startswith('/nix/store/') or not DRV.fullmatch(drv[11:])):
                            return {}, None
                        checks[key] = drv
            except INVALID:
                return {}, None
    if not checks or checks.keys() != {(s, name) for s in expected for name in expected[s]}:
        return {}, None
    return checks, misses


def _runtime(api, rid, artifacts, expected, identities, dispatches):
    if not expected:
        return None
    plan = artifacts.get(f'runtime-plan-{rid}')
    if plan:
        legacy, _ = _read(api, plan, 'runtime-plan.json')
        rows = legacy.get('checks') if isinstance(legacy, dict) else None
    else:
        lanes = [aid for name, aid in artifacts.items() if re.fullmatch(fr'runtime-batch-{rid}-[0-9]+', name)]
        if len(lanes) > 12:  # Bound requests even for an untrusted artifact list.
            return None
        rows = []
        for aid in lanes:
            batch, _ = _read(api, aid, 'batch.json')
            if not isinstance(batch, list):
                return None
            rows.extend(batch)
    try:
        if not isinstance(rows, list) or len(rows) != len(expected) or {r['name'] for r in rows} != expected:
            return None
        identities.update({('x86_64-linux', r['name']): r['artifact']['drvPath'] for r in rows})
        dispatches.update(('x86_64-linux', r['name']) for r in rows
                          if 'build' not in r and 'reusedFrom' not in r)
        return dict(total=len(rows), reused=sum('reusedFrom' in r for r in rows),
                    substituted=sum('build' in r and 'reusedFrom' not in r for r in rows))
    except INVALID:
        return None


def _complete(api, rid, artifacts, checks, expected, resolved):
    """Never classify a workload from just the platforms or batches that finished."""
    for system, names in expected.items():
        if not names or all((system, name) in resolved for name in names):
            continue
        aid = artifacts.get(f'check-inventory-{system}-checks-{rid}')
        inv, _ = _read(api, aid, 'check-inventory.json')
        try:
            for row in inv['runtime']:
                resolved[system, row['name']] = row['drvPath']
        except INVALID:
            return {}
    if resolved.keys() != {(s, name) for s in expected for name in expected[s]}:
        return {}
    if not all(isinstance(d, str) and d.startswith('/nix/store/') and DRV.fullmatch(d[11:])
               for d in resolved.values()):
        return {}
    return checks | resolved if checks and checks.keys().isdisjoint(resolved) else {}


def _workers(api, rid, artifacts, runtime, samples):
    workers = set()
    sampled = 0
    for system, names in runtime.items():
        for name in sorted(names):
            aid = artifacts.get(f'ci-receipt-{system}-runtime-{quote(name, safe="")}-{rid}')
            if not aid:
                continue
            workers.add((system, name))
            if len(workers) <= 32:
                _, lines = _read(api, aid, 'groups.json')
                lines = list(valid_samples(lines))
                if lines:
                    samples.extend((system, line) for line in lines)
                    sampled += 1
    return sampled, workers


def valid_samples(lines):
    # Reject a malformed observation before adding any of its counts.
    for line in lines:
        try:
            row = json.loads(line)
            validate_sample(row)
        except INVALID:
            continue
        yield row


def validate_sample(row):
    for field in ('built', 'substituted'):
        if type(row[field]) is not int or not 0 <= row[field] <= 100000:
            raise ValueError('invalid activity count')
    for field, count in (('buildSeconds', row['built']), ('substitutionSeconds', row['substituted'])):
        if type(row[field]) not in (float, int) or not 0 <= row[field] <= count * 21600:
            raise ValueError('invalid activity seconds')
    if not isinstance(row['drvs'], list) or len(row['drvs']) > row['built']:
        raise ValueError('invalid build list')
    for drv, duration in row['drvs']:
        if not DRV.fullmatch(drv) or type(duration) not in (int, float) or not 0 <= duration <= 21600:
            raise ValueError('invalid build activity')
    if 'evaluation' in row:
        elapsed, rss = row['evaluation'], row['memory']
        if (type(elapsed) not in (int, float) or not 0 <= elapsed <= 21600
                or type(rss) not in (int, float) or not 0 <= rss <= 1048576
                or not isinstance(row.get('base', ''), str) or type(row.get('cold', False)) is not bool):
            raise ValueError('invalid evaluation')


def _activities(result, samples):
    counts, seconds, evaluations, peaks = Counter(), Counter(), Counter(), Counter()
    built = substituted = 0
    bases = set()
    cold = set()
    build_time = substitute_time = 0
    for system, row in samples:
        built += row['built']
        substituted += row['substituted']
        build_time += row['buildSeconds']
        substitute_time += row['substitutionSeconds']
        for drv, duration in row['drvs']:
            counts[drv] += 1
            seconds[drv] += duration
        if 'evaluation' in row:
            evaluations[system] += row['evaluation']
            peaks[system] = max(peaks[system], row['memory'])
            bases.add(row.get('base'))
            cold.add(row.get('cold'))
    result.update(built=built, substituted=substituted,
                  buildSeconds=round(build_time, 3), substitutionSeconds=round(substitute_time, 3),
                  evaluationSeconds=round(sum(evaluations.values()), 3) if evaluations else None,
                  vmBuilds=sum(n for drv, n in counts.items() if drv[33:].startswith('vm-test-run-')),
                  duplicates=built - len(counts) if built == sum(counts.values()) else None,
                  expensive=[dict(name=DRV.fullmatch(drv)[1], seconds=round(duration, 3), count=counts[drv])
                             for drv, duration in seconds.most_common(10)],
                  platforms=[dict(name=s, evaluation=round(t, 3), memory=peaks[s]) for s, t in evaluations.items()])
    if cold == {True} and result['reused'] == 0:
        result['workload'] = 'cold'
    return bases.pop() if len(bases) == 1 else None


def collect(run, api):
    rid = run['id']
    artifacts = _artifacts(api, rid)
    samples = []
    expected, vms = _inventory(api, rid, artifacts)
    checks, misses = _checks(api, rid, artifacts, expected, samples)
    reused = len(checks) - len(misses) if misses is not None else None
    resolved, dispatches = {}, set()
    runtime = _runtime(api, rid, artifacts, vms.get('x86_64-linux'), resolved, dispatches)
    sampled, workers = _workers(api, rid, artifacts, vms, samples)
    if not (checks or runtime or samples):
        return None
    result = dict(workload='unknown', total=len(checks) or None, reused=reused, changed=None, invalidated=[],
                  unchangedMisses=None, repeatDispatches=None,
                  compared=None, removed=None, runtimeSampled=None, runtimeWorkers=None, vmBuilds=None,
                  buildSeconds=None, substitutionSeconds=None, evaluationSeconds=None,
                  built=None, substituted=None, duplicates=None, expensive=[], platforms=[], runtime=runtime)
    base = run.get('base_sha')
    if samples:
        recorded = _activities(result, samples)
        result.update(runtimeSampled=sampled, runtimeWorkers=len(workers))
        base = base or recorded
    if not isinstance(base, str) or not re.fullmatch('[0-9a-f]{40}', base):
        return result
    result['baseSha'] = base
    if not checks:
        return result
    checks = _complete(api, rid, artifacts, checks, vms, resolved)
    if not checks:
        return result
    return compare(result, api, checks, misses, dispatches, workers)


def refresh_comparison(prior, api):
    # Only the base can change. Never re-read expiring PR artifacts or
    # replace the original measurements with a later partial sample.
    result = prior.copy()
    pending = result.pop('pendingBase')
    checks = {(s, name): '/nix/store/' + drv for s, name, drv in pending['checks']}
    misses = {tuple(k) for k in pending['misses']} if pending['misses'] is not None else None
    return compare(result, api, checks, misses, {tuple(k) for k in pending['dispatches']},
                   {tuple(k) for k in pending['workers']})


def compare(result, api, checks, misses, dispatches, workers):
    base = result['baseSha']
    # Only compare with the actual PR base, not a nearby run or today's main.
    endpoint = f'actions/workflows/ci.yml/runs?branch=main&event=push&head_sha={base}&per_page=3'
    for prior in api(endpoint)['workflow_runs']:
        if prior['head_sha'] == base and prior['conclusion'] is None:
            result['pendingBase'] = dict(checks=[[s, n, drv[11:]] for (s, n), drv in checks.items()],
                                         misses=sorted(misses) if misses is not None else None,
                                         dispatches=sorted(dispatches), workers=sorted(workers))
        if prior['head_sha'] == base and prior['conclusion'] == 'success':
            artifacts = _artifacts(api, prior['id'])
            expected, vms = _inventory(api, prior['id'], artifacts)
            prior_fast, _ = _checks(api, prior['id'], artifacts, expected)
            prior_runtime = {}
            previous = _complete(api, prior['id'], artifacts, prior_fast, vms, prior_runtime)
            if previous:
                result.pop('pendingBase', None)
                if misses is not None:
                    result['unchangedMisses'] = [f'{s}: {name}' for s, name in sorted(misses)
                                                 if prior_fast.get((s, name)) == checks[s, name]]
                if result['runtime']:
                    repeats = {key for key in dispatches if prior_runtime.get(key) == checks[key]}
                    # A planned miss alone doesn't confirm that a worker ran.
                    if repeats <= workers:
                        result['repeatDispatches'] = [f'{s}: {name}' for s, name in sorted(repeats)]
                keys = checks.keys() | previous.keys()
                changed = sorted(key for key in keys if previous.get(key) != checks.get(key))
                result.update(changed=len(changed), compared=len(keys), removed=len(keys) - len(checks),
                              invalidated=[f'{s}: {name}' + (' (removed)' if (s, name) not in checks else '')
                                           for s, name in changed[:10]])
                if result['workload'] != 'cold':
                    result['workload'] = 'unchanged' if not changed else 'narrow' if len(changed) * 5 <= len(keys) else 'broad'
            break
    return result
