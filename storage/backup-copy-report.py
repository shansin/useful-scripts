#!/usr/bin/env python3
"""Takes one report from len-linux about its copy of this machine's backup.

Runs on sb-linux as the forced command of an SSH key, so it is all that key
can do: read a small JSON object from standard input and file the known fields
where backup-copy-check.py looks. Installed as ~/.local/bin/backup-copy-report.
See pull-backup.sh.
"""
import json
import os
import sys
import tempfile

DEST = os.path.expanduser('~/.local/state/backup-copy/status.json')
FIELDS = {'at': str, 'ok': bool, 'message': str, 'newest_snapshot': str, 'free_gb': int, 'restore_tested': str}

raw = sys.stdin.buffer.read(4097)
if len(raw) > 4096:
    sys.exit('report too large')
try:
    data = json.loads(raw)
    report = {k: data[k] for k in FIELDS}
except (ValueError, KeyError, TypeError) as err:
    sys.exit(f'not a report: {err!r}')
if any(type(report[k]) is not t for k, t in FIELDS.items()):
    sys.exit('not a report: wrong types')

os.makedirs(os.path.dirname(DEST), mode=0o700, exist_ok=True)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(DEST))
with os.fdopen(fd, 'w') as f:
    json.dump(report, f, indent=1)
os.replace(tmp, DEST)
