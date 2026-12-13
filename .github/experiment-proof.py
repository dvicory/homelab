"""Read one fixed PR run for isolated timing experiments, never for publication."""

from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
from io import BytesIO
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import ZipFile

REPO = 'dvicory/homelab'
RUN = 49074036156
HEAD = '45f19157eb7ccd0a9ea6980129f9b8197d9a49d1'
SOURCE = '0197308fc850586e4fc2b2d4737de897b99dc695'
MANIFEST = 'ba7348dad6c47469a061a09940f0398782d756c56667f32303581b05c12534ff'


def require(ok, message):
    if not ok:
        raise ValueError(message)


def validator(path, digest):
    # Execute the exact bytes checked, not a future PR's accounting rules.
    data = path.read_bytes()
    require(sha256(data).hexdigest() == digest, f'wrong baseline validator: {path}')
    namespace = {'__name__': 'baseline'}
    exec(compile(data, str(path), 'exec'), namespace)
    return namespace


def api(endpoint, limit=256 * 1024):
    command = ['gh', 'api', '--hostname', 'github.com', f'repos/{REPO}/actions/{endpoint}']
    with subprocess.Popen(command, stdout=subprocess.PIPE) as proc:
        data = proc.stdout.read(limit + 1)
        if len(data) > limit:
            proc.kill()
            raise ValueError('oversized API response')
        if proc.wait():
            raise RuntimeError(f'failed to read {endpoint}')
    return data


def manifest():
    run = json.loads(api(f'runs/{RUN}'))
    require(run['repository']['full_name'] == REPO and run['id'] == RUN and run['head_sha'] == HEAD
            and run['path'] == '.github/workflows/ci.yml' and run['event'] == 'pull_request'
            and run['run_attempt'] == 1 and run['status'] == 'completed' and run['conclusion'] == 'success',
            'unexpected workflow run')
    listing = json.loads(api(f'runs/{RUN}/artifacts?per_page=100'))
    items = listing['artifacts']
    identities = sorted((a['id'], a['name'], a['digest'], a['size_in_bytes']) for a in items)
    require(len(items) == listing['total_count'] and sha256(json.dumps(identities).encode()).hexdigest() == MANIFEST,
            'missing or replaced run artifacts')
    return items


def collect(root, item):
    name = item['name']
    if name == f'required-check-inventory-{RUN}':
        directory, files = root / 'required-plan', ['check-inventory.json', 'reuse.json']
    elif name == f'runtime-plan-{RUN}':
        directory, files = root / 'runtime', ['runtime-plan.json']
    elif name.startswith('check-inventory-'):
        directory, files = root / 'required-inventories' / name, ['check-inventory.json']
    elif name.startswith('ci-receipt-'):
        directory, files = root / 'required-receipts' / name, ['ci-receipt.json', 'ci-artifact.json']
    elif name.startswith('native-x86_64-linux-verify-kubernetes-api-'):
        directory, files = root / 'required-native' / name, ['kubernetes-api-result.json']
    else:
        # The builder and two native diagnostics have no checked JSON reports.
        return
    size = item['size_in_bytes']
    require(not item['expired'] and size <= 65536, 'unavailable or oversized evidence')
    data = api(f"artifacts/{item['id']}/zip", size)
    require(len(data) == size and 'sha256:' + sha256(data).hexdigest() == item['digest'], 'artifact digest mismatch')
    directory.mkdir(parents=True)
    with ZipFile(BytesIO(data)) as archive:
        for filename in files:
            require(archive.namelist().count(filename) == 1 and archive.getinfo(filename).file_size <= 131072,
                    'missing, duplicate or oversized JSON')
            (directory / filename).write_bytes(archive.read(filename))


def proof(checkout, root):
    ci = validator(checkout / '.github/required-ci.py',
                   '358c78870b3e0139f975a64822cd0871ffcf5db526d6061fbcf569dbc98b2cff')
    report = validator(checkout / 'modules/tests/_kubernetes-api/report.py',
                       '7c7fa0c14314c9fe6f5a0970dd162ab2b39fce924f58b06a43396cd284d7c0d7')
    preflight = json.loads((root / 'runtime/runtime-plan.json').read_bytes())
    require(preflight['source']['revision'] == SOURCE, 'wrong source merge')
    require(json.loads((root / 'required-plan/reuse.json').read_bytes()) == {}, 'expected fresh native executions')
    plan, inventories, receipts, reports, artifacts = ci['load'](root, str(RUN))
    native = ci['account'](plan, inventories, receipts, reports, artifacts, preflight=preflight)
    families = {}
    for name, result in native.items():
        if 'family' in result['application']:
            family = result['application']['family']
            require(name == f'verify-kubernetes-api-{family}' and family not in families, 'invalid API family')
            families[family] = json.loads(result['report'])
    report['check_family_reports'](families)
    # account adds these declarations to a private copy for verification.
    ci['runtime_receipts'](preflight, inventories, [], artifacts)
    binding, = {r['policyBinding'] for r in receipts if r['group'] == 'checks'}
    return dict(source=SOURCE, plan=plan, inventories=inventories, artifacts=artifacts,
                native=native, policyBinding=binding)


if __name__ == '__main__':
    checkout, output = map(Path, sys.argv[1:])
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        with ThreadPoolExecutor(max_workers=6) as pool:
            list(pool.map(lambda item: collect(root, item), manifest()))
        output.write_text(json.dumps(proof(checkout, root), sort_keys=True))
