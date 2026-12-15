#!/bin/bash
usage() {
  cat <<'EOF'
System backups: encrypted archives of the whole base directory (all instances, and this checkout) in
BACKUP_DIR, one per day ("YYYYMMDD.tar.gz.gpg"), encrypted with BACKUP_PASSPHRASE (both from setup.env).

Usage:
  ./backup.sh [create] [--keep <n>] [--keep-weekly <n>] [--keep-monthly <n>]
      create today's backup and delete the old ones that aren't kept (for cron). Kept are:
        - the newest <n> backups (--keep, default 30, i.e. the last 30 days of daily backups)
        - the latest backup of each of the last <n> weeks that have one (--keep-weekly, default 6)
        - the latest backup of each of the last <n> months that have one (--keep-monthly, default 6)
      A backup can count for several of these. 0 turns off weekly / monthly backups.
  ./backup.sh list                       list the available backups
  ./backup.sh restore [<date> [<instance>]]
      unpack the backup of <date> (YYYYMMDD) next to the instances, and if an instance is given (or chosen
      when asked), replace that instance's CouchDB data with the backed-up one and restart it. Only the
      CouchDB data is restored, not its .env or config. The replaced data is kept next to it.

Low disk space: before creating a backup, it checks that BACKUP_DIR's disk has room for it (twice the
size of the latest backup, as the archive and its encrypted copy exist side by side for a moment, plus a
reserve of 5% of the disk, which may also hold the live databases). If not, it deletes backups one at a
time until there is room, always the one that is least missed: the one whose removal leaves the smallest gap
between its neighbours, relative to how old it is. So recent days stay dense and older ones get spread out
(a missing day a month ago matters less than a missing week half a year ago). The newest and the oldest
backup are never deleted; if even that is not enough, it creates no backup and exits with an error.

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

# Whether BACKUP_DIR's disk has room for another backup: free space (KiB) >= twice the size of the latest
# backup (the unencrypted archive and the encrypted one exist side by side while encrypting), +10% for growth,
# plus a reserve of 5% of the disk (which can be the one the live CouchDB data is on).
# Without an earlier backup there is nothing to estimate from, so it's taken as enough.
hasSpaceForBackup() {
  local latest="$1" latestKb availKb totalKb neededKb
  [ -n "$latest" ] && [ -f "$latest" ] || return 0
  latestKb=$(du -k -- "$latest" | cut -f1)
  read -r totalKb availKb < <(df -Pk -- "$backupRoot" | awk 'NR==2 {print $2, $4}')
  [[ "$availKb" =~ ^[0-9]+$ ]] || return 0 # can't tell, let tar / gpg fail if it really is full
  neededKb=$(( latestKb * 2 * 11 / 10 + totalKb / 20 ))
  if [ "$availKb" -lt "$neededKb" ]; then
    echo "Not enough free space in $backupRoot: $((availKb / 1024)) MiB free, about $((neededKb / 1024)) MiB needed."
    return 1
  fi
}

# Prints the backup to delete first when space is short (nothing if there are fewer than 3): of all but the
# newest and the oldest, the one with the smallest (gap its removal would leave) / (its age), both in days.
# Deleting by that ratio thins the backups towards a spacing that grows with age (roughly logarithmic):
# with daily backups, the oldest dailies go first, then every other one of them, and so on, while the
# long-range checkpoints (monthlies, the oldest) stay as long as possible. Ties: the older one goes.
backupToThinOut() {
  local backups days i today f bestI="" bestGap=0 bestAge=1 gap age
  mapfile -t backups < <(existingBackups)
  [ "${#backups[@]}" -ge 3 ] || return 0
  today=$(( $(date +%s) / 86400 ))
  days=()
  for f in "${backups[@]}"; do
    # not a valid date: treat it as today, so it is never the one picked (age 0 -> skipped below)
    days+=("$(( $(date -d "$(basename "$f" .tar.gz.gpg)" +%s 2>/dev/null || date +%s) / 86400 ))")
  done
  for ((i = 1; i < ${#backups[@]} - 1; i++)); do
    gap=$(( days[i + 1] - days[i - 1] ))
    age=$(( today - days[i] ))
    [ "$age" -gt 0 ] || continue
    # gap / age < bestGap / bestAge, without floating point; "<" keeps the older one on a tie
    if [ -z "$bestI" ] || [ $(( gap * bestAge )) -lt $(( bestGap * age )) ]; then
      bestI=$i bestGap=$gap bestAge=$age
    fi
  done
  [ -z "$bestI" ] || echo "${backups[$bestI]}"
}

# Makes room for a new backup by deleting the least useful backup (see backupToThinOut), one at a time.
# Never deletes the newest or the oldest one. Fails if there still isn't enough room.
makeSpaceForBackup() {
  local backups latest victim
  while true; do
    mapfile -t backups < <(existingBackups)
    latest=""
    [ "${#backups[@]}" -eq 0 ] || latest="${backups[${#backups[@]} - 1]}"
    hasSpaceForBackup "$latest" && return 0
    victim=$(backupToThinOut)
    if [ -z "$victim" ]; then
      echo "ERROR: still not enough space with only ${#backups[@]} backup(s) left. No backup created; free up space in $backupRoot."
      return 1
    fi
    echo "  Removing backup $(basename "$victim") to make room ..."
    rm -f -- "$victim"
  done
}

# Prints the backups (paths) to delete: all but the newest $1, the latest of each of the last $2 weeks
# (ISO weeks) and the latest of each of the last $3 months, by the date in the file name.
# Like restic's --keep-daily/--keep-weekly/--keep-monthly: the latest backup of a period represents it, so in
# the running week / month that one changes daily, but once the period is over it stays the same.
backupsToDelete() {
  local keepDaily="$1" keepWeekly="$2" keepMonthly="$3"
  local backups i f day week month dailyCount=0 lastWeek="" lastMonth="" weeks=0 months=0
  mapfile -t backups < <(existingBackups)
  local -A keepSet=()
  for ((i = ${#backups[@]} - 1; i >= 0; i--)); do # newest first
    f="${backups[$i]}"
    day=$(basename "$f" .tar.gz.gpg)
    # not a valid date (e.g. 20261399): not made by this script, leave it alone
    if ! week=$(date -d "$day" +%G-%V 2>/dev/null) || ! month=$(date -d "$day" +%Y-%m 2>/dev/null); then
      keepSet[$f]=1
      continue
    fi
    if [ "$dailyCount" -lt "$keepDaily" ]; then
      keepSet[$f]=1
      dailyCount=$((dailyCount + 1))
    fi
    if [ "$week" != "$lastWeek" ]; then
      lastWeek="$week"
      if [ "$weeks" -lt "$keepWeekly" ]; then keepSet[$f]=1; weeks=$((weeks + 1)); fi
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
  local keep=30 keepWeekly=6 keepMonthly=6
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --keep) keep="${2:-}"; [[ "$keep" =~ ^[1-9][0-9]*$ ]] || usage; shift 2 ;;
      --keep-weekly) keepWeekly="${2:-}"; [[ "$keepWeekly" =~ ^[0-9]+$ ]] || usage; shift 2 ;;
      --keep-monthly) keepMonthly="${2:-}"; [[ "$keepMonthly" =~ ^[0-9]+$ ]] || usage; shift 2 ;;
      *) usage ;;
    esac
  done

  mkdir -p "$backupRoot" || exit 1
  makeSpaceForBackup || exit 1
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
  mapfile -t old < <(backupsToDelete "$keep" "$keepWeekly" "$keepMonthly")
  if [ "${#old[@]}" -gt 0 ]; then
    echo "Removing ${#old[@]} old backup(s) ..."
    rm -f -- "${old[@]}"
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
