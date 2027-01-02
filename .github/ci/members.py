"""Project member observations, not verifier inputs, from optional CI artifacts."""
import re

X86 = 'x86_64-linux'
SYSTEM = r'[a-z0-9_]{1,32}-[a-z0-9_]{1,15}'
GROUP = re.compile(r'[A-Za-z0-9][A-Za-z0-9._+-]{0,63}')
OWNER = re.compile(r'(hosts|clusters)\.[a-z0-9-]{1,64}( / [a-z0-9-]{1,64})?')


def _dict(value):
    return value if isinstance(value, dict) else {}


def _run(value):
    if type(value) is int and 0 < value < 10**18:
        return str(value)
    if isinstance(value, str) and re.fullmatch('[1-9][0-9]{0,17}', value):
        return value


def _identity(system, group, name, artifact):
    from nix_metrics import CHECK_NAME, DRV
    path = _dict(artifact).get('drvPath')
    if (isinstance(system, str) and re.fullmatch(SYSTEM, system)
            and isinstance(group, str) and GROUP.fullmatch(group)
            and isinstance(name, str) and len(name) <= 128 and CHECK_NAME.fullmatch(name)
            and ('/' not in name or group == 'checks' and name.startswith('files/'))
            and isinstance(path, str) and path.startswith('/nix/store/') and DRV.fullmatch(path[11:])):
        return system, group, name, path[11:]


def _member(row, artifact):
    role, group, check = row.get('role'), row.get('group'), row.get('check')
    if role == 'bootstrap' and (group != 'darwinLinuxBuilder' or row.get('system') != 'aarch64-linux'):
        return None
    if role in ('native', 'bootstrap') and check == '':
        group, check = role, group
    elif role != 'build' or group in ('native', 'bootstrap'):
        return None
    return _identity(row.get('system'), group, check, artifact)


def _build(row):
    builds = row.get('build')
    if isinstance(builds, list) and len(builds) == 1:
        return builds[0]


def _selected(proofs):
    # A damaged selection cannot establish the absence of a matching proof.
    if not isinstance(proofs, list) or not 0 < len(proofs) <= 128:
        return None
    index = {}
    for proof in proofs:
        builds, native = _dict(proof).get('builds'), _dict(proof).get('results')
        if not isinstance(builds, list) or not isinstance(native, dict) or not _run(proof.get('run')):
            return None
        for row in builds:
            key = _member(_dict(row), _build(_dict(row)))
            if not key or key[1] == 'native':
                return None
            index.setdefault(key[:3], {})[key[3]] = None
        for name, result in native.items():
            app = _dict(_dict(result).get('application'))
            key = _identity(app.get('system'), 'native', name, _dict(result).get('artifact'))
            if not key or app.get('name') != name:
                return None
            index.setdefault(key[:3], {}).setdefault(key[3], []).append(result)
    return index


def _runner(value):
    return isinstance(value, dict) and all(isinstance(value.get(k), str) and value[k]
                                           for k in ('os', 'image', 'kernel', 'docker'))


def observe(run, artifacts, read, jobs=None, *, coverage=None):
    from nix_metrics import job_id
    rid, attempt = run['id'], run.get('run_attempt', 1)
    event = run.get('event')
    if coverage is None:
        coverage = {}
    coverage['membersTruncated'] = False

    def limited(values, limit):
        if len(values) <= limit:
            return values
        coverage['membersTruncated'] = True
        return values[:limit]

    def _rows(value):
        if isinstance(value, list):
            for row in limited(value, 1024):
                if isinstance(row, dict):
                    yield row

    def get(name, filename):
        if name in artifacts:
            return read(artifacts[name], filename)

    def producer(name):
        # The collector removes copied jobs. A failed-only retry inherits
        # the outputs of the last actual producer, not a new archive.
        return max((j['run_attempt'] for j in jobs or () if j['name'] == name), default=attempt)

    inventory = f'required-check-inventory-{rid}'
    plan = _dict(get(inventory, 'check-inventory.json'))
    reuse = _dict(get(inventory, 'reuse.json'))
    plan_attempt = producer('Discover platforms and trusted main executions')
    selected = _selected(get(f'ci-base-{plan_attempt}', 'evidence.json')) if event == 'pull_request' else None
    runners = []
    if selected and any(key[1] == 'native' for key in selected):
        inventory_attempt = producer('Inventory checks and resolve native applications')
        fingerprints = [n for n in artifacts if re.fullmatch(fr'executor-(inventory|linux)-[0-9]*-{inventory_attempt}', n)]
        if len(fingerprints) > 8:
            coverage['membersTruncated'] = True
        elif any(n.startswith('executor-inventory-') for n in fingerprints):
            runners = [get(n, 'runner.json') for n in fingerprints]

    def reason(key, current):
        if event in ('push', 'schedule'):
            return 'independent'
        if selected is None or current is None or current < plan_attempt:
            return 'unknown'
        system, group, name, drv = key
        candidates = selected.get(key[:3])
        if not candidates:
            return 'missing-proof'
        if drv not in candidates:
            return 'changed-identity'
        if group == 'native' and system == X86 and runners and all(map(_runner, runners)):
            platform = _dict(plan.get(system))
            artifact = _dict(platform.get('nativeArtifacts')).get(name)
            app = next((a for a in _rows(platform.get('nativeApplications')) if a.get('name') == name), None)
            if app and artifact and all(p['application'] == app | {'system': system} and p['artifact'] == artifact
                                        and _runner(p.get('runner')) and p['runner'] not in runners
                                        for p in candidates[drv]):
                return 'runner-mismatch'
        return 'unknown'

    records = {}

    def add(key, resolution, current=None, source=None, fresh=False):
        if len(records) >= 1024:
            coverage['membersTruncated'] = True
            return
        if not key or (current is not None and (type(current) is not int or not 1 <= current <= 9999)):
            return
        system, group, name, drv = key
        record = dict(system=system, group=group, name=name, drv=drv, resolution=resolution)
        if source is not None:
            origin = _run(source)
            if not origin:
                return
            # A copied receipt's attempt belongs to the source run, not this PR.
            record.update(resolution='reused', reusedFrom=origin)
        else:
            if current is not None and current > attempt:
                return
            if group == 'runtime' and resolution in ('planned', 'executed', 'failed') and jobs:
                worker_attempt = attempt if resolution == 'planned' or attempt == 1 else current
                worker = job_id(jobs, system, group, name, worker_attempt)
                if worker is not None:
                    record['jobId'] = worker
                    if resolution == 'planned':
                        record['resolution'] = 'dispatched'
                        current = attempt
            if current is not None:
                record['attempt'] = current
            if resolution == 'substituted':
                record['missReason'] = 'signed-substitution'
            elif resolution != 'unknown':
                record['missReason'] = ('fresh-after-failure' if group == 'runtime' and fresh is True
                                        else reason(key, current or (1 if attempt == 1 else None)))
        if group in ('checks', 'runtime', 'native'):
            platform = _dict(plan.get(system))
            obligation = _dict(platform.get('verificationRequirements')).get(name)
            if obligation in ('native', 'fast', 'portable', 'container', 'vm'):
                record['obligation'] = obligation
            owners = _dict(platform.get('verificationOwners')).get(name)
            if isinstance(owners, list) and len(owners) <= 16 and all(
                    isinstance(o, str) and OWNER.fullmatch(o) for o in owners):
                record['owners'] = owners
        records[key, current if resolution == 'failed' else None] = record

    def receipt(row):
        if row.get('role') == 'build' and row.get('group') == 'checks' and row.get('check') == '':
            for check in _rows(row.get('checks')):
                add(_identity(row.get('system'), 'checks', check.get('name'), check), 'unknown')
            return
        key = _member(row, _build(row))
        if row.get('role') == 'build' and row.get('group') in ('checks', 'runtime'):
            checks = row.get('checks')
            if not isinstance(checks, list) or len(checks) != 1 or _dict(checks[0]).get('name') != row.get('check'):
                return
            member = _member(row, checks[0])
            if 'build' not in row:
                key = member
            elif member != key:
                return
        add(key, 'executed', row.get('attempt'), row.get('reusedFrom'), row.get('fresh'))

    failures = (fr'ci-(?:metrics-)?failure-(?:(?:build|linux|darwin-build|native-applications|'
                fr'bootstrap-darwin-builder|execute-[0-9]+)-[0-9]*|packages-{SYSTEM})-{rid}-([1-9][0-9]{{0,3}})')
    receipts = fr'ci-receipt-(?:bootstrap|native-[\w.-]+|[\w.-]+-(?:group|runtime-[\w.%+-]+))-{rid}'
    # Limit optional downloads independently of the artifact-list page size.
    for n in limited([n for n in artifacts if re.fullmatch(failures, n)], 16):
        failed_attempt = int(re.fullmatch(failures, n)[1])
        if 'run_attempt' in run and failed_attempt > attempt:
            continue
        for row in _rows(get(n, 'failed.json')):
            add(_member(row, row.get('artifact')), 'failed', failed_attempt)
    for n in limited([n for n in artifacts if re.fullmatch(receipts, n)], 48):
        bundle = _dict(get(n, 'groups.json'))
        for row in _rows(bundle.get('receipts')):
            receipt(row)
        if n == f'ci-receipt-bootstrap-{rid}':
            receipt(_dict(get(n, 'ci-receipt.json')))

    for name, selection in reuse.items():
        if isinstance(selection, dict) and _run(selection.get('run')):
            native = _dict(_dict(plan.get(X86)).get('nativeArtifacts'))
            add(_identity(X86, 'native', name, native.get(name, selection.get('artifact'))),
                'reused', source=selection['run'])

    legacy = f'runtime-plan-{rid}'
    lanes = [n for n in artifacts if re.fullmatch(fr'runtime-batch-{rid}-[0-9]+', n)]
    batches = ([_dict(get(legacy, 'runtime-plan.json')).get('checks')] if legacy in artifacts
               else (get(n, 'batch.json') for n in limited(lanes, 12)))
    for batch in batches:
        for entry in _rows(batch):
            key = _identity(X86, 'runtime', entry.get('name'), entry.get('artifact'))
            if not key:
                continue
            if 'reusedFrom' in entry and not _run(entry['reusedFrom']):
                continue
            if 'build' in entry:
                if _identity(*key[:3], _build(entry)) == key:
                    add(key, 'substituted', source=entry.get('reusedFrom'))
            elif 'reusedFrom' not in entry and (key, None) not in records:
                # A qualified worker can run a declared Rewind variant instead
                # of the default QEMU derivation. It is still a single job.
                alternatives = _dict(entry.get('alternatives'))
                if any((alt, None) in records or (alt, attempt) in records
                       for alt in (_identity(*key[:3], artifact) for artifact in alternatives.values())):
                    continue
                failed = records.get((key, attempt))
                if not failed:
                    add(key, 'planned', fresh=entry.get('fresh'))
                elif entry.get('fresh') is True:
                    failed['missReason'] = 'fresh-after-failure'
    # A worker may have been dispatched without publishing a receipt. Only
    # attach that observation to the exact identity from its platform inventory.
    if jobs:
        platforms = [m[1] for n in artifacts if (m := re.fullmatch(fr'check-inventory-({SYSTEM})-checks-{rid}', n))]
        for system in limited(platforms, 8):
            if system == X86 and event == 'pull_request':
                continue
            platform = _dict(get(f'check-inventory-{system}-checks-{rid}', 'check-inventory.json'))
            for item in _rows(platform.get('runtime')):
                key = _identity(system, 'runtime', item.get('name'), item)
                if (key and (key, None) not in records and (key, attempt) not in records
                        and job_id(jobs, system, 'runtime', key[2], attempt)):
                    add(key, 'planned', attempt)
    return list(records.values())
