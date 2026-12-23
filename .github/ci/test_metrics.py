from metrics import measure, rate, reviews, row


assert rate(0, 0) == '—' and rate(1, 4) == '25%'
assert '<td>0</td><td>—</td>' in row('Gate', [])
assert '<td>0m 05s</td><td>0m 09s</td>' in row('Gate', [(i, i) for i in range(10, 0, -1)])

start = '2026-01-01T00:00:00Z'
end = '2026-01-01T00:05:00Z'
run = dict(id=1, created_at=start, conclusion='success', run_attempt=2)
gate = dict(run_id=1, name='Required CI', run_attempt=2, runner_id=2, started_at=end,
            completed_at='2026-01-01T00:05:10Z', conclusion='success')
failed = dict(gate, run_attempt=1, started_at=start, completed_at=end, conclusion='failure')
assert measure(run, [gate, failed]) == (False, (310, 310, 300))
assert measure(run, [failed]) == (False, None)

owner = dict(login='author', __typename='User')
review = dict(author=owner, submittedAt=start, state='COMMENTED')
items = [review, dict(review, author=dict(login='bot', __typename='Bot')),
         dict(review, submittedAt=end, author=dict(login='peer', __typename='User'))]
pr = dict(number=7, createdAt=start, author=owner, reviews=dict(nodes=items, pageInfo=dict(hasNextPage=False)))
assert list(reviews([pr], 'User')) == [(300, 7)]
assert list(reviews([pr], 'Bot')) == [(0, 7)]
