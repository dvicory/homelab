"""Select fresh, immutable executions on the PR base, never evidence from another PR."""
from datetime import datetime, timezone
from hashlib import sha256
from io import BytesIO
import json
import os
from pathlib import Path
import subprocess
from zipfile import ZipFile

REPO = 'dvicory/homelab'


def api(endpoint):
    return subprocess.check_output(['gh', 'api', f'repos/{REPO}/actions/{endpoint}'])


def eligible(run, base, now):
    return (run['event'] in ('push', 'schedule') and run['head_branch'] == 'main'
            and run['head_sha'] == base and run['path'] == '.github/workflows/ci.yml'
            and run['repository']['full_name'] == REPO and run['head_repository']['full_name'] == REPO
            and run['run_attempt'] == 1 and run['status'] == 'completed' and run['conclusion'] == 'success'
            and 0 <= now - datetime.fromisoformat(run['created_at'].replace('Z', '+00:00')).timestamp() < 86400)


def select(base):
    tree = subprocess.check_output(['git', 'rev-parse', 'HEAD:.github'], text=True).strip()
    name = f'ci-proof-{tree}'
    now = datetime.now(timezone.utc).timestamp()
    matches = {}
    runs = json.loads(api(f'workflows/ci.yml/runs?branch=main&status=success&head_sha={base}'))
    for run in runs['workflow_runs']:
        if run['event'] in matches or not eligible(run, base, now):
            continue
        items = json.loads(api(f"runs/{run['id']}/artifacts?name={name}"))['artifacts']
        if len(items) != 1 or items[0]['expired'] or items[0]['name'] != name:
            continue
        item = items[0]
        data = api(f"artifacts/{item['id']}/zip")
        if 'sha256:' + sha256(data).hexdigest() != item['digest']:
            raise ValueError('changed main proof archive')
        with ZipFile(BytesIO(data)) as archive:
            proof = json.loads(archive.read('proof.json'))
        if (proof['run'], proof['source'], proof['event']) != (str(run['id']), base, run['event']):
            raise ValueError('wrong main proof origin')
        matches[run['event']] = proof
    return list(matches.values())


def load(root):
    digest = os.getenv('PROOF_DIGEST')
    if not digest:
        return []
    data = (root / 'baseline' / 'evidence.json').read_bytes()
    if os.environ['GITHUB_EVENT_NAME'] != 'pull_request' or sha256(data).hexdigest() != digest:
        raise ValueError('unbound main proof')
    return json.loads(data)


def lookup(proofs, declaration):
    for proof in proofs:
        for receipt in proof['builds']:
            if all(receipt[k] == declaration[k] for k in ('role', 'system', 'group', 'check')):
                build, = receipt['build']
                if declaration['artifact'] == {k: build[k] for k in ('drvPath', 'outputs')}:
                    return receipt | {'reusedFrom': proof['run']}
    return None


if __name__ == '__main__':
    try:
        proofs = select(os.environ['BASE'])
    except subprocess.CalledProcessError:
        print('Baseline unavailable; run all current checks.')
        proofs = []
    if proofs:
        data = json.dumps(proofs).encode()
        (Path(os.environ['RUNNER_TEMP']) / 'evidence.json').write_bytes(data)
        with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
            print('digest=' + sha256(data).hexdigest(), file=output)
            print('archive=ci-base-' + os.environ['GITHUB_RUN_ATTEMPT'], file=output)
            print('run=' + next((p['run'] for p in proofs if p['event'] == 'push'), proofs[0]['run']), file=output)
