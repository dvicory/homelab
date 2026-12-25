"""Reduce a failed job's transient log to a fixed public category."""
from io import BytesIO
import re
import select
import subprocess
import time

from evidence import REPO


_LIMIT = 8 * 1024 * 1024
_TIMEOUT = 10
_PREFIX = re.compile(rb'^(?:\d{4}-\d\d-\d\dT[\d:.]+Z )? *(?:[\w.+-]*> )?(?:##\[error\])?')
_REGISTRY = re.compile(
    rb'(?:[\w.-]+: )?registry (?:still throttling|throttled) image pull\b(?!.*; waiting)'
    rb'|(?:error response from daemon: )?toomanyrequests:')
_HTTP = re.compile(
    rb'(?:curl: \(22\) the requested url returned error: |(?:error: )?unable to download .*: http error '
    rb'|urllib.error.httperror: http error )(?:429|503)\b')
_NETWORK = re.compile(
    rb'curl: \((?:5|6|7|28|35|52|55|56)\)'
    rb'|(?:error: |fatal: |urllib.error.urlerror: |connectionerror: ).*'
    rb'(?:could not resolve|failed to connect|connection (?:reset|refused|timed out)'
    rb'|network is unreachable|temporary failure in name resolution)')


def _classify(log, step_name):
    # Actions prints the whole shell script before executing it, including heredocs.
    script = False
    result = 'Unknown'
    for raw in log:
        line = _PREFIX.sub(b'', re.sub(rb'\x1b\[[0-9;]*m', b'', raw)).rstrip().lower()
        if line.startswith(b'##[group]run '):
            script = True
        if script:
            if line.startswith(b'##[endgroup]'):
                script = False
            continue
        if _REGISTRY.match(line):
            result = 'Registry'
        elif _HTTP.match(line):
            result = 'Upstream'
        elif _NETWORK.match(line):
            result = 'Network'
        elif re.match(rb'^(?:e +)?assertionerror(?:$|:)|^failed \(failures=', line):
            result = 'Tests'
        elif result == 'Unknown' and line.startswith((b'error: cannot build ', b'error: builder for ', b'error: build of ')):
            result = 'Build'
    if result == 'Unknown' and step_name.startswith(
            ('Set up ', 'Install ', 'Configure ', 'Prepare ', 'Check out ', 'Enable ')):
        return 'Setup'
    return result


def cause(job_id, step_name):
    # gh may refuse ANSI logs without this flag. Its output never reaches a terminal.
    command = ['gh', 'api', '--allow-escape-sequences', f'repos/{REPO}/actions/jobs/{int(job_id)}/logs']
    deadline = time.monotonic() + _TIMEOUT
    log = BytesIO()
    try:
        with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as gh:
            try:
                while select.select([gh.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
                    chunk = gh.stdout.read1(min(65536, _LIMIT + 1 - log.tell()))
                    if not chunk:
                        if gh.wait(timeout=deadline - time.monotonic()) == 0:
                            log.seek(0)
                            return _classify(log, step_name)
                        break
                    log.write(chunk)
                    if log.tell() > _LIMIT:
                        return 'Unknown'
                    if time.monotonic() >= deadline:
                        break
            finally:
                if gh.poll() is None:
                    gh.kill()
    except (OSError, subprocess.TimeoutExpired):
        pass
    return None  # Unavailable, unlike a successful fetch with no recognized signal.
