"""Run inside the pinned, networkless Kanidm container. No server logs or tokens out."""

import http.client
import json
import ssl
import subprocess
import sys
import time


COMMAND = ['/sbin/kanidmd', '-c', '/server.toml']


def native(*args):
    return subprocess.run(COMMAND + list(args), check=True, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, text=True).stdout


def request(method, path, body=None, headers=None):
    conn = http.client.HTTPSConnection('identity.example.test', 8443, context=context, timeout=10)
    try:
        conn.request(method, '/status' if path == 'status' else '/v1/' + path,
                     None if body is None else json.dumps(body),
                     {'Content-Type': 'application/json', **(headers or {})})
        response = conn.getresponse()
        if response.status != 200:
            raise SystemExit(f'{method} {path}: HTTP {response.status}')
        return response.headers, json.loads(response.read() or b'null')
    finally:
        conn.close()


def login(password):
    headers, _ = request('POST', 'auth', {'step': {'init': 'idm_admin'}})
    key = 'X-KANIDM-AUTH-SESSION-ID'
    session = {key: headers[key]}
    request('POST', 'auth', {'step': {'begin': 'password'}}, session)
    _, reply = request('POST', 'auth', {'step': {'cred': {'password': password}}}, session)
    return {'Authorization': 'Bearer ' + reply['state']['success']}


def check(admin, later):
    def get(path):
        return request('GET', path, headers=admin)[1]

    person = get('person/fixture-alice')['attrs']
    group = get('group/fixture-readers')['attrs']
    members = [spn.split('@')[0] for spn in group.get('member', [])]
    names = {entry['attrs']['name'][0] for entry in get('person')}
    if person['displayname'] != ['Alice Example']:
        raise SystemExit('unexpected account')
    if members != ['fixture-bob' if later else 'fixture-alice']:
        print('unexpected membership', file=sys.stderr)
        raise SystemExit(42)
    if ('fixture-bob' in names) != later:
        raise SystemExit('unexpected account history')


mode, = sys.argv[1:]
if mode == 'verify':
    native('database', 'restore', '/backup.json.gz')
native('cert-generate')
context = ssl.create_default_context(cafile='/data/ca.pem')
server = subprocess.Popen(COMMAND + ['server'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    for _ in range(300):
        if server.poll() is not None:
            raise SystemExit('server exited')
        try:
            request('GET', 'status')
            break
        except ConnectionRefusedError:
            time.sleep(0.2)
    else:
        raise SystemExit('server readiness timed out')

    if mode == 'seed':
        result = native('scripting', 'recover-account', 'idm_admin')
        password = next(row['output'] for line in result.splitlines() if line.startswith('{')
                        and (row := json.loads(line)).get('status') == 'ok')
        # Only the seed process has stdout redirected to the private credential file.
        print(password)
    else:
        password = sys.stdin.read().strip()
    admin = login(password)
    if mode in ('seed', 'change'):
        alice = 'fixture-alice'
        group = 'group/fixture-readers/_attr/member'
        if mode == 'seed':
            request('POST', 'group', {'attrs': {'name': ['fixture-readers']}}, admin)
            member, display = alice, 'Alice Example'
        else:
            request('DELETE', group, [alice], admin)
            member, display = 'fixture-bob', 'Bob Example'
        request('POST', 'person', {'attrs': {'name': [member], 'displayname': [display]}}, admin)
        request('POST', group, [member], admin)
    check(admin, mode == 'change')
finally:
    server.terminate()
    server.wait(timeout=30)
