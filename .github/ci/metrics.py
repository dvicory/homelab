"""Read GitHub metadata on main. Only normalized observations reach Pages."""
from bisect import bisect_left, bisect_right
import json
from datetime import datetime, timedelta, timezone
from pathlib import Path
import re
import subprocess
import sys

from evidence import REPO, _timestamp


PULLS = '''query($endCursor:String){repository(owner:"dvicory", name:"homelab"){
  pullRequests(first:25,after:$endCursor,orderBy:{field:CREATED_AT,direction:DESC}){
    pageInfo{hasNextPage endCursor}
    nodes{number title createdAt closedAt mergedAt headRefName headRefOid headRepository{nameWithOwner}
      author{login} reviews(first:100){nodes{submittedAt state author{__typename login}} pageInfo{hasNextPage}}
      files(first:100){nodes{path} pageInfo{hasNextPage endCursor}}}
  }
}}'''
FILES = '''query($number:Int!, $after:String!){repository(owner:"dvicory", name:"homelab"){
  pullRequest(number:$number){files(first:100,after:$after){nodes{path} pageInfo{hasNextPage endCursor}}}
}}'''
GATE = 'Required CI'
NIGHTLY = 'Nightly independent CI'
GATES = ('All required CI', GATE, NIGHTLY)
SCHEMA = 1
CAPACITY = 'The job was not acquired by Runner of type hosted even after multiple attempts'


def api(endpoint, *, binary=False):
    data = subprocess.check_output(['gh', 'api', f'repos/{REPO}/{endpoint}'])
    return data if binary else json.loads(data)


def stamp(value):
    return int(_timestamp(value)) if value else None


def changed_paths(pr):
    page = pr['files']
    while True:
        yield from (f['path'] for f in page['nodes'])
        if not page['pageInfo']['hasNextPage']:
            return
        result = subprocess.check_output(['gh', 'api', 'graphql', '-f', f'query={FILES}',
                                          '-F', f"number={pr['number']}", '-f', f"after={page['pageInfo']['endCursor']}"])
        page = json.loads(result)['data']['repository']['pullRequest']['files']


def pull(pr):
    created = stamp(pr['createdAt'])
    result = dict(number=pr['number'], created=created, merged=stamp(pr['mergedAt']), review=None, bot=None)
    if pr['author'] and not pr['reviews']['pageInfo']['hasNextPage']:
        for review in pr['reviews']['nodes']:
            author = review['author']
            if (author and author['login'] != pr['author']['login'] and review['state'] != 'PENDING'
                    and review['submittedAt'] and author['__typename'] in ('Bot', 'User')):
                field = 'bot' if author['__typename'] == 'Bot' else 'review'
                elapsed = stamp(review['submittedAt']) - created
                if result[field] is None or result[field] > elapsed:
                    result[field] = elapsed
    result['ci'] = bool(result['merged'] and any(path.startswith((
        '.github/ci/', '.github/workflows/ci.yml', '.github/workflows/runtime.yml',
        '.github/workflows/cache-packages.yml',
        'modules/flake/ci.nix', 'modules/den/policies/verification.nix')) for path in changed_paths(pr)))
    if result['ci']:
        result['title'] = pr['title'][:120]
    return result


def associate(run, pulls):
    # GitHub may remove the PR link after merge. Do not infer a historical base
    # SHA from a PR's current base, or match a reused branch across PRs.
    if len(run['pull_requests']) == 1:
        return run['pull_requests'][0]['number']
    matches = [p['number'] for p in pulls if p['headRefName'] == run['head_branch']
               and p['headRepository'] and run['head_repository']
               and p['headRepository']['nameWithOwner'] == run['head_repository']['full_name']
               and (p['headRefOid'] == run['head_sha'] or
                    p['createdAt'] <= run['created_at'] <= (p['closedAt'] or run['created_at']))]
    return matches[0] if len(matches) == 1 else None


def executions(jobs):
    # filter=all repeats successful jobs on partial retries under NEW job ids.
    seen = set()
    for job in sorted(jobs, key=lambda j: j['run_attempt']):
        key = (job['name'], job['runner_id'], job['started_at'], job['completed_at'])
        if job['conclusion'] != 'skipped' and job['completed_at'] and key not in seen:
            yield job
            seen.add(key)


def phase(name):
    if name.startswith(('Run complete declared', 'Run native', 'Run acceptance')):
        return 'Tests'
    if name.startswith(('Evaluate ', 'Read configured platforms', 'Compare the PR inventory')):
        return 'Evaluation'
    if name.startswith(('Build', 'Verify exact hits', 'Verify main receipts', 'Select unresolved Darwin')):
        return 'Nix + build'
    if name.startswith(('Install ', 'Configure ', 'Prepare ', 'Set up ', 'Pre ', 'Check out ', 'Enable ')):
        return 'Setup'
    return 'Other'


def finish_path(created, attempts, capacity):
    """Partition elapsed time, not runner-seconds. Do not invent upstream DAG edges."""
    path = []
    cursor = created

    def until(end, name, job=None):
        nonlocal cursor
        if end > cursor:
            ident = job['id'] if job else None
            if path and (path[-1]['name'], path[-1]['id']) == (name, ident):
                path[-1]['seconds'] += end - cursor
            else:
                path.append(dict(name=name, seconds=end - cursor, id=ident,
                                 job=job['name'][:120] if job else None))
            cursor = end

    for i, jobs in enumerate(attempts):
        if not jobs:
            continue
        if i:
            until(min(stamp(j['created_at']) for j in jobs), 'Retry wait')
        # Older runs had a second, serial accounting job before Required CI.
        gates = sorted((j for j in jobs if j['name'] in GATES), key=lambda j: j['completed_at'])
        end = stamp(gates[0]['created_at']) if gates else max(stamp(j['completed_at']) for j in jobs)
        worker = max((j for j in jobs if j['name'] not in GATES and stamp(j['completed_at']) <= end),
                     key=lambda j: j['completed_at'], default=None)
        if worker:
            stop = stamp(worker['completed_at'])
            until(min(stop, stamp(worker['created_at'])), 'Upstream')
            if worker['runner_id'] and worker['started_at']:
                until(min(stop, stamp(worker['started_at'])), 'Queue', worker)
                for step in worker['steps']:
                    if step['conclusion'] == 'skipped' or not step['started_at'] or not step['completed_at']:
                        continue
                    until(min(stop, stamp(step['started_at'])), 'Other', worker)
                    until(min(stop, stamp(step['completed_at'])), phase(step['name']), worker)
            until(stop, 'Capacity' if worker['id'] in capacity else 'Other', worker)
        for gate in gates:
            end = stamp(gate['completed_at'])
            until(min(end, stamp(gate['created_at'])), 'Upstream')
            if gate['started_at']:
                until(min(end, stamp(gate['started_at'])), 'Queue', gate)
            until(end, 'Gate', gate)
    return path


def job_label(name):
    # Batch assignment is not part of a test's identity. Keep resolver lanes distinct.
    return re.sub(r'^runtime \(\d+\) / (?!resolve$)', '', name)[:120]


def job_times(attempts, created):
    """One successful worker sample per name and run, excluding copied jobs."""
    samples = {}
    for jobs in attempts:
        for j in jobs:
            if j['name'] in GATES or j['conclusion'] != 'success' or not j['runner_id'] or not j['started_at']:
                continue
            name = job_label(j['name'])
            seconds = max(0, stamp(j['completed_at']) - stamp(j['started_at']))
            if name not in samples or seconds > samples[name]['seconds']:
                samples[name] = dict(job=name, seconds=seconds, id=j['id'])
    # Only attribute the time when the final worker was alone.
    # Parallel work, time before release and the gap between attempts do not count.
    final = attempts[-1]
    gates = [stamp(j['created_at']) for j in final if j['name'] in GATES]
    if gates:
        end = min(gates)
        workers = sorted((j for j in final if j['name'] not in GATES and stamp(j['completed_at']) <= end),
                         key=lambda j: j['completed_at'])
        if workers:
            last = workers[-1]
            if last['conclusion'] == 'success' and last['runner_id'] and last['started_at']:
                start = max(created, stamp(last['created_at']))
                if len(workers) > 1:
                    start = max(start, stamp(workers[-2]['completed_at']))
                delay = stamp(last['completed_at']) - start
                if delay > 0:
                    samples[job_label(last['name'])].update(delay=delay, queued=max(0, stamp(last['started_at']) - start))
    return list(samples.values())


def measure(run, jobs, number, capacity):
    created = stamp(run['created_at'])
    completed = None
    attempts = [[] for _ in range(run['run_attempt'])]
    if any(not 1 <= j['run_attempt'] <= len(attempts) for j in jobs):
        raise ValueError('Workflow attempt changed while fetching jobs')
    runner = 0
    failures = []
    feedback = None
    for j in executions(jobs):
        completed = max(completed or created, stamp(j['completed_at']))
        attempts[j['run_attempt'] - 1].append(j)
        seconds = 0
        if j['runner_id'] and j['started_at']:
            seconds = max(0, stamp(j['completed_at']) - stamp(j['started_at']))
            runner += seconds
        unassigned = j['id'] in capacity
        if j['name'] in GATES or (not unassigned and j['conclusion'] not in ('failure', 'timed_out')):
            continue
        step = next((s for s in j['steps'] if s['conclusion'] in ('failure', 'timed_out')), {})
        when = stamp(step.get('completed_at') or j['completed_at']) - created
        if j['runner_id'] and step.get('completed_at'):
            feedback = when if feedback is None else min(feedback, when)
        recovered = any(k['name'] == j['name'] and k['conclusion'] == 'success'
                        and k['run_attempt'] > j['run_attempt'] for k in jobs)
        cause = 'Capacity' if unassigned else 'Timeout' if j['conclusion'] == 'timed_out' else 'Unknown'
        failures.append(dict(job=job_label(j['name']), step=step.get('name', 'Runner assignment' if unassigned else 'Job failed')[:100],
                             id=j['id'], recovered=recovered, cause=cause, at=when, seconds=seconds,
                             wait=max(0, when + created - stamp(j['created_at'])) if unassigned else 0))
    verdict = NIGHTLY if run.get('event') == 'schedule' else GATE
    # Carried gates still decide the verdict, but do not consume runner time.
    gates = [None] * len(attempts)
    for j in jobs:
        if j['name'] == verdict and j['conclusion'] != 'skipped' and j['completed_at']:
            gates[j['run_attempt'] - 1] = j
    end = gates[-1]['completed_at'] if gates[-1] else None
    first_green = min((stamp(g['completed_at']) for g in gates if g and g['conclusion'] == 'success'), default=None)
    if end:
        attempts = [[j for j in group if j['completed_at'] <= end] for group in attempts]
    path = finish_path(created, attempts, capacity)
    elapsed = sum(p['seconds'] for p in path)
    def outcome(gate):
        status = (gate or {}).get('conclusion', 'other')
        return 'failure' if status == 'timed_out' else status

    state, first = outcome(gates[-1]), outcome(gates[0])
    if run['conclusion'] == 'cancelled':
        state = 'cancelled'
        if len(attempts) == 1:
            first = 'cancelled'
    retry = stamp(end) - stamp(gates[0]['completed_at']) if len(gates) > 1 and gates[0] and end else None
    return dict(id=run['id'], number=number, created=created, state=state, attempts=len(attempts),
                first=first, firstGreenAt=first_green, elapsed=elapsed, completed=completed, feedback=feedback,
                retry=retry, runner=runner, superseded=False, timings=job_times(attempts, created),
                failures=failures, path=path, nix=None)


def capacity_jobs(run, jobs):
    # Superseding a PR can cancel an entire unassigned matrix. Don't fetch
    # an annotation per slot or mistake that cancellation for an outage.
    cancelled = run['run_attempt'] if run['conclusion'] == 'cancelled' else None
    confirmed = set()
    for j in executions(jobs):
        if (j['run_attempt'] == cancelled or j['conclusion'] not in ('cancelled', 'failure')
                or j['runner_id'] or j['steps']):
            continue
        check = (j.get('check_run_url') or '').rsplit('/', 1)[-1]
        if not check.isdecimal():
            continue
        try:
            notes = api(f'check-runs/{check}/annotations')
        except subprocess.CalledProcessError:
            continue  # Missing annotations don't invalidate the job timings.
        if any(n['annotation_level'] == 'failure' and n['message'] == CAPACITY for n in notes):
            confirmed.add(j['id'])
    return confirmed


def mark_superseded(runs):
    latest = {}
    for run in sorted(runs, key=lambda r: r['created'], reverse=True):
        number = run['number']
        if number is not None:
            run['superseded'] = (run['state'] == 'cancelled' and number in latest
                                 and latest[number] <= run['created'] + run['elapsed'])
            latest[number] = run['created']


def pages(endpoint, key):
    # GitHub can reject large job pages, especially on partial retries.
    count = 0
    for page in range(1, 21):
        result = api(f'{endpoint}&per_page=50&page={page}')
        yield from result[key]
        count += len(result[key])
        if count >= result['total_count']:
            return
    raise ValueError(f'Incomplete GitHub result: {endpoint}')


def worker_times(jobs):
    """Step wall times and Nix activity times overlap. Don't add them together."""
    for job in executions(jobs):
        assigned = stamp(job['started_at']) if job['runner_id'] else None
        ready, done = stamp(job['created_at']), stamp(job['completed_at'])
        phases = {}
        for step in job['steps']:
            if step['conclusion'] == 'skipped' or not step['started_at'] or not step['completed_at']:
                continue
            key = phase(step['name'])
            phases[key] = phases.get(key, 0) + max(0, stamp(step['completed_at']) - stamp(step['started_at']))
        yield dict(id=job['id'], job=job_label(job['name']), attempt=job['run_attempt'],
                   state=job['conclusion'], ready=ready, started=assigned, completed=done,
                   queueSeconds=max(0, (assigned or done) - ready), phases=phases)


def mark_overlap(rows):
    # Completed workflow windows only. Queues and retry waits can overlap
    # without concurrent execution; this is not a runner utilization count.
    # A carried green gate may precede the last worker on a later attempt.
    windows = [(r['created'], r['completed']) for r in rows
               if r.get('completed') is not None and r['completed'] > r['created']]
    starts = sorted(t for t, _ in windows)
    ends = sorted(t for _, t in windows)
    for r in rows:
        t, end = r['created'], r.get('completed')
        if end is None:
            r['overlappingRuns'] = None
        else:
            r['overlappingRuns'] = bisect_left(starts, end) - bisect_right(ends, t) - 1 if end > t else 0


def recent(now):
    # Filtered Actions endpoints cap results at 1,000. Split by time rather
    # than silently dropping older runs. Keep enough for two 90-day windows.
    start = (now - timedelta(days=180)).date()
    end = now.date()
    while end >= start:
        since = max(start, end - timedelta(days=13))
        for run in pages(f'actions/workflows/ci.yml/runs?status=completed&created={since}..{end}', 'workflow_runs'):
            if run['event'] == 'pull_request' or (run['event'] in ('push', 'schedule') and run['head_branch'] == 'main'):
                yield run
        end = since - timedelta(days=1)


def provenance(run, previous):
    # Local reusable workflows run at the caller's revision. A PR head is
    # not that revision: GitHub normally runs the synthetic merge commit.
    locals_ = [w for w in run.get('referenced_workflows') or []
               if w['path'] == f"{REPO}/.github/workflows/security.yml@{w['sha']}"
               and re.fullmatch('[0-9a-f]{40}', w['sha'])]
    workflow = locals_[0] if len(locals_) == 1 else {}
    refs = run['pull_requests'] if run['event'] == 'pull_request' else []
    base = refs[0]['base']['sha'] if len(refs) == 1 else None
    if not base and previous and previous['baseSource'] == 'github':
        base = previous['baseSha']
    # GitHub drops the PR link after merge. Only use a synthetic merge
    # whose second parent is this run's actual PR head.
    if not base and run['event'] == 'pull_request' and re.fullmatch(r'refs/pull/\d+/merge', workflow.get('ref') or ''):
        try:
            parents = api(f"git/commits/{workflow['sha']}")['parents']
        except subprocess.CalledProcessError:
            parents = []
        if len(parents) == 2 and parents[1]['sha'] == run['head_sha']:
            base = parents[0]['sha']
    return dict(event=run['event'], headSha=run['head_sha'], workflow=run['path'],
                workflowSha=workflow.get('sha') or (previous or {}).get('workflowSha'),
                baseSha=base, baseSource='github' if base else None)


def diagnose(rows):
    from diagnosis import cause

    # Independent of artifact backfill: a deferred log read doesn't require
    # another jobs download or a new Nix comparison.
    budget = 24
    pending = 0
    for row in rows:
        for event in row['failures']:
            if event['cause'] != 'Unknown' or not event.get('diagnosesLeft', 2):
                continue
            remaining = event.get('diagnosesLeft', 2)
            if budget:
                budget -= 1
                label = cause(event['id'], event['step'])
                if label is not None:
                    event['cause'] = label
                remaining = remaining - 1 if label is None else 0
            event['diagnosesLeft'] = remaining
            pending += remaining > 0
    return pending


def update(history, pulls, now, directory):
    if history and history.get('schemaVersion') != SCHEMA:
        raise ValueError('Incompatible CI history schema')
    from nix_metrics import collect, refresh_comparison

    runs = {row['id']: row for key in ('runs', 'independent') for row in history.get(key, [])}
    (directory / 'runs').mkdir(exist_ok=True)
    # Backfill progressively within the repository's Actions API allowance.
    # A rerun replaces its old observation; never count both as PR iterations.
    pending = False
    requests = 0

    def artifact_api(endpoint, **options):
        nonlocal requests
        requests += 1
        return api(endpoint, **options)

    added = 0
    for run in recent(now):
        ident = run['id']
        previous = runs.get(ident)
        same_attempt = previous and previous['attempts'] == run['run_attempt']
        # A cancellation before dispatch has a known empty job list but no end time.
        indexed = same_attempt and previous.get('detail') and 'completed' in previous
        if indexed and not (previous['nix'] or {}).get('pendingBase'):
            continue
        if added >= 32 or requests >= 300:
            pending = True
            break
        added += 1
        try:
            if indexed:
                runs[ident] = previous | {'nix': refresh_comparison(previous['nix'], artifact_api)}
                continue
            jobs = list(pages(f'actions/runs/{ident}/jobs?filter=all', 'jobs'))
            number = associate(run, pulls) if run['event'] == 'pull_request' else None
            # A retry can change recovery status but not the original job's
            # diagnosis. Its log and runner annotations may have expired.
            known = {f['id']: f for f in previous['failures']} if previous else {}
            capacity = {i for i, f in known.items() if f['cause'] == 'Capacity'}
            row = measure(run, jobs, number, capacity | capacity_jobs(run, jobs))
            for failure in row['failures']:
                prior = known.get(failure['id'])
                if prior and failure['cause'] == 'Unknown':
                    failure['cause'] = prior['cause']
                    if 'diagnosesLeft' in prior:
                        failure['diagnosesLeft'] = prior['diagnosesLeft']
            row.update(provenance(run, previous if previous and previous['headSha'] == run['head_sha'] else None))
            if row['state'] != 'cancelled':
                row['nix'] = collect(run | dict(base_sha=row['baseSha']), artifact_api, list(executions(jobs)))
                if same_attempt and previous['nix']:
                    # Adding worker details to a pre-existing history row
                    # must not replace measured values with partial samples.
                    row['nix'] = (row['nix'] or {}) | previous['nix']
                if row['nix']:
                    row['nix']['scope'] = 'run'
                if not row['baseSha'] and (row['nix'] or {}).get('baseSha'):
                    row.update(baseSha=row['nix']['baseSha'], baseSource='telemetry')
            row['detail'] = f'runs/{ident}.json'
            nix = row['nix'] or {}
            # Deferred base comparisons update only the index. Old receipts
            # may have expired by then; never overwrite this attempt's detail.
            if not same_attempt or not previous.get('detail'):
                detail = dict(schemaVersion=SCHEMA, id=ident, attempts=run['run_attempt'],
                              jobs=list(worker_times(jobs)), members=nix.get('members'),
                              activities=nix.get('activities'), activitiesTruncated=nix.get('activitiesTruncated'),
                              membersTruncated=nix.get('membersTruncated'))
                (directory / row['detail']).write_text(json.dumps(detail, separators=(',', ':'), allow_nan=False) + '\n')
            nix.pop('members', None)
            nix.pop('activities', None)
        except (subprocess.CalledProcessError, ValueError) as error:
            print(f'Incomplete API response for run {ident}: {error}', file=sys.stderr)
            pending = True
            continue
        runs[ident] = row
    all_rows = sorted(runs.values(), key=lambda r: r['created'], reverse=True)
    mark_overlap(all_rows)
    rows = [r for r in all_rows if r['event'] == 'pull_request']
    independent = [r for r in all_rows if r['event'] != 'pull_request']
    mark_superseded(rows)
    coverage = dict(runs=len(rows), independent=len(independent),
                    withDetail=sum(bool(r.get('detail')) for r in all_rows),
                    withBase=sum(r['baseSha'] is not None for r in rows),
                    pendingDiagnoses=diagnose(all_rows),
                    withWorkflow=sum(r['workflowSha'] is not None for r in rows),
                    withNix=sum(r['nix'] is not None for r in rows),
                    withTimings=sum((r['nix'] or {}).get('buildSeconds') is not None for r in rows),
                    pendingBase=sum(bool((r['nix'] or {}).get('pendingBase')) for r in rows))
    return dict(schemaVersion=SCHEMA, updated=int(now.timestamp()), coverage=coverage,
                runs=rows, independent=independent, pulls=list(map(pull, pulls)), backfill=pending)


def render(history, now):
    template = Path(__file__).with_name('dashboard.html').read_text()
    # Job names and PR titles are untrusted, including in a JSON script tag.
    data = json.dumps({**history, 'independent': [], 'updated': int(now.timestamp())},
                      separators=(',', ':'), allow_nan=False)
    return template.replace('__METRICS_DATA__', data.replace('<', r'\u003c'))


if __name__ == '__main__':
    directory = Path(sys.argv[1])
    directory.mkdir(exist_ok=True)
    archive = directory / 'history.json'
    previous = json.loads(archive.read_bytes()) if archive.exists() else {}
    now = datetime.now(timezone.utc)
    records = json.loads(subprocess.check_output(
        ['gh', 'api', 'graphql', '--paginate', '--slurp', '-f', f'query={PULLS}']))
    pulls = [pr for page in records for pr in page['data']['repository']['pullRequests']['nodes']]
    history = update(previous, pulls, now, directory)
    archive.write_text(json.dumps(history, separators=(',', ':'), allow_nan=False) + '\n')
    (directory / 'index.html').write_text(render(history, now))
