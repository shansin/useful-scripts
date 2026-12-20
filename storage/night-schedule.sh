#!/usr/bin/env bash
# night-schedule.sh — puts this machine's system timers inside the 02:00-05:00 maintenance window.
#
#   sudo bash night-schedule.sh          # apply (safe to re-run)
#   sudo bash night-schedule.sh undo     # back to each timer's own time
#   bash night-schedule.sh show          # print what it would set; changes nothing
#
# Cleanup and updates run 02:40-03:20, backups 03:30-05:00. Between 02:00 and 02:40 the scheduled
# model jobs have the machines to themselves. The whole night, across machines:
#   02:00 wiki filing (sb)           03:30 T3 -> len (bigrig), Home Assistant -> sb
#   02:40 Mon: SSD trim              03:35 setup record (sb)
#   02:45 package lists, snaps       03:40 numzing -> len (bigrig), Déjà Dup (sb)
#   03:00 updates: len, then         03:50 len pulls sb's backup
#         smallrig, bigrig, sb,      04:10 bigrig system backup, then its copy to len
#         5 minutes apart            04:30 smallrig system backup
#   03:20 cleanup; Sun: Docker       05:00 the apps' canaries; nothing may still be running
#
# Uses drop-ins (<timer>.d/night-schedule.conf) and never edits a unit: T3's and NumZing's
# setup_node.sh compare docker-prune.timer with their own copy and would rewrite an edited one.
set -euo pipefail

ALL=("fstrim|Mon *-*-* 02:40" "apt-daily|*-*-* 02:45")
case ${NIGHT_HOST:-$(hostname)} in
  len-linux)      TIMERS=("${ALL[@]}" "apt-daily-upgrade|*-*-* 03:00" "docker-prune|Sun *-*-* 03:20" "pull-backup|*-*-* 03:50") ;;
  smallrig-linux) TIMERS=("${ALL[@]}" "apt-daily-upgrade|*-*-* 03:05" "docker-prune|Sun *-*-* 03:20" "system-backup|*-*-* 04:30") ;;
  bigrig-linux)   TIMERS=("${ALL[@]}" "apt-daily-upgrade|*-*-* 03:10" "docker-prune|Sun *-*-* 03:20" "system-backup|*-*-* 04:10") ;;
  sb-linux)       TIMERS=("${ALL[@]}" "apt-daily-upgrade|*-*-* 03:15") ;;
  *) echo "no night schedule for $(hostname)" >&2; exit 1 ;;
esac
SNAP_WINDOW=02:45-03:15

conf() { printf '# Written by night-schedule.sh\n[Timer]\nOnCalendar=\nOnCalendar=%s\nRandomizedDelaySec=0\n' "$1"; }

mode=${1:-apply}
if [[ $mode == show ]]; then
  for t in "${TIMERS[@]}"; do echo "== ${t%%|*}.timer"; conf "${t#*|}"; done
  echo "== snaps: $SNAP_WINDOW"; exit 0
fi
[[ $mode == apply || $mode == undo ]] || { echo "usage: $0 [apply|undo|show]" >&2; exit 1; }
[[ $EUID -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }

names=()
for t in "${TIMERS[@]}"; do
  n=${t%%|*}.timer
  if systemctl cat "$n" >/dev/null 2>&1; then names+=("$n"); else echo "⚠️  $n is not on this machine, skipped"; fi
done
# These timers catch up on a run they think they missed, and a new time earlier than the last run's
# day looks missed. So they are stopped and their last-run stamps set to now before systemd reads the
# new times: with a timer still running, the reload itself starts the job.
trap 'systemctl start "${names[@]}"' EXIT   # never leave them stopped if a step below fails
systemctl stop "${names[@]}"
for t in "${TIMERS[@]}"; do
  n=${t%%|*}.timer
  [[ " ${names[*]} " == *" $n "* ]] || continue
  if [[ -e /var/lib/systemd/timers/stamp-$n ]]; then touch "/var/lib/systemd/timers/stamp-$n"; fi
  d=/etc/systemd/system/$n.d
  if [[ $mode == apply ]]; then install -d "$d"; conf "${t#*|}" > "$d/night-schedule.conf"
  else rm -f "$d/night-schedule.conf"; rmdir --ignore-fail-on-non-empty "$d" 2>/dev/null || true; fi
done
systemctl daemon-reload
systemctl start "${names[@]}"
trap - EXIT
if command -v snap >/dev/null; then
  if [[ $mode == apply ]]; then snap set system refresh.timer="$SNAP_WINDOW"; else snap unset system refresh.timer; fi
fi
systemctl list-timers --no-pager "${names[@]}"
