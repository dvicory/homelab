"""Read GitHub metadata on main. Only normalized observations reach Pages."""
import json
from datetime import datetime, timedelta, timezone
from pathlib import Path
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
GATES = ('All required CI', GATE)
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


def measure(run, jobs, number, capacity):
    created = stamp(run['created_at'])
    attempts = [[] for _ in range(run['run_attempt'])]
    runner = mac = 0
    failures = []
    feedback = None
    for j in executions(jobs):
        attempts[j['run_attempt'] - 1].append(j)
        mac += j['name'].endswith(' (aarch64-darwin)')
        if j['runner_id'] and j['started_at']:
            runner += max(0, stamp(j['completed_at']) - stamp(j['started_at']))
        if j['conclusion'] not in ('failure', 'timed_out') or j['name'] in GATES:
            continue
        step = next((s for s in j['steps'] if s['conclusion'] in ('failure', 'timed_out')), {})
        when = stamp(step.get('completed_at') or j['completed_at']) - created
        feedback = when if feedback is None else min(feedback, when)
        recovered = any(k['name'] == j['name'] and k['conclusion'] == 'success'
                        and k['run_attempt'] > j['run_attempt'] for k in jobs)
        failures.append(dict(job=j['name'][:120], step=step.get('name', 'Job failed')[:100],
                             id=j['id'], recovered=recovered))
    # Carried gates still decide the verdict, but do not consume runner time.
    gates = [None] * len(attempts)
    for j in jobs:
        if j['name'] == GATE and j['conclusion'] != 'skipped' and j['completed_at']:
            gates[j['run_attempt'] - 1] = j
    end = gates[-1]['completed_at'] if gates[-1] else None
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
    retry = created + elapsed - stamp(gates[0]['completed_at']) if len(gates) > 1 and gates[0] else None
    return dict(id=run['id'], number=number, created=created, state=state, attempts=len(attempts),
                first=first, elapsed=elapsed, feedback=feedback,
                retry=retry, runner=runner, mac=mac, capacity=len(capacity), superseded=False,
                failures=failures, path=path, nix=None)


def capacity_jobs(jobs):
    return {j['id'] for j in executions(jobs) if j['conclusion'] == 'cancelled'
            and j['name'].endswith(' (aarch64-darwin)') and j['runner_id'] == 0 and not j['steps']
            and any(note['annotation_level'] == 'failure' and note['message'] == CAPACITY
                    for note in api(f"check-runs/{j['id']}/annotations"))}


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


def recent(now):
    # Filtered Actions endpoints cap results at 1,000. Split by time rather
    # than silently dropping older runs. Keep enough for two 90-day windows.
    start = (now - timedelta(days=180)).date()
    end = now.date()
    while end >= start:
        since = max(start, end - timedelta(days=13))
        yield from pages('actions/workflows/ci.yml/runs?event=pull_request&status=completed'
                         f'&created={since}..{end}', 'workflow_runs')
        end = since - timedelta(days=1)


def update(history, pulls, now):
    from nix_metrics import collect

    runs = {row['id']: row for row in history.get('runs', [])}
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
        if (previous and previous['attempts'] == run['run_attempt']
                and not (previous['nix'] or {}).get('pendingBase')):
            continue
        if added >= 32 or requests >= 300:
            pending = True
            break
        added += 1
        try:
            jobs = list(pages(f'actions/runs/{ident}/jobs?filter=all', 'jobs'))
            row = measure(run, jobs, associate(run, pulls), capacity_jobs(jobs))
            if row['state'] != 'cancelled':
                refs = run['pull_requests']
                run['base_sha'] = refs[0]['base']['sha'] if len(refs) == 1 else None
                row['nix'] = collect(run, artifact_api)
        except (subprocess.CalledProcessError, ValueError) as error:
            print(f'Incomplete API response for run {ident}: {error}', file=sys.stderr)
            pending = True
            continue
        runs[ident] = row
    rows = sorted(runs.values(), key=lambda r: r['created'], reverse=True)
    mark_superseded(rows)
    return dict(runs=rows, pulls=list(map(pull, pulls)), backfill=pending)


def render(history, now):
    template = Path(__file__).with_name('dashboard.html').read_text()
    # Job names and PR titles are untrusted, including in a JSON script tag.
    data = json.dumps(dict(history, updated=int(now.timestamp())), separators=(',', ':'), allow_nan=False)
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
    history = update(previous, pulls, now)
    archive.write_text(json.dumps(history, separators=(',', ':'), allow_nan=False) + '\n')
    (directory / 'index.html').write_text(render(history, now))
