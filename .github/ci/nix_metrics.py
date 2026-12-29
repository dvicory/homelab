"""Read optional CI observations, never execution evidence for the verifier."""
from collections import Counter
from functools import cache
from io import BytesIO
import json
import re
from zipfile import BadZipFile, ZipFile, ZIP_DEFLATED, ZIP_STORED
import zlib
from urllib.parse import quote, unquote

from evidence import FORMAT, proof_name
from verify import executed, inactive_darwin_slots

DRV = re.compile(r'[0-9abcdfghijklmnpqrsvwxyz]{32}-([A-Za-z0-9+._?=-]{1,207})\.drv')
CHECK_NAME = re.compile(r'(?!.*nix/store/)(?!.*\.\.)(?!.*//)[A-Za-z0-9+._@=-][A-Za-z0-9+._@=/:-]{0,127}')
INVALID = (AttributeError, KeyError, TypeError, ValueError, RecursionError, IndexError)
INVALID_ARCHIVE = INVALID + (BadZipFile, RuntimeError, EOFError, zlib.error)
MAX_DRVS = 512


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


def _read(api, aid, filename, *, sidecar=True):
    if not aid:
        return None, []
    data = api(f'actions/artifacts/{aid}/zip', binary=True)
    if len(data) > 262144:
        return None, []
    lines = []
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
            if sidecar and filename == 'groups.json' and 'nix.jsonl' in names:
                try:
                    raw = member('nix.jsonl')
                    lines = list(BytesIO(raw)) if raw.count(b'\n') + (not raw.endswith(b'\n')) <= 2048 else None
                except INVALID_ARCHIVE:
                    lines = None
            if filename == 'groups.json' and filename not in names:
                # Older group receipts recorded individual identities under checks.
                result = {'receipts': [json.loads(member('ci-receipt.json'))]}
            else:
                result = json.loads(member(filename))
            return result, lines
    except INVALID_ARCHIVE:
        return None, lines  # A partial worker may have uploaded only the sidecar.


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


def _checks(api, rid, artifacts, expected, *, current=False):
    # A fully reused Darwin group is recorded by the bootstrap planner instead.
    checks = {}
    misses = set()
    for system in expected:
        names = [f'ci-receipt-{system}-checks-group-{rid}']
        if system == 'aarch64-darwin' and (current or names[0] not in artifacts):
            names.append(f'ci-receipt-bootstrap-{rid}')
        for name in names:
            bundle, _ = _read(api, artifacts.get(name), 'groups.json', sidecar=False)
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


def job_id(jobs, system, group, check, attempt):
    if type(attempt) is not int or attempt <= 0:
        return None
    def matches(name):
        if group == 'bootstrap':
            return system in ('aarch64-darwin', 'aarch64-linux') and name == 'Resolve Darwin outputs and prepare the builder'
        if group == 'checks':
            return name in (f'checks ({system})', f'Checks and outputs ({system})')
        if group == 'runtime' and check:
            return re.fullmatch(r'(?:runtime \([0-9]+\) / )?' + re.escape(f'{check} ({system})'), name)
        return False

    candidates = [j.get('id') for j in jobs if type(j.get('run_attempt')) is int
                  and j['run_attempt'] == attempt and j.get('conclusion') != 'skipped'
                  and isinstance(j.get('name'), str) and matches(j['name'])]
    if len(candidates) == 1 and type(candidates[0]) is int and candidates[0] > 0:
        return candidates[0]


def _attempt(bundle, system, group, check, latest):
    # Reused receipts carry the source run's attempt, not this worker's.
    if type(latest) is not int or latest < 1:
        return None
    receipts = bundle.get('receipts', []) if isinstance(bundle, dict) else []
    attempt = None
    if not isinstance(receipts, list):
        return None
    for row in receipts:
        if not isinstance(row, dict):
            return None
        if row.get('reusedFrom') is not None or 'attempt' not in row:
            continue
        if group == 'bootstrap':
            if (row.get('role') != 'bootstrap' or row.get('system') != 'aarch64-linux'
                    or row.get('group') != 'darwinLinuxBuilder' or row.get('check') != ''):
                continue
        elif (row.get('role') != 'build' or row.get('system') != system or row.get('group') != group
              or (group == 'runtime' and row.get('check') != check)):
            continue
        value = row['attempt']
        if type(value) is not int or not 1 <= value <= latest or attempt not in (None, value):
            return None
        attempt = value
    return attempt or (1 if latest == 1 else None)


def _workers(api, run, artifacts, jobs, result, runtime, workers):
    # Read sidecars independently: a failed run may have no complete inventory.
    rid = run['id']
    groups = sampled = 0
    for name, aid in sorted(artifacts.items()):
        if name == f'ci-receipt-bootstrap-{rid}':
            system, group, check = 'aarch64-darwin', 'bootstrap', None
        else:
            match = re.fullmatch(fr'ci-receipt-([a-z0-9_]+-[a-z0-9_]+)-(checks-group|runtime-(.+))-{rid}', name)
            if not match or len(match[1]) > 48:
                continue
            system, group, check = match[1], 'checks', None
            if match[3]:
                group, check = 'runtime', unquote(match[3])
                if not CHECK_NAME.fullmatch(check) or quote(check, safe='') != match[3]:
                    continue
                if runtime and check not in runtime.get(system, ()):
                    continue
                workers.add((system, check))
            else:
                groups += 1
            if (group == 'runtime' and len(workers) > 32) or (group == 'checks' and groups > 8):
                result['activitiesTruncated'] = True
                continue
        bundle, lines = _read(api, aid, 'groups.json')
        if lines is None:
            result['activitiesTruncated'] = True
            continue
        if group == 'bootstrap' and lines and run.get('run_attempt') != 1:
            receipt, _ = _read(api, aid, 'ci-receipt.json')
            if receipt:
                bundle = {'receipts': [receipt]}
        activity = None
        for row in valid_samples(lines):
            if activity is None:
                attempt = _attempt(bundle, system, group, check, run.get('run_attempt'))
                activity = dict(system=system, group=group, check=check, attempt=attempt,
                                jobId=job_id(jobs, system, group, check, attempt), drvs=[],
                                built=0, substituted=0, buildSeconds=0, substitutionSeconds=0,
                                evaluationSeconds=None, memory=None)
                result['activities'].append(activity)
                sampled += group == 'runtime'
            yield activity, row
    if result['activities'] and (runtime or workers):
        result.update(runtimeSampled=sampled, runtimeWorkers=len(workers))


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
                or (row.get('base') is not None and not isinstance(row['base'], str))
                or type(row.get('cold', False)) is not bool):
            raise ValueError('invalid evaluation')


def _activities(result, samples):
    counts, seconds, evaluations, peaks = Counter(), Counter(), Counter(), Counter()
    built = substituted = 0
    bases = set()
    cold = set()
    build_time = substitute_time = 0
    remaining = MAX_DRVS
    for activity, row in samples:
        system = activity['system']
        for field in ('built', 'substituted', 'buildSeconds', 'substitutionSeconds'):
            activity[field] += row[field]
        built += row['built']
        substituted += row['substituted']
        build_time += row['buildSeconds']
        substitute_time += row['substitutionSeconds']
        for drv, duration in row['drvs']:
            counts[drv] += 1
            seconds[drv] += duration
            if remaining:
                activity['drvs'].append((drv, duration))
                remaining -= 1
            else:
                result['activitiesTruncated'] = True
        if 'evaluation' in row:
            activity['evaluationSeconds'] = (activity['evaluationSeconds'] or 0) + row['evaluation']
            activity['memory'] = max(activity['memory'] or 0, row['memory'])
            evaluations[system] += row['evaluation']
            peaks[system] = max(peaks[system], row['memory'])
            bases.add(row.get('base'))
            cold.add(row.get('cold'))
    if not result['activities']:
        return None
    for activity in result['activities']:
        for field in ('buildSeconds', 'substitutionSeconds', 'evaluationSeconds'):
            if activity[field] is not None:
                activity[field] = round(activity[field], 3)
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


def collect(run, api, jobs=()):
    from members import observe

    api = cache(api)  # Share archive downloads across filenames and observers for this run only.
    def read(aid, filename):
        return _read(api, aid, filename, sidecar=False)[0]

    rid = run['id']
    artifacts = _artifacts(api, rid)
    bootstrap = f'ci-receipt-bootstrap-{rid}'
    incomplete = False
    if run.get('event') == 'pull_request' and run.get('run_attempt', 1) > 1:
        try:
            inactive = inactive_darwin_slots(read(artifacts.get(bootstrap), 'groups.json'), rid)
        except (AttributeError, ValueError):
            # Only grouped workers depend on the bootstrap layout. Runtime
            # receipts have their own dispatch and survive a failed replan.
            inactive = {name for name in artifacts
                        if name == bootstrap or name.startswith('check-inventory-aarch64-darwin-')
                        or (name.startswith('ci-receipt-aarch64-darwin-')
                            and not name.startswith('ci-receipt-aarch64-darwin-runtime-'))}
            incomplete = bool(inactive)
        for name in inactive:
            artifacts.pop(name, None)
    expected, vms = _inventory(api, rid, artifacts)
    checks, misses = _checks(api, rid, artifacts, expected, current=True)
    reused = len(checks) - len(misses) if misses is not None else None
    resolved, dispatches = {}, set()
    runtime = _runtime(api, rid, artifacts, vms.get('x86_64-linux'), resolved, dispatches)
    result = dict(workload='unknown', total=len(checks) or None, reused=reused, changed=None, invalidated=[],
                  unchangedMisses=None, repeatDispatches=None,
                  compared=None, removed=None, runtimeSampled=None, runtimeWorkers=None, vmBuilds=None,
                  buildSeconds=None, substitutionSeconds=None, evaluationSeconds=None,
                  built=None, substituted=None, duplicates=None, expensive=[], platforms=[], runtime=runtime)
    result.update(activities=[], activitiesTruncated=False, membersTruncated=False)
    result['members'] = observe(run, artifacts, read, jobs, coverage=result)
    if incomplete:
        result.update(activitiesTruncated=True, membersTruncated=True)
    workers = set()
    recorded = _activities(result, _workers(api, run, artifacts, jobs, result, vms, workers))
    if run.get('event') in ('push', 'schedule'):
        proof = read(artifacts.get(proof_name(run['run_attempt'])), 'proof.json')
        if (isinstance(proof, dict) and proof.get('format') == FORMAT
                and proof.get('run') == str(rid) and type(proof.get('attempt')) is int
                and proof.get('attempt') == run['run_attempt'] and proof.get('source') == run['head_sha']
                and proof.get('event') == run['event'] and type(proof.get('partial', False)) is bool
                and isinstance(proof.get('builds'), list) and isinstance(proof.get('results'), dict)
                and isinstance(proof.get('failed', []), list)):
            result['publication'] = dict(partial=proof.get('partial', False), builds=len(proof['builds']),
                                         native=len(proof['results']), failed=len(proof.get('failed', [])))
    if not (checks or runtime or result['activities'] or result['members'] or result.get('publication')):
        return None
    base = run.get('base_sha') or recorded
    if run.get('event') in ('push', 'schedule') or not isinstance(base, str) or not re.fullmatch('[0-9a-f]{40}', base):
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
