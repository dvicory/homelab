import json
import os
from pathlib import Path
import subprocess
import sys
import time

plan = json.loads(Path(sys.argv[1]).read_text())
for name in ('scratch', 'receipts'):
    Path(name).mkdir(mode=0o700)
    plan[name] = str(Path(name).resolve())
for config in plan['states'][0]['copies']:
    copy = config['copy']
    root = Path('catalog', copy)
    root.mkdir(parents=True)
    (root / 'scenario').write_text('ok')
    (root / 'archive-1').write_bytes(os.urandom(64))
    (root / 'archive-1.scope').write_text(config['recoveryScope'])
plan['protectedPaths'].append(str(Path('catalog').resolve()))
scenario = Path('catalog/primary/scenario')


def run(*args, ok=True):
    Path('inventory').write_text(json.dumps(plan))
    result = subprocess.run(['preserve', '--inventory', 'inventory', '--json', *args],
                            capture_output=True, text=True, timeout=8)
    assert (result.returncode == 0) == ok, (args, result)
    assert 'private-sentinel' not in result.stdout + result.stderr
    return json.loads(result.stdout) if result.stdout else None


def attempt(name, ok=False):
    return run('restore', 'production', 'primary', 'archive-1', name, '--execute', ok=ok)


assert run('status', ok=False)['copies'][0]['rehearsal']['due']
scenario.write_text('cancel')
cancelled = run('points', 'production', ok=False)['copies']
assert all(c['status'] == 'unavailable' for c in cancelled)
try:
    os.kill(int(Path('catalog/primary/leader').read_text()), 0)
except ProcessLookupError:
    pass
else:
    raise AssertionError('cancelled backend still running')
if sys.platform == 'linux':
    scenario.write_text('finishing')
    assert run('points', 'production')['copies'][0]['status'] == 'ok'
    assert not Path('/proc', Path('catalog/primary/finishing').read_text()).exists()
# Only the two deliberately sleeping backends need a one-second deadline.
primary = plan['states'][0]['copies'][0]
normal_timeout = primary['timeout']
for case in ('error', 'oversize', 'old', 'malformed', 'duplicate', 'detached', 'timeout'):
    primary['timeout'] = 1 if case in ('detached', 'timeout') else normal_timeout
    scenario.write_text(case)
    first, second = run('points', 'production', ok=False)['copies']
    assert first['status'] == 'unavailable' and second['points'][0]['usable']
    assert first['domain'] == second['domain']
    if case == 'detached' and sys.platform == 'linux':
        assert not Path('/proc', Path('catalog/primary/detached').read_text()).exists()
primary['timeout'] = normal_timeout
pid = int(Path('catalog/primary/child').read_text())
for _ in range(100):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        break
    time.sleep(0.01)
else:
    raise AssertionError('backend child survived timeout')
for case, status in [('stale', 'stale'), ('future', 'unknown'), ('empty', 'empty')]:
    scenario.write_text(case)
    observed = run('status', ok=False)['copies'][0]['status']
    assert observed == status, (case, observed)
scenario.write_text('partial')
attempt('incomplete')
scenario.write_text('race')
attempt('race')
assert Path('scratch/race').is_dir()
assert not Path('catalog/primary/restore-started').exists()
scenario.write_text('ok')
run('backup', 'production', 'sibling', ok=False)
run('restore', 'production', 'sibling', 'archive-1', 'unsupported', '--execute', ok=False)
run('restore', 'production', 'primary', 'missing', 'wrong', '--execute', ok=False)
for bad in ('..', '../outside', 'sub/path', 'in/../out'):
    attempt(bad)
Path('scratch/link').symlink_to('../absent')
attempt('link')
Path('receipts/busy.json').touch()
attempt('busy')
assert not Path('scratch/busy').exists()
Path('receipts/busy.json').unlink()
run('restore', 'production', 'primary', 'archive-1', 'one')
assert not Path('scratch/one').exists()
scenario.write_text('unscoped')
run('rehearse', 'production', 'primary', 'archive-1', 'historic', '--execute')
scenario.write_text('ok')
assert run('status', ok=False)['copies'][0]['rehearsal']['lastSuccess'] is None
run('rehearse', 'production', 'primary', 'archive-1', 'one', '--execute')
assert run('status')['copies'][0]['rehearsal']['lastSuccess']
Path('alias').symlink_to('scratch')
plan['scratch'] = str(Path.cwd() / 'alias')
scenario.write_text('error')
unavailable = run('status', ok=False)['copies'][0]
assert unavailable['status'] == 'unavailable' and unavailable['rehearsal']['lastSuccess']
assert not unavailable['rehearsal']['due']
scenario.write_text('failed')
failed, healthy = run('points', 'production', ok=False)['copies']
assert failed['status'] == 'failed' and failed['points'][0]['usable'] and healthy['status'] == 'ok'
scenario.write_text('ok')
plan['scratch'] = str(Path('scratch').resolve())
pending = json.loads(Path('receipts/one.json').read_text())
assert 0 <= pending['finishedNanos'] < 1_000_000_000
pending['finishedNanos'] = 500_000_000
Path('receipts/one.json').write_text(json.dumps(pending))
pending['startedAt'] = pending.pop('finishedAt')
pending.pop('finishedNanos')
pending['destination'] = plan['scratch'] + '/interrupted'
pending['startedNanos'] = 600_000_000
pending['rehearsal'] = False
Path('receipts/interrupted.json').write_text(json.dumps(pending))
assert not run('status')['copies'][0]['rehearsal']['due']
pending['rehearsal'] = True
Path('receipts/interrupted.json').write_text(json.dumps(pending))
assert run('status', ok=False)['copies'][0]['rehearsal']['due']
pending['startedNanos'] = 400_000_000
Path('receipts/interrupted.json').write_text(json.dumps(pending))
assert not run('status')['copies'][0]['rehearsal']['due']
Path('receipts/interrupted.json').unlink()
previous = primary['recoveryScope']
primary['recoveryScope'] = 'replacement'
assert run('status', ok=False)['copies'][0]['rehearsal']['lastSuccess'] is None
primary['recoveryScope'] = previous
attempt('one')
attempt('two', ok=True)
assert Path('scratch/one/file').read_bytes() == Path('catalog/primary/archive-1').read_bytes()
assert run('verify', 'one')['verified']
Path('scratch/one/file').write_bytes(b'changed')
run('verify', 'one', ok=False)
plan['protectedPaths'].append(plan['scratch'])
run('verify', 'two', ok=False)
attempt('three')
plan['protectedPaths'].pop()
boundaries = plan['protectedPaths']
for key in ('protectedPaths', 'protectedDatasets'):
    plan[key].append('')
    attempt('unknown-boundary')
    assert not Path('receipts/unknown-boundary.json').exists()
    plan[key].pop()
plan['protectedPaths'] = []
attempt('unfenced')
assert not Path('receipts/unfenced.json').exists()
plan['protectedPaths'] = boundaries
receipt = Path('receipts/two.json')
record = json.loads(receipt.read_text())
receipt.write_text(json.dumps({**record, 'target': 'other'}))
run('verify', 'two', ok=False)
assert Path('scratch/two/file').read_bytes() == Path('catalog/primary/archive-1').read_bytes()
record['destination'] = plan['scratch'] + '/one'
receipt.write_text(json.dumps(record))
run('verify', 'two', ok=False)
rehearsal = Path('receipts/one.json')
record = json.loads(rehearsal.read_text())
record['finishedAt'] -= 7200
rehearsal.write_text(json.dumps(record))
assert run('status', ok=False)['copies'][0]['rehearsal']['due']
record['producerVersion'] = 'previous'
rehearsal.write_text(json.dumps(record))
assert run('status', ok=False)['copies'][0]['rehearsal']['lastSuccess'] is None
