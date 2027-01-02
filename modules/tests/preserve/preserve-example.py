"""A separate, test-only backend for the packaged operations contract."""
import json
import os
import signal
import pathlib
import subprocess
import sys
import time

req = json.load(sys.stdin)
assert req['version'] == 1
assert req['target'] == {'primary': 'vault', 'sibling': 'repository'}[req['copy']]
root = pathlib.Path('catalog') / req['copy']
operation = req['operation']
reply = {'version': 1}
if operation == 'points':
    scenario = (root / 'scenario').read_text()
    if scenario == 'cancel':
        (root / 'leader').write_text(str(os.getpid()))
        os.kill(os.getppid(), signal.SIGINT)
        time.sleep(30)
    if scenario == 'timeout':
        child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'])
        (root / 'child').write_text(str(child.pid))
        time.sleep(30)
    if scenario == 'finishing':
        # EOF occurs when the wrapper exits. Finish after it, not during startup.
        finishing = subprocess.Popen(
            [sys.executable, '-c', 'import sys,time; sys.stdin.read(); time.sleep(.04)'],
            stdin=subprocess.PIPE, start_new_session=True)
        (root / 'finishing').write_text(str(finishing.pid))
    if scenario == 'detached':
        detached = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(3)'], start_new_session=True)
        (root / 'detached').write_text(str(detached.pid))
    if scenario == 'failed':
        reply['failed'] = True
    if scenario == 'oversize':
        print(' ' * 1048577)
    if scenario == 'malformed':
        print('private-sentinel')
    if scenario == 'error':
        print('private-sentinel', file=sys.stderr)
        sys.exit(1)
    if scenario == 'old':
        reply['version'] = 0
    if scenario == 'race':
        pathlib.Path('scratch/race').mkdir()
    point = {
        'id': 'archive-1', 'complete': scenario != 'partial',
        'scope': 'single file', 'consistency': 'live', 'fidelity': ['bytes'],
        'capturedAt': int(time.time()) + {'future': 3600, 'stale': -7200}.get(scenario, 0),
        'completedAt': None,
        'executable': '/never/execute/metadata',
        'debug': 'private-sentinel',
    }
    if scenario != 'unscoped':
        point['recoveryScope'] = (root / 'archive-1.scope').read_text()
    reply['points'] = [point] * {'empty': 0, 'duplicate': 2}.get(scenario, 1)
else:
    assert req['point']['id'] == 'archive-1'
    original = (root / 'archive-1').read_bytes()
    destination = pathlib.Path(req['destination'])
    content = destination / 'file'
    if operation == 'restore':
        (root / 'restore-started').touch()
        destination.mkdir(mode=0o700)
        content.write_bytes(original)
        reply['receipt'] = {'file': 'file'}
    elif operation == 'verify':
        assert req['receipt'] == {'file': 'file'}
        reply['verified'] = not content.is_symlink() and content.read_bytes() == original
    else:
        sys.exit(1)
print(json.dumps(reply))
