"""Fixed, local ZFS operations. No snapshot or dataset names come from a receipt."""

import json
import os
from pathlib import Path
import re
import subprocess
import sys


operation, config_file = sys.argv[1:]
config = json.loads(Path(config_file).read_text())
request = json.load(sys.stdin)
source = config['source']
dataset = config['dataset']
prefix = config['prefix']
scratch = Path(config['scratch'])
parent = config['scratchDataset']


def require(ok):
    if not ok:
        sys.exit(1)


def output(*args):
    return subprocess.check_output(args, text=True).rstrip('\n')


def properties(fs, **expected):
    observed = output('zfs', 'list', '-Hp', '-o', ','.join(expected), fs)
    require(observed.split('\t') == list(expected.values()))


def mount(fs, path):
    require(path.resolve(strict=True) == path)
    require(output('findmnt', '-rnM', str(path), '-o', 'SOURCE,FSTYPE') == f'{fs} zfs')
    properties(fs, mountpoint=str(path), mounted='yes', sharenfs='off', sharesmb='off')


def store_id():
    return output('zfs', 'get', '-Hp', '-o', 'value', 'guid', dataset)


def points(store):
    # A missing pool, failed list, or unusable receiver is not an empty catalog.
    if dataset == source:
        mount(source, Path(config['path']))
    else:
        properties(dataset, mountpoint='none', canmount='off', mounted='no',
                   sharenfs='off', sharesmb='off', readonly='on')
    # Only committed snapshots have a GUID here. An interrupted incremental
    # receive may leave a resume token, but older snapshots remain usable.
    rows = output('zfs', 'list', '-Hpd', '1', '-t', 'snapshot', '-o', 'name,guid,creation', dataset)
    for row in rows.splitlines():
        name, guid, created = row.split('\t')
        if re.fullmatch(re.escape(f'{dataset}@{prefix}') + '[0-9a-f]{32}', name):
            # The owner accepts only this exact, non-recursive dataset.
            yield name, dict(id=guid, guid=guid, store=store, capturedAt=int(created), completedAt=None,
                             recoveryScope=config['recoveryScope'],
                             consistency='filesystem', scope=f'{source} (no child datasets)',
                             fidelity=['bytes', 'uid', 'gid', 'mode', 'links', 'posix-acl', 'xattr', 'sparse'],
                             complete=True)


def recover():
    [(snapshot, point)] = [item for item in points(store_id()) if item[1]['id'] == request['point']['id']]
    require(point == request['point'])
    dest = Path(request['destination'])
    require(dest.parent == scratch and re.fullmatch('[a-zA-Z0-9][a-zA-Z0-9_.-]*', dest.name))
    target = f'{parent}/{dest.name}'
    replica = f"{target}@{snapshot.split('@')[1]}"
    mount(parent, scratch)
    properties(parent, canmount='on', readonly='off')
    if operation == 'restore':
        # No rollback, force, property stream, recursive receive or implicit
        # mount. mkdir reserves the path; full receive requires a new dataset.
        children = output('zfs', 'list', '-Hd', '1', '-o', 'name', parent).splitlines()
        require(target not in children)
        dest.mkdir(mode=0o700)
        with subprocess.Popen(['zfs', 'send', snapshot], stdout=subprocess.PIPE) as send:
            try:
                subprocess.run(['zfs', 'receive', '-u', '-o', f'mountpoint={dest}',
                                '-o', 'canmount=noauto', '-o', 'sharenfs=off', '-o', 'sharesmb=off',
                                '-o', 'exec=off', '-o', 'devices=off', '-o', 'setuid=off',
                                '-o', 'acltype=posix', '-o', 'xattr=sa', '-o', 'atime=off', target],
                               stdin=send.stdout, check=True)
            finally:
                send.stdout.close()
            require(send.wait() == 0)
        properties(replica, guid=point['guid'])
        require(not any(dest.iterdir()) and not dest.is_symlink())
        subprocess.run(['zfs', 'mount', target], check=True)
    mount(target, dest)
    require(output('findmnt', '-rnRM', str(dest), '-o', 'TARGET') == str(dest))
    properties(target, canmount='noauto', exec='off', devices='off', setuid='off',
               acltype='posix', xattr='sa', atime='off')
    properties(replica, guid=point['guid'])
    receipt = dict(dataset=target, datasetGuid=output('zfs', 'get', '-Hp', '-o', 'value', 'guid', target),
                   snapshotGuid=point['guid'])
    if operation == 'restore':
        return dict(receipt=receipt)
    require(request['receipt'] == receipt)
    require(not output('zfs', 'diff', replica))
    return dict(verified=True)


require(request['version'] == 1 and request['operation'] == operation)
require(all(request[key] == config[key] for key in ('state', 'target', 'copy')))
if operation in ('points', 'status'):
    store = store_id()
    reply = dict(store=store, points=[point for _, point in points(store)])
    if operation == 'status':
        if dataset == source:
            reply['failed'] = output('systemctl', 'show', '--property=ExecMainStatus',
                                     '--value', config['unit']) != '0'
        else:
            reply['failed'] = output('zfs', 'get', '-H', '-o', 'value', 'receive_resume_token', dataset) != '-'
elif operation == 'backup':
    subprocess.run(['systemctl', 'start', '--no-block', config['unit']], check=True)
    reply = {}
else:
    require(operation in ('restore', 'verify'))
    reply = recover()
print(json.dumps(dict(version=1, **reply)))
