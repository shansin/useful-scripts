#!/usr/bin/env python3
"""Consistent copies of Hermes' SQLite databases, for Déjà Dup to back up.

Déjà Dup copies files as they are. A database Hermes is writing to (state.db
holds every chat, and changes all the time) can be caught half-written that
way, and a restore then hands back a corrupt file. So Déjà Dup runs this just
before every backup (its `custom-tool-setup` hook): each database under
~/.hermes is copied with SQLite's own backup API, which gives a consistent
picture of it even mid-write, checked, and put in ~/hermes-db-snapshot.

The live state.db is excluded from the backup and only its copy is kept, so
if that copy fails this exits non-zero, and Déjà Dup does not start the
backup (it reports it instead) rather than silently backing up no chats.

    hermes-db-snapshot.py           take the copies (what Déjà Dup runs)
    hermes-db-snapshot.py install   install to ~/.local/bin and tune Déjà Dup:
                                    the hook, excludes, daily, keep 90 days

Restore: put a copy back where its path says (Hermes stopped), e.g.
    cp ~/hermes-db-snapshot/state.db ~/.hermes/state.db
and delete any state.db-wal / state.db-shm next to it.
"""
import ast
import os
import shutil
import sqlite3
import subprocess
import sys
import time

HOME = os.path.expanduser('~')
SRC = os.path.join(HOME, '.hermes')
DEST = os.path.join(HOME, 'hermes-db-snapshot')
INSTALLED = os.path.join(HOME, '.local', 'bin', 'hermes-db-snapshot')

# Top-level parts of ~/.hermes that are code or downloads, not state: an
# update or reinstall brings them back, and their databases are caches.
NOT_STATE = {
    'hermes-agent', 'installs', 'tools', 'cache', 'node', 'venvs',
    'backups', '.curator_backups', '.skill-backups',
}

# Live databases left out of the backup: only their copy is kept, so a copy
# that fails has to stop the backup.
LIVE_EXCLUDED = ['state.db']

# What Déjà Dup leaves out, on top of the user's own excludes. Bulky, and
# rewritten by every Hermes update, which is what filled the backup drive.
EXCLUDES = [
    '.hermes/hermes-agent/node_modules',
    '.hermes/hermes-agent/venv',
    '.hermes/hermes-agent/.cache',
    '.hermes/installs',
    '.hermes/tools',
    '.hermes/cache',
    '.hermes/node',
] + [f'.hermes/{n}{s}' for n in LIVE_EXCLUDED for s in ('', '-wal', '-shm')]

KEEP_DAYS = 90


def databases():
    for root, dirs, files in os.walk(SRC):
        rel = os.path.relpath(root, SRC)
        dirs[:] = [
            d for d in dirs
            if not (rel == '.' and d in NOT_STATE) and d not in ('node_modules', '.git')
        ]
        for f in files:
            if not f.endswith('.db'):
                continue
            path = os.path.join(root, f)
            try:
                with open(path, 'rb') as fh:
                    if fh.read(16) != b'SQLite format 3\x00':
                        continue
            except OSError:
                continue
            yield os.path.relpath(path, SRC)


def copy(rel):
    src_path = os.path.join(SRC, rel)
    out = os.path.join(DEST, rel)
    tmp = out + '.tmp'
    os.makedirs(os.path.dirname(out), mode=0o700, exist_ok=True)
    if os.path.exists(tmp):
        os.remove(tmp)
    src = sqlite3.connect(src_path, timeout=60)
    try:
        dst = sqlite3.connect(tmp)
        try:
            src.backup(dst)
            ok = dst.execute('PRAGMA quick_check').fetchone()[0]
            if ok != 'ok':
                raise RuntimeError(f'copy failed its check: {ok}')
        finally:
            dst.close()
    finally:
        src.close()
    os.chmod(tmp, 0o600)
    os.replace(tmp, out)


def snapshot():
    os.makedirs(DEST, mode=0o700, exist_ok=True)
    started = time.time()
    found = sorted(databases())
    failed = []
    for rel in found:
        for attempt in range(3):
            try:
                copy(rel)
                break
            except Exception as err:  # noqa: BLE001 - reported below
                if attempt == 2:
                    failed.append((rel, err))
                else:
                    time.sleep(5)
    # Copies of databases that are gone would otherwise be restored as current.
    keep = set(found)
    for root, _dirs, files in os.walk(DEST):
        for f in files:
            rel = os.path.relpath(os.path.join(root, f), DEST)
            if rel.endswith('.db') and rel not in keep:
                os.remove(os.path.join(root, f))
    with open(os.path.join(DEST, 'README.txt'), 'w') as fh:
        fh.write(
            'Consistent copies of the SQLite databases in ~/.hermes, taken just before\n'
            'each Deja Dup backup by ~/.local/bin/hermes-db-snapshot. The live\n'
            f'{", ".join(LIVE_EXCLUDED)} is not in the backup: restore it from here.\n\n'
            'With Hermes stopped:  cp ~/hermes-db-snapshot/state.db ~/.hermes/state.db\n'
            'and delete ~/.hermes/state.db-wal and ~/.hermes/state.db-shm if present.\n'
        )
    stamp = time.strftime('%Y-%m-%d %H:%M:%S')
    lines = [f'{stamp}  {len(found) - len(failed)}/{len(found)} copied in {time.time() - started:.1f}s']
    lines += [f'  FAILED {rel}: {err}' for rel, err in failed]
    with open(os.path.join(DEST, 'last-run.txt'), 'w') as fh:
        fh.write('\n'.join(lines) + '\n')
    print('\n'.join(lines), file=sys.stderr)
    return 1 if any(rel in LIVE_EXCLUDED for rel, _ in failed) else 0


def gsettings(*args):
    env = dict(os.environ)
    # Over SSH there is no session bus in the environment, and gsettings
    # then writes to memory only: point it at the desktop's.
    env.setdefault('DBUS_SESSION_BUS_ADDRESS', f'unix:path=/run/user/{os.getuid()}/bus')
    return subprocess.run(['gsettings', *args], env=env, check=True,
                          capture_output=True, text=True).stdout.strip()


def install():
    os.makedirs(os.path.dirname(INSTALLED), exist_ok=True)
    shutil.copyfile(os.path.abspath(__file__), INSTALLED)
    os.chmod(INSTALLED, 0o755)
    if snapshot() != 0:
        sys.exit('The first copy failed; Deja Dup left unchanged.')

    schema = 'org.gnome.DejaDup'
    current = ast.literal_eval(gsettings('get', schema, 'exclude-list').removeprefix('@as '))
    wanted = list(current) + [os.path.join(HOME, p) for p in EXCLUDES
                              if os.path.join(HOME, p) not in current]
    gsettings('set', schema, 'exclude-list', repr(wanted))
    gsettings('set', schema, 'custom-tool-setup', INSTALLED)
    gsettings('set', schema, 'periodic', 'true')
    gsettings('set', schema, 'periodic-period', '1')
    if gsettings('get', schema, 'delete-after') == '0':
        gsettings('set', schema, 'delete-after', str(KEEP_DAYS))
    for key in ('custom-tool-setup', 'exclude-list', 'periodic-period', 'delete-after'):
        print(f'{key}: {gsettings("get", schema, key)}')


if __name__ == '__main__':
    if sys.argv[1:] == ['install']:
        install()
    elif sys.argv[1:]:
        sys.exit(__doc__)
    else:
        sys.exit(snapshot())
