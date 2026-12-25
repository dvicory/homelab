"""Run offline with python3 -B .github/ci/test_diagnosis.py."""
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from subprocess import Popen
import sys
from unittest.mock import patch

import diagnosis


def classify(text, step='Build'):
    return diagnosis._classify(text.encode().splitlines(), step)


assert classify('media-live-acceptance: registry still throttling image pull after four attempts') == 'Registry'
assert classify('Registry throttled image pull (test); waiting 10s') == 'Unknown'
assert classify('2026-01-01T00:00:00.000Z        > curl: (22) The requested URL returned error: 429\n'
                'error: Cannot build output') == 'Upstream'
assert classify("error: unable to download 'https://raw.githubusercontent.com/example': HTTP error 503") == 'Upstream'
assert classify('##[error]fatal: unable to access remote: Could not resolve host') == 'Network'
assert classify('error: Cannot build output\nvm-test> AssertionError: network check failed') == 'Tests'
assert classify('error: builder for output failed with exit code 1') == 'Build'
assert classify('##[error]Process completed with exit code 1', 'Install Nix') == 'Setup'
assert classify('##[group]Run cat <<EOF\n\x1b[36mAssertionError: bad\x1b[0m\nEOF\n##[endgroup]\n'
                '+ echo curl: (22) The requested URL returned error: 429\n'
                'raise AssertionError("failed to connect")') == 'Unknown'


def run(script):
    def launch(command, **kwargs):
        assert kwargs['stderr'] == diagnosis.subprocess.DEVNULL
        return Popen([sys.executable, '-B', '-c', script], **kwargs)

    output = StringIO()
    with patch('diagnosis.subprocess.Popen', launch), redirect_stdout(output), redirect_stderr(output):
        result = diagnosis.cause(123, 'Build')
    assert not output.getvalue()
    return result


assert run("print('AssertionError: private')") == 'Tests'
assert run("print('Unclassified')") == 'Unknown'
assert run("print('AssertionError: private'); raise SystemExit('expired')") is None
with patch('diagnosis._LIMIT', 32):
    assert run("print('AssertionError: ' + 'x' * 100)") == 'Unknown'
with patch('diagnosis._TIMEOUT', 0.05):
    assert run("import time; time.sleep(1); print('AssertionError')") is None
