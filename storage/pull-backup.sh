#!/usr/bin/env bash
# pull-backup.sh — runs on len-linux: fetches sb-linux's nightly backup into a repo here.
#
#   sudo bash pull-backup.sh install     # restic, password, keys, repo, timer, first copy (idempotent)
#   sudo pull-backup run                 # fetch now (the timer runs this nightly)
#   sudo pull-backup run --maintenance   # ...and prune, verify, test a restore (auto on Sundays)
#   sudo pull-backup status              # snapshots, last success, next run
#   sudo pull-backup restore-test        # check that Hermes' databases open from this copy
#
# Why a pull, when bigrig pushes (system-backup.sh): sb-linux runs an AI agent with a shell, and
# that agent must hold no key to another machine. So the key lives here, root-only, and sb-linux
# only accepts it for reading files. Nothing on sb-linux can reach or delete this copy, and
# snapshots deleted there stay here until this machine's own retention drops them.
#
#   Source    Déjà Dup's restic repo on sb-linux's SD card (no password), over read-only SFTP.
#   Copy      /home/backup-sb-linux/repo, root-only, with a password of its own. Not under
#             /home/restic: bigrig's key can write there.
#   Schedule  03:50, after sb-linux's backup (03:40) and before bigrig's copy (04:10). A failed
#             run is tried twice more. Keep 7 daily / 4 weekly / 6 monthly / 1 yearly.
#   Report    After each run a small JSON goes back to sb-linux through a second key that can do
#             nothing but drop it off (backup-copy-report.py). A Hermes job there
#             (backup-copy-check.py) fails, and so shows in Hem, when a report is bad or missing.
set -euo pipefail

# ------------------------------------------------------------------ config (PB_* only for tests)
NAME=sb-linux
SRC_HOST=${PB_SRC_HOST:-sb-linux.encke-chicken.ts.net}
SRC_USER=${PB_SRC_USER:-shsin}
SRC_PATH=${PB_SRC_PATH:-/run/media/shsin/backup/sb-linux-bkups}
SRC_HOME=${PB_SRC_HOME:-/home/shsin}
BASE=${PB_BASE:-/home/backup-sb-linux}
CONF=${PB_CONF:-/root/.config/pull-backup}
PUBLIC=${PB_PUBLIC:-/etc/pull-backup}        # public keys only
MY_ADDR=${PB_MY_ADDR:-$(tailscale ip -4 2>/dev/null | head -1 || true)}
REPO=$BASE/repo
STATE=$BASE/state
PASSFILE=$CONF/$NAME.pass
READ_KEY=$CONF/$NAME-read
REPORT_KEY=$CONF/$NAME-report
KNOWN=$CONF/known_hosts
INSTALLED=/usr/local/sbin/pull-backup
UNIT=pull-backup
KEEP=(--group-by host --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --keep-yearly 1)
MIN_FREE_GB=20
export RESTIC_CACHE_DIR=$BASE/cache

die()  { echo "❌ ERROR: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }
ok()   { echo "    ✅ $*"; }
need_root() { [[ $EUID -eq 0 || -n ${PB_BASE:-} ]] || die "run with sudo"; }

ssh_opts() {  # $1 = key
  echo "-i $1 -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes -o ConnectTimeout=15" \
       "-o ServerAliveInterval=30 -o ServerAliveCountMax=6" \
       "-o UserKnownHostsFile=$KNOWN -o StrictHostKeyChecking=accept-new"
}
SRC=sftp:$SRC_USER@$SRC_HOST:$SRC_PATH
here()  { restic -r "$REPO" --password-file "$PASSFILE" "$@"; }
there() { restic -r "$SRC" --insecure-no-password --no-lock -o sftp.args="$(ssh_opts "$READ_KEY")" "$@"; }

free_gb() { df -BG --output=avail "$BASE" | tail -1 | tr -dc 0-9; }
newest()  { python3 -c '
import json, sys
text = sys.stdin.read()
if not text.strip(): sys.exit(1)   # restic failed and has said why
print(max((s["time"] for s in json.loads(text) or []), default=""))'; }

# ------------------------------------------------------------------ report to sb-linux
report() {  # $1 = ok|failed, $2 = message
  local json
  json=$(PB_OK=$1 PB_MSG=$2 PB_NEWEST=${NEWEST:-} PB_FREE=$(free_gb) \
         PB_TESTED=$(cat "$STATE/restore-tested" 2>/dev/null || true) python3 - <<'PY'
import datetime, json, os
e = os.environ
print(json.dumps({
    "at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
    "ok": e["PB_OK"] == "ok", "message": e["PB_MSG"][:300],
    "newest_snapshot": e["PB_NEWEST"], "free_gb": int(e["PB_FREE"] or 0),
    "restore_tested": e["PB_TESTED"],
}))
PY
  )
  # shellcheck disable=SC2046
  ssh -T $(ssh_opts "$REPORT_KEY") "$SRC_USER@$SRC_HOST" <<<"$json" \
    || echo "    ⚠️  could not send the report; sb-linux will notice it is missing"
}

# ------------------------------------------------------------------ commands
restore_test() {
  local t=$BASE/restore-test rc=0
  step "Restore test"
  rm -rf "$t"; install -d -m 700 "$t"
  here restore latest --target "$t" --include "$SRC_HOME/hermes-db-snapshot" --include "$SRC_HOME/restore" >/dev/null || rc=1
  if (( rc == 0 )); then
    python3 - "$t$SRC_HOME/hermes-db-snapshot" <<'PY' || rc=1
import pathlib, sqlite3, sys
root = pathlib.Path(sys.argv[1])
dbs = sorted(root.rglob("*.db"))
if not (root / "state.db").is_file():
    sys.exit("state.db (the chats) is not in the copy")
for p in dbs:
    c = sqlite3.connect(p)
    try:
        answer = c.execute("pragma integrity_check").fetchone()[0]
        if answer != "ok":
            sys.exit(f"{p.relative_to(root)} is damaged: {answer}")
        if p == root / "state.db":
            n = {t: c.execute(f"select count(*) from {t}").fetchone()[0] for t in ("sessions", "messages")}
            if not n["messages"]:
                sys.exit("state.db opens but holds no messages")
            print(f"    chats: {n['sessions']} sessions, {n['messages']} messages")
    finally:
        c.close()
print(f"    {len(dbs)} databases open and pass their checks")
PY
  fi
  rm -rf "$t"
  (( rc == 0 )) || return 1
  date +%F > "$STATE/restore-tested"
  ok "restored and readable"
}

# Each step runs outside `set -e` (it is called in a condition), so each checks itself.
fetch() {  # $1 = 1 for maintenance. Sets WHY on failure.
  local maintenance=$1
  WHY="less than $MIN_FREE_GB GB free on len-linux"
  (( $(free_gb) >= MIN_FREE_GB )) || return 1
  step "Reading $SRC"
  WHY="cannot read the backup on sb-linux (asleep, or its SD card is not mounted?)"
  NEWEST=$(there snapshots --json | newest) || return 1
  [[ -n $NEWEST ]] || { WHY="the backup on sb-linux holds no snapshots"; return 1; }
  ok "newest snapshot there: $NEWEST"
  step "Copying new snapshots"
  WHY="copying from sb-linux failed"
  restic -r "$REPO" --password-file "$PASSFILE" --no-lock -o sftp.args="$(ssh_opts "$READ_KEY")" \
    copy --from-repo "$SRC" --from-insecure-no-password || return 1
  NEWEST=$(here snapshots --json | newest) || return 1
  WHY="retention failed"
  here forget "${KEEP[@]}" | tail -2 || return 1
  if (( maintenance )); then
    step "Prune and verify"
    WHY="prune failed";  here prune | tail -2 || return 1
    WHY="the copy on len-linux failed verification"
    here check --read-data-subset=5% || return 1
  fi
  if (( maintenance )) || [[ ! -f $STATE/restore-tested ]]; then
    WHY="the restore test failed"; restore_test || return 1
  fi
}

cmd_run() {
  need_root
  local maintenance=0
  [[ ${1:-} == --maintenance || $(date +%u) == 7 ]] && maintenance=1
  [[ -f $REPO/config ]] || die "no repository yet: run install"
  exec 9>"$STATE/lock"; flock -n 9 || die "already running"
  NEWEST=; WHY=
  if fetch "$maintenance"; then
    date -Is > "$STATE/last-success"
    report ok "copied"
    step "Done"; ok "newest snapshot here: $NEWEST, $(free_gb) GB free"
  else
    report failed "$WHY"
    die "$WHY"
  fi
}

cmd_status() {
  need_root
  echo "last success:   $(cat "$STATE/last-success" 2>/dev/null || echo never)"
  echo "restore tested: $(cat "$STATE/restore-tested" 2>/dev/null || echo never)"
  echo "size / free:    $(du -sh "$REPO" | cut -f1) / $(free_gb) GB"
  systemctl list-timers "$UNIT.timer" --no-pager 2>/dev/null | sed -n 1,2p || true
  here snapshots
}

key_lines() {  # what sb-linux's authorized_keys gets
  local from=; [[ -n $MY_ADDR ]] && from="from=\"$MY_ADDR\","
  echo "${from}restrict,command=\"/usr/lib/openssh/sftp-server -R\" $(cat "$READ_KEY.pub")"
  echo "${from}restrict,command=\"$SRC_HOME/.local/bin/backup-copy-report\" $(cat "$REPORT_KEY.pub")"
}

cmd_install() {
  need_root
  [[ $(hostname) == len-linux ]] || die "this belongs on len-linux"
  local a b k i
  step "restic"
  command -v restic >/dev/null || { apt-get update -q && apt-get install -y -q restic; }
  ok "$(restic version)"

  step "Folders, password and keys"
  install -d -m 700 "$BASE" "$STATE" "$CONF"
  install -d -m 755 "$PUBLIC"
  if [[ ! -s $PASSFILE ]]; then
    echo "    Choose a password for this copy. Save it in your password manager first:"
    echo "    without it the copy cannot be opened, by anyone."
    read -rsp "    Password: " a; echo
    read -rsp "    Again:    " b; echo
    [[ -n $a && $a == "$b" ]] || die "empty, or the two differ. Nothing was saved; run install again"
    ( umask 077; printf '%s\n' "$a" > "$PASSFILE" )
  fi
  for k in "$READ_KEY" "$REPORT_KEY"; do
    [[ -f $k ]] || ssh-keygen -q -t ed25519 -N '' -C "$(basename "$k")@len-linux" -f "$k"
  done
  key_lines > "$PUBLIC/$NAME.authorized_keys"
  chmod 644 "$PUBLIC/$NAME.authorized_keys"
  [[ -f $REPO/config ]] || here init
  ok "repository $REPO"

  step "Service and timer"
  [[ $(readlink -f "$0") == "$INSTALLED" ]] || install -m 755 "$0" "$INSTALLED"
  cat > "/etc/systemd/system/$UNIT.service" <<UNITFILE
[Unit]
Description=Fetch sb-linux's nightly backup
RequiresMountsFor=/home
Wants=network-online.target
After=network-online.target tailscaled.service
StartLimitIntervalSec=4h
StartLimitBurst=3

[Service]
Type=oneshot
ExecStart=$INSTALLED run
Restart=on-failure
RestartSec=15min
Nice=19
IOSchedulingClass=idle
TimeoutStartSec=6h
UNITFILE
  cat > "/etc/systemd/system/$UNIT.timer" <<UNITFILE
[Unit]
Description=Nightly copy of sb-linux's backup

[Timer]
OnCalendar=*-*-* 03:50:00
Persistent=true
AccuracySec=1min

[Install]
WantedBy=timers.target
UNITFILE
  systemctl daemon-reload
  ok "installed"

  step "Waiting for sb-linux to accept the keys (up to 30 minutes)"
  echo "    These two lines belong in $SRC_USER@$NAME:~/.ssh/authorized_keys:"
  sed 's/^/      /' "$PUBLIC/$NAME.authorized_keys"
  for (( i = 0; i < 180; i++ )); do
    there snapshots --json >/dev/null 2>&1 && break
    sleep 10
  done
  there snapshots --json >/dev/null || die "still refused. Add the lines, then run install again"
  ok "accepted"
  systemctl enable --now "$UNIT.timer" >/dev/null 2>&1
  step "First copy (13 GB or so)"
  "$INSTALLED" run
}

case ${1:-} in
  install)      cmd_install ;;
  run)          shift; cmd_run "$@" ;;
  status)       cmd_status ;;
  restore-test) need_root; restore_test ;;
  *)            sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
