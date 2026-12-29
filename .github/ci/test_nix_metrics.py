"""Run with python3 .github/ci/test_nix_metrics.py."""
from io import BytesIO, StringIO
import json
from zipfile import ZIP_DEFLATED, ZipFile

from evidence import FORMAT, proof_name
from nix_metrics import MAX_DRVS, collect, refresh_comparison
from nix_timing import consume


def archive(**files):
    data = BytesIO()
    with ZipFile(data, 'w', ZIP_DEFLATED) as zipped:
        for name, value in files.items():
            zipped.writestr(name, json.dumps(value))
    return data.getvalue()


def test_nix_metrics():
    base = 'a' * 40
    drv = '/nix/store/' + 'b' * 32 + '-tool.drv'
    sample = dict(drvs=[], evaluation=3, memory=256, base=base)
    events = [dict(action='start', type=kind, fields=[drv, 'private'], id=1) if kind else dict(action='stop', id=1)
              for kind in [105, 0, 108, 0, 105, 0]]
    consume(['@nix ' + json.dumps(e) for e in events], StringIO(), iter(range(6)).__next__, sample=sample)
    files, runs = {}, {1: [], 2: []}
    downloads = []

    def add(run, name, data):
        aid = len(files) + 1
        files[aid] = data
        runs[run].append(dict(name=name, id=aid, size_in_bytes=len(data), expired=False))

    conclusion = 'success'
    def api(path, binary=False):
        if binary:
            downloads.append(path)
            return files[int(path.split('/')[2])]
        if path.startswith('actions/workflows/'):
            assert f'head_sha={base}' in path
            return dict(workflow_runs=[dict(id=2, head_sha=base, conclusion=conclusion)])
        rows = runs[int(path.split('/')[2])]
        offset = 100 * (int(path.rsplit('=', 1)[1]) - 1)
        return dict(total_count=len(rows), artifacts=rows[offset:offset + 100])

    SYSTEMS = ('x86_64-linux', 'riscv64-linux', 'aarch64-darwin')
    plan = {}
    for index, system in enumerate(SYSTEMS):
        name = 'files/CI.md'
        plan[system] = dict(inventory=dict(fast=[dict(name=name, hosted=True)], runtime=[]))
        receipt = dict(role='build', group='checks', system=system, check=name, checks=[dict(name=name, drvPath=drv)])
        if index:
            receipt['reusedFrom'] = '2'
        prefix = f'ci-receipt-{system}-checks-group-'
        data = {'groups.json': dict(receipts=[receipt])}
        if not index:
            data['nix.jsonl'] = sample
        add(1, prefix + '1', archive(**data))
        receipt['check'] = ''
        if not index:
            receipt['checks'][0]['drvPath'] = drv.replace('b', 'c')
        add(2, prefix + '2', archive(**{'ci-receipt.json': receipt}))
    batch = [dict(name='a', build=[{}], reusedFrom='2'), dict(name='b', build=[{}]), dict(name='c')]
    for row in batch:
        row['artifact'] = dict(drvPath=drv)
    plan[SYSTEMS[0]]['inventory']['runtime'] = [dict(name=e['name'], hosted=True) for e in batch]
    add(1, 'runtime-batch-1-9', archive(**{'batch.json': batch}))
    add(1, 'required-check-inventory-1', archive(**{'check-inventory.json': plan}))
    add(2, 'required-check-inventory-2', archive(**{'check-inventory.json': plan}))
    worker = dict(drvs=sample['drvs'][:1], built=1, substituted=0, buildSeconds=1, substitutionSeconds=0)
    add(1, 'ci-receipt-x86_64-linux-runtime-c-1', archive(**{'groups.json': {}, 'nix.jsonl': worker}))
    add(2, 'check-inventory-x86_64-linux-checks-2', archive(**{'check-inventory.json': {
        'runtime': [dict(name=e['name'], drvPath=drv) for e in batch]}}))
    jobs = [dict(id=123, name='Checks and outputs (x86_64-linux)', run_attempt=1),
            dict(id=124, name='runtime (2) / c (x86_64-linux)', run_attempt=1)]
    data = collect(dict(id=1, run_attempt=1, event='pull_request'), api, jobs)
    assert len(downloads) == len(set(downloads))
    group, vm = data['activities']
    assert group['jobId'] == 123 and vm['jobId'] == 124 and vm['check'] == 'c'
    assert group['evaluationSeconds'] == 3 and group['memory'] == 256 and vm['evaluationSeconds'] is None
    assert group['substituted'] == group['substitutionSeconds'] == 1
    assert group['drvs'] == [(drv[11:], 1)] * 2 and vm['drvs'] == [(drv[11:], 1)]
    assert not data['activitiesTruncated']
    assert data['baseSha'] == base
    assert data['total'] == 3 and data['reused'] == 2 and data['changed'] == 1 and data['workload'] == 'narrow'
    assert data['invalidated'] == ['x86_64-linux: files/CI.md']
    assert data['runtime'] == dict(total=3, reused=1, substituted=1)
    assert data['unchangedMisses'] == [] and data['repeatDispatches'] == ['x86_64-linux: c']
    runs[1][-1]['expired'] = True
    assert collect(dict(id=1), api)['repeatDispatches'] is None
    runs[1][-1]['expired'] = False
    assert data['built'] == 3 and data['substituted'] == 1 and data['duplicates'] == 2
    assert data['buildSeconds'] == 3 and data['substitutionSeconds'] == 1
    assert data['runtimeSampled'] == data['runtimeWorkers'] == 1
    assert data['platforms'] == [dict(name=SYSTEMS[0], evaluation=3, memory=256)]
    assert data['expensive'] == [dict(name='tool', seconds=3, count=3)]
    assert 'private' not in json.dumps(data) and '/nix/store' not in json.dumps(data)
    retry = dict(id=1, run_attempt=2, event='pull_request')
    add(1, 'ci-receipt-bootstrap-1', archive(**{'groups.json': dict(inactiveGroups=[], receipts=[])}))
    intact = collect(retry, api, jobs)
    assert intact['total'] == data['total']
    runs[1].pop()
    add(1, 'ci-receipt-bootstrap-1', archive(**{'groups.json': dict(inactiveGroups='checks')}))
    damaged = collect(retry, api, jobs)
    assert damaged['total'] is None and damaged['runtime'] == intact['runtime']
    assert damaged['built'] == 3 and damaged['activities'] == intact['activities']
    assert damaged['activitiesTruncated'] and damaged['membersTruncated']
    runs[1].pop()
    # A retry can leave a prior worker's sidecar without its current layout.
    # Independent runtime samples don't depend on that layout.
    saved, runs[1] = runs[1], []
    add(1, 'ci-receipt-aarch64-darwin-checks-group-1', archive(**{'nix.jsonl': worker}))
    add(1, 'ci-receipt-aarch64-darwin-runtime-group-1', archive(**{'nix.jsonl': worker}))
    for layout in (None, 'invalid', [], ['checks']):
        if layout is not None:
            add(1, 'ci-receipt-bootstrap-1', archive(**{'groups.json': dict(inactiveGroups=layout)}))
        retried = collect(retry, api, jobs)
        groups = {a['group'] for a in retried['activities']}
        assert groups == ({'checks', 'runtime'} if layout == [] else {'runtime'})
        assert retried['built'] == retried['buildSeconds'] == (2 if layout == [] else 1)
        assert retried['activitiesTruncated'] == retried['membersTruncated'] == (layout in (None, 'invalid'))
        if layout is not None:
            runs[1].pop()
    runs[1] = saved
    conclusion = None
    pending = collect(dict(id=1, run_attempt=1, event='pull_request'), api, jobs)
    assert pending['pendingBase'] and pending['unchangedMisses'] is pending['repeatDispatches'] is None
    conclusion = 'success'
    # The PR's fast receipt disappears while main is building. Retain the
    # original job measurements and compare the complete saved identities.
    runs[1][0]['expired'] = True
    refreshed = refresh_comparison(json.loads(json.dumps(pending)), api)
    assert refreshed == json.loads(json.dumps(data))
    runs[1][0]['expired'] = False
    original = files.copy()
    for aid, system in zip((1, 3, 5), SYSTEMS):
        clean = dict(role='build', group='checks', system=system, check=name, checks=[dict(name=name, drvPath=drv)])
        files[aid] = archive(**{'groups.json': dict(receipts=[clean]), 'nix.jsonl': sample | dict(cold=True)})
    cold = collect(dict(id=1), api)
    assert cold['workload'] == 'cold' and cold['changed'] == 1 and not cold.get('pendingBase')
    assert cold['unchangedMisses'] == ['aarch64-darwin: files/CI.md', 'riscv64-linux: files/CI.md']
    files[3] = files[4]  # Mixed aggregate and per-check receipts lack complete reuse data.
    mixed = collect(dict(id=1), api)
    assert mixed['unchangedMisses'] is mixed['reused'] is None
    assert mixed['repeatDispatches'] == ['x86_64-linux: c']
    files.update(original)
    # Removing a check is a workload change even when all survivors match.
    plan[SYSTEMS[0]]['inventory']['fast'].append(dict(name='old', hosted=True))
    files[9] = archive(**{'check-inventory.json': plan})
    before = dict(role='build', group='checks', system=SYSTEMS[0], check='',
                  checks=[dict(name=n, drvPath=drv) for n in (name, 'old')])
    files[2] = archive(**{'ci-receipt.json': before})
    removed = collect(dict(id=1), api)
    assert removed['removed'] == removed['changed'] == 1 and removed['compared'] == 7
    assert removed['workload'] == 'narrow' and 'removed' in removed['invalidated'][0]
    assert removed['unchangedMisses'] == ['x86_64-linux: files/CI.md']
    batch[2]['artifact']['drvPath'] = drv.replace('b', 'c')
    files[7] = archive(**{'batch.json': batch})
    assert collect(dict(id=1), api)['repeatDispatches'] == []
    batch[2]['artifact']['drvPath'] = drv
    batch[0]['artifact']['drvPath'] = drv.replace('b', 'c')
    files[7] = archive(**{'batch.json': batch})
    assert collect(dict(id=1), api)['workload'] == 'broad'
    files[7] = archive(**{'batch.json': batch[:-1]})
    incomplete = collect(dict(id=1), api)
    assert incomplete['runtime'] is None and incomplete['workload'] == 'unknown'
    assert incomplete['unchangedMisses'] is incomplete['repeatDispatches'] is None
    files[7] = archive(**{'batch.json': batch})
    files[2] = archive(**{'groups.json': 'x' * 1048577})
    assert collect(dict(id=1), api)['workload'] == 'unknown'
    for broken in (b'not an archive', archive(**{'groups.json': {}, 'nix.jsonl': {'built': 900}})):
        files[1] = broken
        partial = collect(dict(id=1), api)
        assert partial['total'] is None and partial['runtime']['total'] == 3
        assert partial['built'] == partial['runtimeSampled'] == partial['runtimeWorkers'] == 1
        assert partial['buildSeconds'] == 1 and partial['duplicates'] == 0

    runs[1][:0] = [dict(id=1000+i, expired=True) for i in range(100)]
    assert collect(dict(id=1), api)['runtime']['total'] == 3
    runs[1][0]['id'] = runs[1][1]['id']
    try:
        collect(dict(id=1), api)
    except ValueError:
        pass
    else:
        raise AssertionError('persisted a partial page of artifacts')


def test_partial_activities():
    system = 'x86_64-linux'
    run = dict(id=3, run_attempt=2, event='push')
    job = dict(id=8, name=f'checks ({system})', run_attempt=1)
    receipt = dict(system=system, group='checks', role='build', attempt=1, check='foo')
    sample = dict(built=1, buildSeconds=2, substituted=0, substitutionSeconds=0,
                  drvs=[['a' * 32 + '-x.drv', 2]], evaluation=0, memory=5, base=None, env='private')
    item = dict(id=10, name=f'ci-receipt-{system}-checks-group-3', expired=False, size_in_bytes=100)

    def api(path, binary=False):
        if binary:
            return archive(**{'groups.json': dict(receipts=[receipt]), 'nix.jsonl': sample})
        return dict(total_count=1, artifacts=[item])

    data = collect(run, api, [job, job | dict(id=9, run_attempt=2)])
    assert data['total'] is None and data['activities'][0]['jobId'] == 8
    assert data['activities'][0]['evaluationSeconds'] == 0 and 'private' not in json.dumps(data)
    assert collect(run, api, [job, job | dict(id=10)])['activities'][0]['jobId'] is None
    receipt['reusedFrom'] = '7'
    assert collect(run, api, [job])['activities'][0]['attempt'] is None
    sample.update(built=MAX_DRVS+1, drvs=sample['drvs'] * (MAX_DRVS+1), buildSeconds=2*(MAX_DRVS+1))
    data = collect(run, api)
    assert data['activitiesTruncated'] and len(data['activities'][0]['drvs']) == MAX_DRVS
    assert data['built'] == MAX_DRVS+1 and data['duplicates'] == MAX_DRVS
    for invalid in (['/nix/store/private.drv', 1], ['a' * 32 + '-x.drv', True]):
        sample.update(drvs=[invalid])
        data = collect(run, api)
        assert data is None
    item['expired'] = True
    assert collect(run, api) is None


def test_publication():
    run = dict(id=123, run_attempt=1, event='push', head_sha='a' * 40)
    proof = dict(format=FORMAT, run='123', attempt=1, event='push', source=run['head_sha'],
                 plan={'x86_64-linux': {}}, builds=[], results={'app': {}})
    def api(path, binary=False):
        if binary:
            return archive(**{'proof.json': proof})
        return dict(total_count=1, artifacts=[dict(id=1, name=proof_name(1), expired=False, size_in_bytes=512)])

    assert collect(run, api)['publication'] == dict(partial=False, builds=0, native=1, failed=0)
    proof.update(partial=True, failed=[{}])
    assert collect(run, api)['publication'] == dict(partial=True, builds=0, native=1, failed=1)
    proof['failed'] = None
    assert collect(run, api) is None
    proof.update(failed=[], format='incompatible')
    assert collect(run, api) is None


if __name__ == '__main__':
    test_nix_metrics()
    test_partial_activities()
    test_publication()
