"""Run offline with python3 -B .github/ci/test_metrics.py."""
from datetime import datetime, timedelta, timezone
from unittest.mock import patch

from metrics import CAPACITY, associate, capacity_jobs, diagnose, mark_superseded, measure, provenance, pull, render, update


start = datetime(2026, 1, 1, tzinfo=timezone.utc)


def at(seconds):
    return (start + timedelta(seconds=seconds)).isoformat()


def job(number, label, queued, begin, end, conclusion='success', attempt=1):
    return dict(id=number, name=label, created_at=at(queued), started_at=at(begin), completed_at=at(end),
                check_run_url=f'https://api.github.com/repos/dvicory/homelab/check-runs/{100 + number}',
                conclusion=conclusion, steps=[], runner_id=number, run_attempt=attempt)


run = dict(id=1, created_at=at(0), conclusion='success', run_attempt=2)
linux = job(1, 'Linux', 5, 10, 170)
mac = job(2, 'checks (aarch64-darwin)', 20, 20, 200, 'cancelled') | {'runner_id': 0}
gate = job(3, 'Required CI', 200, 205, 210, 'failure')
retry = job(4, mac['name'], 300, 310, 330, attempt=2)
retry['steps'] = [dict(name='Build', started_at=at(315), completed_at=at(327), conclusion='success')]
# GitHub reports earlier steps again under a new id and a new creation date.
carried = linux | dict(id=5, run_attempt=2, created_at=at(305))
last = job(6, 'Required CI', 330, 333, 340, attempt=2)
row = measure(run, [linux, mac, gate, carried, retry, last], 9, {2})
assert row['first'] == 'failure' and row['state'] == 'success'
assert row['runner'] == 160 + 5 + 20 + 7 and row['retry'] == 130
assert row['feedback'] is None and row['failures'][0]['cause'] == 'Capacity'
assert row['failures'][0]['wait'] == 180 and row['failures'][0]['seconds'] == 0
assert len(row['timings']) == 2 and row['timings'][1]['delay'] == 30
unassigned = mac | dict(name='Linux', id=12, check_run_url='https://api.github.com/repos/dvicory/homelab/check-runs/112')
with patch('metrics.api', return_value=[dict(annotation_level='failure', message=CAPACITY)]) as api:
    assert capacity_jobs(run, [mac, unassigned, linux]) == {2, 12}
    assert [c.args[0] for c in api.call_args_list] == ['check-runs/102/annotations', 'check-runs/112/annotations']
    assert capacity_jobs(run | dict(conclusion='cancelled'), [mac, unassigned | dict(run_attempt=2)]) == {2}
with patch('metrics.api', return_value=[]):
    assert not capacity_jobs(run, [unassigned])
assert sum(p['seconds'] for p in row['path']) == row['elapsed'] == 340
for phase, seconds in [('Capacity', 180), ('Retry wait', 90), ('Nix + build', 12), ('Queue', 18)]:
    assert sum(p['seconds'] for p in row['path'] if p['name'] == phase) == seconds
timeout = gate | dict(conclusion='timed_out')
recovered = measure(run, [timeout, last], 9, set())
assert recovered['first'] == 'failure' and recovered['state'] == 'success'
single = measure(run | dict(run_attempt=1, conclusion='timed_out'), [timeout], 9, set())
assert single['first'] == single['state'] == 'failure'
passed = gate | dict(conclusion='success')
copied = passed | dict(id=8, run_attempt=2, created_at=at(300))
late = measure(run, [linux, passed, carried, copied, retry], 9, set())
assert late['state'] == 'success' and late['elapsed'] == 210 and late['runner'] == 185
skipped = measure(run, [passed, retry, copied | dict(conclusion='skipped')], 9, set())
assert skipped['state'] == 'other' and skipped['retry'] is None
for verdict in ('success', 'failure'):
    rerun = measure(run, [passed, last | dict(conclusion=verdict)], 9, set())
    assert rerun['state'] == verdict and rerun['firstGreenAt'] == int(start.timestamp()) + 210

legacy = job(9, 'All required CI', 170, 177, 180, 'failure')
old_path = measure(run, [linux, legacy, gate, carried, retry, last], 9, set())
assert old_path['feedback'] is None and old_path['elapsed'] == 340
assert any(p['id'] == linux['id'] for p in old_path['path'])
stopped = measure(run | dict(run_attempt=1, conclusion='cancelled'), [gate], 9, set())
assert stopped['first'] == stopped['state'] == 'cancelled'

failed = linux | dict(conclusion='failure', steps=[dict(name='Tests', conclusion='failure',
                                                        started_at=at(15), completed_at=at(80))])
green = job(7, 'Linux', 300, 305, 329, attempt=2)
row = measure(run, [failed, gate, green, last], 9, set())
assert row['feedback'] == 80 and row['failures'][0]['recovered']
assert len(row['failures']) == 1 and row['runner'] == 196
assert row['failures'][0]['at'] == 80 and row['failures'][0]['seconds'] == 160
one = run | dict(run_attempt=1)
for j in [linux, mac, linux | dict(steps=[dict(conclusion='failure', started_at=at(15), completed_at=None)])]:
    assert measure(one, [j | dict(conclusion='failure'), gate], 9, set())['feedback'] is None
first = job(11, 'First', 10, 12, 380)
tail = job(12, 'runtime (3) / guest (x86_64-linux)', 100, 400, 430)
finish = job(13, 'Required CI', 431, 433, 435)
times = measure(one, [first, tail, finish], 9, set())['timings']
assert times[1] == dict(job='guest (x86_64-linux)', id=12, seconds=30, delay=50, queued=20)
assert 'delay' not in times[0]
tie = first | dict(completed_at=at(430))
assert all('delay' not in t for t in measure(one, [tie, tail, finish], 9, set())['timings'])
assert measure(one, [tail, finish], 9, set())['timings'][0]['delay'] == 330
quick = measure(one, [linux, passed], 9, set())['timings'][0]
assert quick['delay'] == 165 and quick['queued'] == 5
assert measure(one, [first, tail | dict(created_at=at(396)), finish], 9, set())['timings'][1]['delay'] == 34
cancelled = row | dict(state='cancelled')
mark_superseded([cancelled, row | dict(number=2), row | dict(created=row['created'] + 500)])
assert not cancelled['superseded']
mark_superseded([cancelled, row | dict(created=row['created'] + 20)])
assert cancelled['superseded']

owner = dict(login='author', __typename='User')
review = dict(author=owner, submittedAt=at(10), state='COMMENTED')
items = [review, dict(review, author=dict(login='bot', __typename='Bot')),
         dict(review, submittedAt=at(300), author=dict(login='peer', __typename='User'))]
pr = dict(number=9, createdAt=at(0), closedAt=at(400), mergedAt=at(400), author=owner,
          headRepository=dict(nameWithOwner='owner/repo'), headRefName='feature', headRefOid='abc',
          title='</script><img src=x>', files=dict(nodes=[dict(path='.github/workflows/ci.yml')], pageInfo=dict(hasNextPage=False)),
          reviews=dict(nodes=items, pageInfo=dict(hasNextPage=False)))
summary = pull(pr)
assert summary['review'] == 300 and summary['bot'] == 10 and summary['ci']
assert pr['title'] not in render(dict(runs=[], pulls=[summary]), start)
old = run | dict(pull_requests=[], head_branch='feature', head_sha='abc', head_repository=dict(full_name='owner/repo'))
assert associate(old, [pr]) == 9
assert associate(old, [pr, pr | dict(number=10)]) is None
assert associate(old | dict(head_repository=None), [pr]) is None

# A rerun is a new observation. A deferred comparison on the same attempt
# must not erase telemetry when an artifact expires or a PR link disappears.
sha = 'a' * 40
revision = 'b' * 40
source = one | dict(event='pull_request', path='.github/workflows/ci.yml', head_sha=sha,
                    pull_requests=[dict(number=9, base=dict(sha=sha))],
                    referenced_workflows=[dict(path=f'dvicory/homelab/.github/workflows/security.yml@{revision}',
                                               sha=revision)])
merge = source | dict(pull_requests=[], referenced_workflows=[
    source['referenced_workflows'][0] | dict(ref='refs/pull/9/merge')])
with patch('metrics.api', return_value=dict(parents=[dict(sha='c'*40), dict(sha=sha)])):
    assert provenance(merge, None)['baseSha'] == 'c'*40
    assert provenance(merge | dict(head_sha=revision), None)['baseSha'] is None
with patch('metrics.recent', return_value=[source]), patch('metrics.pages', return_value=[linux, last]):
    assert update({}, [], start)['backfill']
pending = dict(checks=[], misses=None, workers=[], dispatches=[])
with patch('metrics.recent', return_value=[source]), patch('metrics.pages', return_value=[linux, passed]), \
        patch('metrics.api', return_value={'workflow_runs': []}), \
        patch('nix_metrics.collect', side_effect=[dict(pendingBase=pending, reused=7, baseSha=sha), None]):
    snapshot = update({}, [], start)
    assert snapshot['updated'] == int(start.timestamp()) and snapshot['coverage']['pendingBase'] == 1
    saved, = snapshot['runs']
    assert saved['workflowSha'] == revision and saved['headSha'] == sha and saved['baseSource'] == 'github'
    source.update(old, run_attempt=1, referenced_workflows=[])
    refreshed = update(snapshot, [pr], start)
    saved, = refreshed['runs']
    assert saved['nix']['reused'] == 7 and saved['baseSha'] == sha and saved['baseSource'] == 'github'
    assert saved['workflowSha'] == revision and refreshed['coverage']['pendingBase'] == 0
    source['run_attempt'] = 2
    retried, = update(refreshed, [pr], start)['runs']
    assert retried['nix'] is None and retried['baseSha'] is None

failures = [dict(id=i, step='Build', cause='Unknown') for i in range(25)]
with patch('diagnosis.cause', side_effect=[None, None] + ['Unknown']*22 + ['Build', None, 'Tests']) as fetch:
    assert diagnose([dict(failures=failures)]) == 3 and fetch.call_count == 24
    assert diagnose([dict(failures=failures)]) == 0
    assert [failures[i]['cause'] for i in (0, 1, 24)] == ['Build', 'Unknown', 'Tests']
    assert diagnose([dict(failures=failures)]) == 0 and fetch.call_count == 27
