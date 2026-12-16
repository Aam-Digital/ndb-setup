#!/bin/bash
usage() {
  cat <<'EOF'
System backups: encrypted archives of the whole base directory (all instances, and this checkout) in
BACKUP_DIR, one per day ("YYYYMMDD.tar.gz.gpg"), encrypted with BACKUP_PASSPHRASE (both from setup.env).

Usage:
  ./backup.sh [create] [--keep <days>] [--keep-monthly <n>]
      create today's backup and delete the old ones that aren't kept (for cron). Kept are:
        - every backup of the last <days> days: the promised rolling retention, which is never cut short
          (--keep, else BACKUP_RETENTION_DAYS from setup.env, default 30)
        - the latest backup of each of the last <n> months that have one (--keep-monthly, default 6)
      A backup can count for both. --keep-monthly 0 keeps only the retention period.
  ./backup.sh list                       list the available backups
  ./backup.sh restore [<date> [<instance>]]
      unpack the backup of <date> (YYYYMMDD) next to the instances, and if an instance is given (or chosen
      when asked), replace that instance's CouchDB data with the backed-up one and restart it. Only the
      CouchDB data is restored, not its .env or config. The replaced data is kept next to it.

Low disk space: before creating a backup, it checks that BACKUP_DIR's disk has room for it (twice the
size of the latest backup, as the archive and its encrypted copy exist side by side for a moment, plus a
reserve of 5% of the disk, which may also hold the live databases). If not, it deletes the extra monthly
backups (older than the retention period) one at a time until there is room, always the one that is
least missed: the one whose removal leaves the smallest gap between its neighbours, relative to how old it
is, so the remaining ones stay spread out (the oldest goes last). Backups within the retention period are
never deleted for space: if there still is no room, it creates no backup and exits with an error, and the
disk has to be enlarged or cleaned up by hand.

Monitoring: with SENTRY_DSN_BACKUP configured (setup.env / environment, or Bitwarden when BWS_ACCESS_TOKEN is
set), "create" reports each run to the Sentry cron monitor "server-backup" (created on the first run): one
monitor shared by all servers, each server in its own monitor environment (BACKUP_MONITOR_ENVIRONMENT from
setup.env, default: the hostname). Sentry alerts when a run fails, runs longer than 10 hours, or doesn't
happen within a day (+3 hours). Without SENTRY_DSN_BACKUP, backups are created without monitoring.
Taking a server out of service: delete its environment in the monitor, or it is reported as missed.

Doesn't accept --skip-restart: a restore has to stop and start the instance.
EOF
  exit "${1:-1}"
}

source "$(dirname "${BASH_SOURCE[0]}")/lib/init.sh"

# backup.sh deliberately has no --skip-restart (lib/skip-restart.sh): restoring is a stop / replace the
# data / start cycle, so skipping the restart would just leave the instance down. Reject the flag instead
# of letting it be read as a date or an instance name.
for arg in "$@"; do
  case "$arg" in
    --skip-restart)
      echo "ERROR: backup.sh does not support --skip-restart: a restore has to stop and start the instance."
      exit 1
      ;;
  esac
done

backupRoot="${BACKUP_DIR:-}"
passphrase="${BACKUP_PASSPHRASE:-}"
if [ -z "$backupRoot" ] || [ -z "$passphrase" ]; then
  echo "ERROR: BACKUP_DIR and BACKUP_PASSPHRASE must be set in setup.env."
  exit 1
fi

##############################
# monitoring (Sentry Crons)
##############################

# Check-ins go to Sentry's HTTP cron API, built from the DSN (https://<key>@<host>/<projectId>), so the
# servers need nothing but curl. The monitor config is sent with the first check-in of a run, which creates
# or updates the monitor (upsert). An interval (not the crontab) schedule, because the script doesn't know
# the time cron runs it at. A failure to reach Sentry only warns: it must never fail the backup itself.
monitorUrl=""
monitorCheckInId=""
monitorEnvironment=""

startMonitorCheckIn() {
  local dsn key host projectId
  dsn=$(getConfig SENTRY_DSN_BACKUP) || {
    echo "note: SENTRY_DSN_BACKUP is not configured, this backup is not monitored."
    return 0
  }
  if [[ ! "$dsn" =~ ^(https?)://([^@/]+)@([^/]+)/([0-9]+)/?$ ]]; then
    echo "WARNING: SENTRY_DSN_BACKUP is no valid Sentry DSN, this backup is not monitored."
    return 0
  fi
  key="${BASH_REMATCH[2]}" host="${BASH_REMATCH[3]}" projectId="${BASH_REMATCH[4]}"
  monitorUrl="${BASH_REMATCH[1]}://$host/api/$projectId/cron/server-backup/$key/"
  monitorEnvironment="${BACKUP_MONITOR_ENVIRONMENT:-$(hostname)}"
  monitorCheckInId=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen 2>/dev/null)
  sendMonitorCheckIn in_progress '"monitor_config": {"schedule": {"type": "interval", "value": 1, "unit": "day"},
    "checkin_margin": 180, "max_runtime": 600, "failure_issue_threshold": 1, "recovery_threshold": 1},'
}

# sendMonitorCheckIn <status> [<extra JSON fields, ending with a comma>]
sendMonitorCheckIn() {
  local status="$1" extra="${2:-}"
  [ -n "$monitorUrl" ] || return 0
  local body
  body="{$extra \"status\": \"$status\", \"environment\": $(jq -Rn --arg e "$monitorEnvironment" '$e')"
  [ -z "$monitorCheckInId" ] || body="$body, \"check_in_id\": \"$monitorCheckInId\""
  body="$body}"
  if ! curl -fsS --max-time 20 --retry 3 -o /dev/null -X POST "$monitorUrl" \
    --header 'Content-Type: application/json' --data-raw "$body"; then
    echo "WARNING: reporting the backup status '$status' to Sentry failed."
  fi
}

# EXIT trap of "create": reports how the run ended, by its exit code, whichever way it exits.
finishMonitorCheckIn() {
  local rc="$1"
  if [ "$rc" -eq 0 ]; then sendMonitorCheckIn ok; else sendMonitorCheckIn error; fi
}

##############################
# create
##############################

# The existing backups, oldest first (the names are dates, so the glob's order is the chronological one).
# Only files named like the ones this script creates: others (e.g. a copy saved by hand) are never deleted.
existingBackups() {
  local f
  for f in "$backupRoot"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9].tar.gz.gpg; do
    [ -f "$f" ] && echo "$f"
  done
}

# hasSpaceForBackup <size of the latest backup in KiB>
# Whether BACKUP_DIR's disk has room for another backup: free space (KiB) >= twice the size of the latest
# backup (the unencrypted archive and the encrypted one exist side by side while encrypting), +10% for growth,
# plus a reserve of 5% of the disk (which can be the one the live CouchDB data is on).
# Without an earlier backup (empty size) there is nothing to estimate from, so it's taken as enough.
hasSpaceForBackup() {
  local latestKb="$1" availKb totalKb neededKb
  [ -n "$latestKb" ] || return 0
  read -r totalKb availKb < <(df -Pk -- "$backupRoot" | awk 'NR==2 {print $2, $4}')
  [[ "$availKb" =~ ^[0-9]+$ ]] || return 0 # can't tell, let tar / gpg fail if it really is full
  neededKb=$(( latestKb * 2 * 11 / 10 + totalKb / 20 ))
  if [ "$availKb" -lt "$neededKb" ]; then
    echo "Not enough free space in $backupRoot: $((availKb / 1024)) MiB free, about $((neededKb / 1024)) MiB needed."
    return 1
  fi
}

# Calendar day number of a backup file's date (from its name), or of a YYYYMMDD date; fails if it is no
# valid date. Both are read as UTC midnight, so differences are whole calendar days in any time zone.
backupDay() {
  local s
  s=$(date -u -d "$(basename "$1" .tar.gz.gpg)" +%s 2>/dev/null) && echo $(( s / 86400 ))
}

# Calendar day number of today (the local date), comparable to backupDay.
todayDay() {
  backupDay "$(date +%Y%m%d)"
}

# Prints the backup to delete first when space is short, out of those older than the retention period of
# $1 days (nothing if there are none): the one with the smallest (gap its removal would leave) / (its age),
# both in days. Deleting by that ratio keeps the remaining long-range checkpoints spread out, with a spacing
# that grows with age (roughly logarithmic). The oldest backup has no older neighbour, so it is only picked
# once it is the last one left. Ties: the older one goes.
backupToThinOut() {
  local retentionDays="$1"
  local backups days i today f d bestI="" bestGap=0 bestAge=1 gap age
  mapfile -t backups < <(existingBackups)
  today=$(todayDay)
  days=()
  for f in "${backups[@]}"; do
    # not a valid date (not made by this script): treat it as today, so it is never picked
    d=$(backupDay "$f") || d="$today"
    days+=("${d:-$today}")
  done
  local oldestExtra=""
  for ((i = 0; i < ${#backups[@]}; i++)); do
    age=$(( today - days[i] ))
    [ "$age" -gt "$retentionDays" ] || continue # within the promised retention: never deleted for space
    [ -n "$oldestExtra" ] || oldestExtra=$i
    [ "$i" -gt 0 ] && [ "$i" -lt $(( ${#backups[@]} - 1 )) ] || continue
    gap=$(( days[i + 1] - days[i - 1] ))
    # gap / age < bestGap / bestAge, without floating point; "<" keeps the older one on a tie
    if [ -z "$bestI" ] || [ $(( gap * bestAge )) -lt $(( bestGap * age )) ]; then
      bestI=$i bestGap=$gap bestAge=$age
    fi
  done
  [ -n "$bestI" ] || bestI="$oldestExtra"
  [ -z "$bestI" ] || echo "${backups[$bestI]}"
}

# Makes room for a new backup by deleting the least useful backup older than the retention period of $1
# days (see backupToThinOut), one at a time. Fails if there still isn't enough room.
makeSpaceForBackup() {
  local retentionDays="$1" backups latestKb="" victim
  # the size estimate is taken before thinning: it must not change (or vanish) as backups get deleted
  mapfile -t backups < <(existingBackups)
  [ "${#backups[@]}" -eq 0 ] || latestKb=$(du -k -- "${backups[${#backups[@]} - 1]}" | cut -f1)
  while true; do
    mapfile -t backups < <(existingBackups)
    hasSpaceForBackup "$latestKb" && return 0
    victim=$(backupToThinOut "$retentionDays")
    if [ -z "$victim" ]; then
      echo "ERROR: not enough space for today's backup, and no backup left that may be deleted for it"
      echo "  (${#backups[@]} left, all within the retention period of $retentionDays days). No backup created!"
      echo "  Enlarge the disk or free up space for $backupRoot."
      return 1
    fi
    echo "  Removing backup $(basename "$victim") to make room ..."
    if ! rm -f -- "$victim"; then
      echo "ERROR: removing $victim failed. No backup created!"
      return 1
    fi
  done
}

# Prints the backups (paths) to delete: all but those of the last $1 days (the retention period; of age
# <= $1, so today's and $1 full days before it) and the latest of each of the last $2 months, by the date in
# the file name. Like restic's --keep-monthly: the latest backup of a month represents it, so in the running
# month that one changes daily, but once the month is over it stays the same.
backupsToDelete() {
  local retentionDays="$1" keepMonthly="$2"
  local backups i f day month lastMonth="" months=0 today
  mapfile -t backups < <(existingBackups)
  today=$(todayDay)
  local -A keepSet=()
  for ((i = ${#backups[@]} - 1; i >= 0; i--)); do # newest first
    f="${backups[$i]}"
    day=$(basename "$f" .tar.gz.gpg)
    # not a valid date (e.g. 20261399): not made by this script, leave it alone
    if ! month=$(date -d "$day" +%Y-%m 2>/dev/null); then
      keepSet[$f]=1
      continue
    fi
    if [ $(( today - $(backupDay "$f") )) -le "$retentionDays" ]; then
      keepSet[$f]=1
    fi
    if [ "$month" != "$lastMonth" ]; then
      lastMonth="$month"
      if [ "$months" -lt "$keepMonthly" ]; then keepSet[$f]=1; months=$((months + 1)); fi
    fi
  done
  for f in "${backups[@]}"; do
    [ -n "${keepSet[$f]:-}" ] || echo "$f"
  done
}

createBackup() {
  local keep="${BACKUP_RETENTION_DAYS:-30}" keepMonthly=6
  # at most 5 digits: anything larger is no sensible number of days / months, and would break the comparisons
  if [[ ! "$keep" =~ ^[0-9]{1,5}$ ]] || [ "$keep" -eq 0 ]; then
    echo "ERROR: BACKUP_RETENTION_DAYS in setup.env must be a number of days, not '$keep'."
    exit 1
  fi
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --keep) keep="${2:-}"; [[ "$keep" =~ ^[0-9]{1,5}$ ]] && [ "$keep" -gt 0 ] || usage; shift 2 ;;
      --keep-monthly) keepMonthly="${2:-}"; [[ "$keepMonthly" =~ ^[0-9]{1,5}$ ]] || usage; shift 2 ;;
      *) usage ;;
    esac
  done

  startMonitorCheckIn
  trap 'finishMonitorCheckIn $?' EXIT

  mkdir -p "$backupRoot" || exit 1
  makeSpaceForBackup "$keep" || exit 1
  local target
  target="$backupRoot/$(date +%Y%m%d)"
  echo "Creating backup $target.tar.gz.gpg ($(date '+%Y-%m-%d %H:%M:%S')) ..."

  # tar exits with 1 if files changed while being read (live databases), which still is a usable archive.
  # Backups unpacked by "restore" are left out, so they don't pile up in later backups.
  tar zcf "$target.tar.gz" --exclude="$baseDirectory/_backup_*" "$baseDirectory"
  if [ "$?" -gt 1 ]; then
    echo "ERROR: creating the archive failed."
    rm -f "$target.tar.gz"
    exit 1
  fi
  # Never leave the unencrypted archive behind. Encrypt to a temporary file first, so a failed run neither
  # leaves a broken archive nor replaces a good one of the same day.
  # The passphrase goes through a file descriptor, so it never shows in the process list.
  if ! gpg -c --batch --yes --pinentry-mode loopback --passphrase-fd 3 \
    --output "$target.tar.gz.gpg.tmp" "$target.tar.gz" 3<<<"$passphrase" \
    || ! mv -f "$target.tar.gz.gpg.tmp" "$target.tar.gz.gpg"; then
    echo "ERROR: encrypting the archive failed."
    rm -f "$target.tar.gz" "$target.tar.gz.gpg.tmp"
    exit 1
  fi
  rm -f "$target.tar.gz"
  chown root:root "$target.tar.gz.gpg" 2>/dev/null

  local old
  mapfile -t old < <(backupsToDelete "$keep" "$keepMonthly")
  if [ "${#old[@]}" -gt 0 ]; then
    echo "Removing ${#old[@]} old backup(s) ..."
    if ! rm -f -- "${old[@]}"; then
      # today's backup is fine and stays; the next run retries the cleanup
      echo "ERROR: Backup created, but removing old backups failed."
      exit 1
    fi
  fi
  echo "Backup created."
}

##############################
# list
##############################

listBackups() {
  local f found=false
  for f in "$backupRoot"/*.tar.gz.gpg; do
    [ -f "$f" ] || continue
    found=true
    printf '%s\t%s\n' "$(basename "$f" .tar.gz.gpg)" "$(du -h "$f" | cut -f1)"
  done
  [ "$found" = true ] || echo "No backups in $backupRoot."
}

##############################
# restore
##############################

restoreBackup() {
  local date="${1:-}" instanceArg="${2:-}"
  if [ -z "$date" ]; then
    echo "The backup of which day do you want to import? (Format YYYYMMDD e.g. 20220101)"
    read -r date
  fi
  local archive="$backupRoot/$date.tar.gz.gpg"
  if [[ ! "$date" =~ ^[0-9]{8}$ ]] || [ ! -f "$archive" ]; then
    echo "ERROR: no backup $archive. Available: $(listBackups | cut -f1 | tr '\n' ' ')"
    exit 1
  fi

  local unpackDir="$baseDirectory/_backup_$date"
  local decrypted="$backupRoot/.restore-$date.tar.gz"
  echo "decrypting backup ..."
  if ! echo "$passphrase" | gpg --batch --yes --pinentry-mode loopback --passphrase-fd 0 -o "$decrypted" -d "$archive"; then
    echo "ERROR: decrypting $archive failed."
    rm -f "$decrypted"
    exit 1
  fi
  echo "unpacking backup to $unpackDir ..."
  # into an empty directory, so no files of an earlier unpacking of that date can end up being restored
  rm -rf "$unpackDir"
  mkdir -p "$unpackDir"
  tar -xzf "$decrypted" --directory "$unpackDir"
  local rc=$?
  rm -f "$decrypted"
  if [ "$rc" -ne 0 ]; then
    echo "ERROR: unpacking the backup failed."
    exit 1
  fi

  if [ -z "$instanceArg" ]; then
    read -r -p "Do you want to restore a specific system? [y/n] " choice
    if [[ "$choice" != "y" && "$choice" != "Y" ]]; then
      echo "Archive unpacked to $unpackDir. Stopping here."
      exit 0
    fi
  fi
  requireInstance "$instanceArg"
  local folder
  folder=$(basename "$path")

  # tar strips the leading "/" of the archived $baseDirectory, so the unpacked tree is rooted at
  # $baseDirectory without its leading slash (not necessarily "var/docker")
  local backedUpData="$unpackDir/${baseDirectory#/}/$folder/couchdb"
  if [ ! -d "$backedUpData" ]; then
    echo "ERROR: the backup of $date has no CouchDB data for '$folder' ($backedUpData). Nothing changed."
    exit 1
  fi

  local timestamp replacedData
  timestamp=$(date +%Y%m%d%H%M%S)
  replacedData="couchdb.before-restore-$timestamp"
  cd "$path" || exit 1
  # CouchDB must be stopped before its data is moved
  if ! docker compose down; then
    echo "ERROR: stopping $folder failed. Nothing changed."
    exit 1
  fi
  if ! mv couchdb "$replacedData"; then
    echo "ERROR: moving the current CouchDB data aside failed. Nothing changed, restarting $folder."
    docker compose up -d
    exit 1
  fi
  if ! { mv "$backedUpData" ./couchdb && docker compose up -d; }; then
    echo "ERROR: installing the backed-up data or restarting $folder failed. Putting the previous data back ..."
    docker compose down
    [ ! -e couchdb ] || mv couchdb "couchdb.failed-restore-$timestamp"
    if ! mv "$replacedData" couchdb; then
      echo "  ERROR: rolling back failed, too. The previous data is in $path/$replacedData."
    elif ! docker compose up -d; then
      echo "  ERROR: the previous data is back in place, but restarting $folder failed."
    else
      echo "  The previous data is back in place and $folder restarted."
    fi
    exit 1
  fi
  echo "Backup of $date restored for $folder, and the instance restarted."
  echo "  The replaced CouchDB data is in $path/$replacedData - delete it once the restore is verified."
  echo "  The unpacked backup is in $unpackDir - delete it when done."
}

##############################
# main
##############################

case "${1:-create}" in
  create) shift || true; createBackup "$@" ;;
  --keep*) createBackup "$@" ;;
  list) listBackups ;;
  restore) shift; restoreBackup "$@" ;;
  *) usage ;;
esac
