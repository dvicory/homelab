"""Run offline with python3 -B .github/ci/test_metrics.py."""
from datetime import datetime, timedelta, timezone

from metrics import associate, mark_superseded, measure, pull, render


start = datetime(2026, 1, 1, tzinfo=timezone.utc)


def at(seconds):
    return (start + timedelta(seconds=seconds)).isoformat()


def job(number, label, queued, begin, end, conclusion='success', attempt=1):
    return dict(id=number, name=label, created_at=at(queued), started_at=at(begin), completed_at=at(end),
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
assert row['capacity'] == 1 and row['mac'] == 2 and row['feedback'] is None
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
assert measure(run, [passed, copied | dict(conclusion='skipped')], 9, set())['state'] == 'other'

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
