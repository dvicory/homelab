"""Render public GitHub metadata to stdout. Run with gh authenticated."""
from datetime import datetime, timezone
import json
import subprocess

from evidence import REPO, _capacity_only, _timestamp


PULLS = '''query {
  repository(owner:"dvicory", name:"homelab") {
    pullRequests(first:30, orderBy:{field:CREATED_AT, direction:DESC}) {
      nodes {
        number createdAt mergedAt author { login }
        reviews(first:100) {
          nodes { submittedAt state author { __typename login } }
          pageInfo { hasNextPage }
        }
      }
    }
  }
}'''


def gh(*args):
    return json.loads(subprocess.check_output(['gh', 'api', *args]))


def reviews(pulls, actor):
    for pr in pulls:
        if not pr['author'] or pr['reviews']['pageInfo']['hasNextPage']:
            continue
        times = [r['submittedAt'] for r in pr['reviews']['nodes']
                 if r['submittedAt'] and r['state'] != 'PENDING' and r['author']
                 and r['author']['__typename'] == actor
                 and r['author']['login'] != pr['author']['login']]
        if times:
            yield _timestamp(min(times)) - _timestamp(pr['createdAt']), pr['number']


def unassigned(job):
    notes = gh(f'repos/{REPO}/check-runs/{job}/annotations')
    return any(n['annotation_level'] == 'failure' and n['message'] ==
               'The job was not acquired by Runner of type hosted even after multiple attempts'
               for n in notes)


def measure(run, jobs):
    first = [j for j in jobs if j['run_attempt'] == 1]
    capacity = _capacity_only(first, run['id'], 1, 'Required CI', unassigned)
    gate = next((j for j in jobs if j['run_attempt'] == run['run_attempt']
                 and j['name'] == 'Required CI' and j['conclusion'] == 'success'), None)
    if not gate or run['conclusion'] != 'success':
        return capacity, None
    durations = [_timestamp(j['completed_at']) - _timestamp(j['started_at']) for j in jobs
                 if j['runner_id'] and j['conclusion'] != 'skipped' and j['started_at'] and j['completed_at']]
    return capacity, (_timestamp(gate['completed_at']) - _timestamp(run['created_at']),
                      sum(durations), max(durations, default=None))


def duration(seconds):
    minutes, seconds = divmod(int(seconds), 60)
    hours, minutes = divmod(minutes, 60)
    return f'{hours}h {minutes:02}m' if hours else f'{minutes}m {seconds:02}s'


def row(label, samples, path='actions/runs'):
    samples = sorted(samples)
    n = len(samples)
    if not n:
        return f'<tr><th>{label}</th><td>0</td><td>—</td><td>—</td><td>—</td></tr>'
    median = duration(samples[(n - 1) // 2][0])
    tail = duration(samples[(9 * n - 1) // 10][0])
    slow, number = samples[-1]
    return (f'<tr><th>{label}</th><td>{n}</td><td>{median}</td><td>{tail}</td>'
            f'<td><a href="https://github.com/{REPO}/{path}/{int(number)}">{duration(slow)}</a></td></tr>')


def rate(count, total):
    return f'{count / total:.0%}' if total else '—'


def render(runs, pulls):
    timings = [[], [], []]
    capacity, failures, retries = [], [], []
    cancelled = 0
    for run in runs:
        number = int(run['id'])
        if run['run_attempt'] > 1:
            retries.append(number)
        if run['conclusion'] == 'cancelled':
            cancelled += 1
            continue
        pages = gh(f'repos/{REPO}/actions/runs/{number}/jobs?filter=all&per_page=50',
                   '--paginate', '--slurp')
        jobs = [job for page in pages for job in page['jobs']]
        if len(jobs) != pages[0]['total_count']:
            raise ValueError(f'Incomplete job history for run {number}')
        missed, green = measure(run, jobs)
        if missed:
            capacity.append(number)
        if green:
            for series, value in zip(timings, green):
                if value is not None:
                    series.append((value, number))
        elif run['conclusion'] in ('failure', 'timed_out'):
            failures.append(number)

    def examples(label, ids):
        links = ' '.join(f'<a href="https://github.com/{REPO}/actions/runs/{i}">#{i}</a>' for i in ids[:2])
        return f'<li><b>{len(ids)}</b> {label} {links}</li>'

    gate, total, longest = timings
    merged = [(_timestamp(p['mergedAt']) - _timestamp(p['createdAt']), p['number'])
              for p in pulls if p['mergedAt']]
    eligible = len(runs) - cancelled
    return f'''<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Homelab · CI and pull requests</title>
<style>
body{{margin:auto;max-width:900px;padding:4vw;color:#19353b;background:#f5f6f0;font:16px/1.5 system-ui;font-variant-numeric:tabular-nums}}
header,section{{display:flex;gap:1rem;justify-content:space-between;flex-wrap:wrap}}
header,p{{color:#435d60;font-size:.9rem}}a{{color:#006a61;text-underline-offset:3px}}
h1{{font-size:clamp(2rem,5vw,3rem);letter-spacing:-.05em;margin:.5em 0}}
article{{flex:1 1 125px;background:#123e43;color:white;border-radius:14px;padding:1rem}}
strong{{display:block;color:#aff1ca;font-size:2rem}}div{{overflow:auto}}
table{{width:100%;border-collapse:collapse;white-space:nowrap;background:white}}
th,td{{text-align:right;padding:.8rem;border-bottom:1px solid #dbe3dc}}th:first-child{{text-align:left}}
ul{{padding:0;list-style:none}}li{{padding:.3rem 0}}li a{{font-size:.85rem}}b{{display:inline-block;min-width:2ch}}
</style>
<header><a href="https://github.com/{REPO}">{REPO}</a>Updated {datetime.now(timezone.utc):%d %b %Y · %H:%M UTC}</header>
<h1>CI and pull requests</h1>
<section>
<article><strong>{len(gate)} / {eligible}</strong>Green gates</article>
<article><strong>{rate(sum(t <= 300 for t, _ in gate), eligible)}</strong>Green by 5 min</article>
<article><strong>{rate(sum(t <= 600 for t, _ in gate), eligible)}</strong>Green by 10 min</article>
<article><strong>{len(merged)} / {len(pulls)}</strong>PRs merged</article>
</section>
<p>Latest {len(runs)} completed Nix CI pull request runs · {cancelled} cancelled runs excluded from gate rates.
Failures count against both targets. PRs sampled separately by creation date.</p>
<h2>Where time goes</h2>
<div><table><thead><tr><th>Elapsed time</th><th>Samples</th><th>P50</th><th>P90</th><th>Slowest ↗</th></tr></thead>
<tbody>
{row('Required CI', gate)}
{row('Runner total', total)}
{row('Longest job', longest)}
{row('First human review', reviews(pulls, 'User'), 'pull')}
{row('First bot review', reviews(pulls, 'Bot'), 'pull')}
{row('Merge', merged, 'pull')}
</tbody></table></div>
<p>Nearest-rank percentiles. Green runs only: creation to final Required CI success, including queues and retries.
Runner time sums assigned jobs across attempts, including parallel work, not billed minutes.
PR clocks start at opening and stop at the first submitted non-author review of each type or merge.
Missing milestones and incomplete review histories are omitted.</p>
<h2>Retries and failures</h2>
<ul>{examples('runs retried', retries)}{examples('first attempts blocked only by Mac capacity', capacity)}{examples('final failures or timeouts', failures)}</ul>
<p>Retries include cancelled runs. For other runs, capacity requires GitHub to confirm that no hosted runner acquired the Mac jobs and no other executor failed. Categories may overlap. Links show recent examples.</p>
</html>'''


if __name__ == '__main__':
    runs = gh(f'repos/{REPO}/actions/workflows/ci.yml/runs?event=pull_request&status=completed&per_page=30')
    pulls = gh('graphql', '-f', f'query={PULLS}')['data']['repository']['pullRequests']
    print(render(runs['workflow_runs'], pulls['nodes']))
