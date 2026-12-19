#!/usr/bin/env python3
"""Is len-linux's copy of this machine's backup fresh? Silent when it is.

A Hermes script job on sb-linux (--no-agent). A problem goes to standard error
with exit 1: a failed run is what Hem pushes, and what it lists under "Needs
you" from the second day. Reads the report backup-copy-report.py filed, so it
also notices when len-linux stopped reporting at all. See pull-backup.sh.
"""
import datetime
import json
import os
import sys

STATUS = os.environ.get('BACKUP_COPY_STATUS') or os.path.expanduser('~/.local/state/backup-copy/status.json')
MAX_AGE_HOURS = 36


def age_hours(stamp):
    then = datetime.datetime.fromisoformat(stamp)
    return (datetime.datetime.now().astimezone() - then).total_seconds() / 3600


def problem():
    try:
        with open(STATUS) as f:
            s = json.load(f)
        reported, newest = age_hours(s['at']), s['newest_snapshot']
        if not s['ok']:
            return f"len-linux could not copy sb-linux's backup: {s['message']}"
        if reported > MAX_AGE_HOURS:
            return f'len-linux has not reported on the backup copy for {reported:.0f} hours. Is it on?'
        if age_hours(newest) > MAX_AGE_HOURS:
            return (f'sb-linux has not backed itself up for {age_hours(newest):.0f} hours. '
                    'Is the SD card mounted, and is the desktop logged in?')
    except FileNotFoundError:
        return 'len-linux has never reported on the backup copy'
    except (ValueError, KeyError, TypeError) as err:
        return f'the report on the backup copy cannot be read: {err!r}'
    return None


if __name__ == '__main__':
    found = problem()
    if found:
        sys.exit(found)
