"""One evaluation per PR output platform. Build Linux misses here, Darwin misses on macOS."""
import json
import os
from pathlib import Path
import subprocess

from evidence import load, lookup


def nix(*args):
    return json.loads(subprocess.check_output(['nix', *args]))


def plan(root, system):
    proofs = load(root)
    darwin = system == 'aarch64-darwin'
    projection = root / 'darwin-checks/projection.json'
    if darwin and (root / 'checks.tar').is_file():
        current = json.loads(projection.read_bytes())
        groups = current['groups']
    elif darwin:
        # A native import-from-derivation was unavailable: only read the lazy plan.
        groups = dict.fromkeys(nix('eval', '--json', f'.#hostedCiPlan.{system}.groups'))
    else:
        groups = nix('eval', '--json', f'.#hostedCiArtifacts.{system}.groups',
                     '--apply', 'g: builtins.removeAttrs g ["checks"]')
    receipts, artifacts, misses = [], [], []
    inventory = {}
    for group, artifact in groups.items():
        declaration = dict(system=system, role='build', group=group, check='', artifact=artifact)
        receipt = lookup(proofs, declaration) if artifact else None
        if receipt:
            print('Verified prior execution:', group, receipt['reusedFrom'])
            receipts.append(receipt)
            artifacts.append(declaration)
            if group == 'checks':
                inventory[system] = current['inventory']
        else:
            misses.append(declaration)
    if darwin:
        rows = [dict(system=system, group=d['group'], check='', artifact='', requirements={}) for d in misses]
        with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
            print('matrix=' + json.dumps({'include': rows}), file=output)
            print('dispatch=' + json.dumps(bool(rows)), file=output)
            print('transfer=' + json.dumps(any(row['group'] == 'checks' for row in rows)), file=output)
    elif misses:
        drvs = [d['artifact']['drvPath'] + '^*' for d in misses]
        results = nix('build', '--json', '--no-link', '--keep-going', '--max-jobs', '2', *drvs)
        for declaration in misses:
            result, = [r for r in results if r['drvPath'] == declaration['artifact']['drvPath']]
            artifacts.append(declaration)
            receipts.append({k: declaration[k] for k in ('system', 'role', 'group', 'check')} |
                            {'build': [result], 'checks': []})
    (root / 'groups.json').write_text(json.dumps({
        'receipts': receipts, 'artifacts': artifacts, 'inventories': inventory,
    }))


if __name__ == '__main__':
    plan(Path(os.environ['RUNNER_TEMP']), os.environ['SYSTEM'])
