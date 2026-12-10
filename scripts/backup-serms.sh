#!/usr/bin/env bash
# SERMS backup routine: Full (Sunday SGT) + Differential (Mon-Sat).
#
# Where things live:
#   GitHub Actions (.github/workflows/backup-serms.yml) = schedule/clock, runs this script
#   Azure Blob (container "serms-backups")               = backup data (the vault)
#   This repo                                            = script only, NEVER dumps/secrets
#
# Differential = changes since the last FULL, as replayable SQL generated inside
# shared-mysql by mysqlbinlog --database=serms over every completed binlog since
# the full's starting binlog (recorded in manifest/latest-full.txt in Blob).
# Restore: latest full dump, then latest differential. See docs/SERMS_BACKUP.md.
#
# shortcut: differential ships as generated SQL text, not raw binlog files
# (binary through `az containerapp exec` is unreliable). Upgrade only if dumps grow large.
set -euo pipefail

RG="${RG:-rg-capstone}"
MYSQL_APP="${MYSQL_APP:-shared-mysql}"
export RG MYSQL_APP # exec_mysql's script(1) inner shell expands these
DB="${DB:-serms}"
CONTAINER="${CONTAINER:-serms-backups}"
STORAGE_ACCOUNT="${STORAGE_ACCOUNT:-}" # empty = resolve the capst* account in $RG
FULL_RETENTION_DAYS=35
DIFF_RETENTION_DAYS=10
WORKDIR=""

# Password comes from the container's own MYSQL_ROOT_PASSWORD env via sh -c
# wrapping (see exec_mysql) - never carried through local quoting layers.

# Sunday (SGT) -> full, Mon-Sat -> differential. %u: Mon=1 .. Sun=7
mode_for_epoch() {
  local dow
  dow=$(TZ=Asia/Singapore date -d "@$1" +%u)
  if [ "$dow" = "7" ]; then echo full; else echo differential; fi
}

# Binlog filenames >= $1 (zero-padded suffix: lexicographic order = chronological)
binlogs_since() {
  local since="$1"
  shift
  printf '%s\n' "$@" | awk -v s="$since" '$0 >= s'
}

self_test() {
  # 2026-12-12 18:00 UTC = Sun 2026-12-13 02:00 SGT; 2026-12-13 18:00 UTC = Mon SGT
  local sun mon got
  sun=$(date -u -d '2026-12-12 18:00:00 UTC' +%s)
  mon=$(date -u -d '2026-12-13 18:00:00 UTC' +%s)
  [ "$(mode_for_epoch "$sun")" = "full" ] || { echo "FAIL: Sunday SGT must be full"; exit 1; }
  [ "$(mode_for_epoch "$mon")" = "differential" ] || { echo "FAIL: Monday SGT must be differential"; exit 1; }
  got=$(binlogs_since mysql-bin.000002 mysql-bin.000001 mysql-bin.000002 mysql-bin.000003)
  [ "$got" = "$(printf 'mysql-bin.000002\nmysql-bin.000003')" ] || { echo "FAIL: binlogs_since -> $got"; exit 1; }
  echo "self-test ok: Sunday=full, Monday=differential, binlog filter ok"
}

exec_mysql() {
  # az containerapp exec runs no shell (verified live): wrap in sh -c so
  # $MYSQL_ROOT_PASSWORD expands from the container env remotely.
  # Retries: ACA exec intermittently returns ClusterExecFailure 500 (verified live).
  # script(1) allocates a pty: az exec crashes with termios 'Inappropriate ioctl'
  # when stdin is not a TTY (GitHub Actions). Falls back to plain az where absent.
  local out err attempt rc
  err=$(mktemp)
  export AZ_EXEC_CMD="$1"
  for attempt in 1 2 3; do
    rc=0
    if command -v script >/dev/null 2>&1; then
      out=$(script -qec 'az containerapp exec -n "$MYSQL_APP" -g "$RG" --command "sh -c \"$AZ_EXEC_CMD\""' /dev/null </dev/null 2>"$err") || rc=$?
    else
      out=$(az containerapp exec -n "$MYSQL_APP" -g "$RG" --command "sh -c \"$1\"" 2>"$err") || rc=$?
    fi
    if [ $rc -eq 0 ]; then
      case "$out" in
        *ClusterExecFailure*) ;;
        *) rm -f "$err"; printf '%s\n' "$out" | tr -d '\r'; return 0 ;;
      esac
    fi
    echo "az exec attempt $attempt failed, retrying..." >&2
    sleep 5
  done
  echo "--- last az exec stderr ---" >&2
  tail -20 "$err" >&2
  echo "--- last az exec stdout ---" >&2
  printf '%s\n' "$out" >&2
  rm -f "$err"
  return 1
}

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

MYSQL_TARBALL_URL="https://cdn.mysql.com/Downloads/MySQL-8.0/mysql-8.0.46-linux-glibc2.17-x86_64-minimal.tar.xz"

ensure_mysqlbinlog() {
  # mysql:8.0-ol image ships no mysqlbinlog (verified live). Fetch the minimal
  # tarball once per container (/tmp survives exec sessions, not restarts).
  local present
  present=$(exec_mysql 'if test -x /tmp/mysqltools/bin/mysqlbinlog; then echo PRESENT; fi' || true)
  case "$present" in
    *PRESENT*) return 0 ;;
  esac
  echo "mysqlbinlog missing in container - fetching minimal tarball..." >&2
  exec_mysql "mkdir -p /tmp/mysqltools && curl -sL -o /tmp/mysql-min.tar.xz $MYSQL_TARBALL_URL && tar -xJf /tmp/mysql-min.tar.xz -C /tmp/mysqltools --strip-components=1 '*/bin/mysqlbinlog' '*/lib/*.so*'" >/dev/null \
    || fail "could not fetch mysqlbinlog tarball in container"
}

# Local WSL runs call Windows az.cmd, which needs Windows paths for --file args.
az_file_path() {
  if command -v wslpath >/dev/null 2>&1; then wslpath -w "$1"; else printf '%s' "$1"; fi
}

upload() { # local_file blob_name
  az storage blob upload --account-name "$STORAGE_ACCOUNT" --account-key "$STORAGE_KEY" \
    --container-name "$CONTAINER" --name "$2" --file "$(az_file_path "$1")" --overwrite >/dev/null
}

resolve_storage() {
  if [ -z "$STORAGE_ACCOUNT" ]; then
    STORAGE_ACCOUNT=$(az storage account list -g "$RG" \
      --query "[?starts_with(name,'capst')].name | [0]" -o tsv | tr -d '\r')
  fi
  [ -n "$STORAGE_ACCOUNT" ] || fail "no capst* storage account in $RG - deploy infra/modules/stores.bicep first"
  STORAGE_KEY=$(az storage account keys list -n "$STORAGE_ACCOUNT" -g "$RG" \
    --query '[0].value' -o tsv | tr -d '\r')
  [ -n "$STORAGE_KEY" ] || fail "could not read key for storage account $STORAGE_ACCOUNT"
  if [ "${GITHUB_ACTIONS:-false}" = "true" ]; then echo "::add-mask::${STORAGE_KEY}"; fi
  az storage container show --name "$CONTAINER" --account-name "$STORAGE_ACCOUNT" \
    --account-key "$STORAGE_KEY" >/dev/null 2>&1 \
    || az storage container create --name "$CONTAINER" --account-name "$STORAGE_ACCOUNT" \
         --account-key "$STORAGE_KEY" >/dev/null
}

run_full() {
  local ts pos blob
  ts=$(date -u +%Y%m%d-%H%M%S)
  exec_mysql "mysql -uroot -p\$MYSQL_ROOT_PASSWORD -N -e 'FLUSH BINARY LOGS;'" >/dev/null
  pos=$(exec_mysql "mysql -uroot -p\$MYSQL_ROOT_PASSWORD -N -e 'SHOW MASTER STATUS;'" \
        | grep -vE '^(INFO:|WARNING:|mysql: \[Warning\]|mysqldump: \[Warning\])' | grep -oE 'mysql-bin\.[0-9]+' | head -n1 || true)
  [ -n "$pos" ] || fail "no binlog position - is binlog enabled? Redeploy stores.bicep (enableMysqlBinlog) first"
  exec_mysql "mysqldump -uroot -p\$MYSQL_ROOT_PASSWORD --single-transaction --routines --triggers --databases $DB" \
    | grep -vE '^(INFO:|WARNING:|mysql: \[Warning\]|mysqldump: \[Warning\])' > "$WORKDIR/full.sql" || fail "mysqldump failed (is $MYSQL_APP running?)"
  grep -q 'MySQL dump' "$WORKDIR/full.sql" || fail "dump looks wrong (no 'MySQL dump' header) - refusing to upload"
  gzip -9 "$WORKDIR/full.sql"
  blob="full/${DB}-full-${ts}.sql.gz"
  upload "$WORKDIR/full.sql.gz" "$blob"
  printf 'binlog_file=%s\nfull_blob=%s\ncreated_utc=%s\n' "$pos" "$blob" "$ts" > "$WORKDIR/latest-full.txt"
  upload "$WORKDIR/latest-full.txt" "manifest/latest-full.txt"
  echo "FULL $blob uploaded (differential replays binlogs from $pos)"
}

run_differential() {
  local ts since full_blob blob all completed cand
  ts=$(date -u +%Y%m%d-%H%M%S)
  az storage blob download --account-name "$STORAGE_ACCOUNT" --account-key "$STORAGE_KEY" \
    --container-name "$CONTAINER" --name "manifest/latest-full.txt" \
    --file "$(az_file_path "$WORKDIR/latest-full.txt")" --overwrite >/dev/null 2>&1 \
    || fail "no manifest/latest-full.txt in Blob - run a Full backup first (mode=full)"
  since=$(grep '^binlog_file=' "$WORKDIR/latest-full.txt" | cut -d= -f2)
  full_blob=$(grep '^full_blob=' "$WORKDIR/latest-full.txt" | cut -d= -f2)
  [ -n "$since" ] || fail "manifest has no binlog_file - re-run a Full backup"

  exec_mysql "mysql -uroot -p\$MYSQL_ROOT_PASSWORD -N -e 'FLUSH BINARY LOGS;'" >/dev/null
  all=$(exec_mysql "mysql -uroot -p\$MYSQL_ROOT_PASSWORD -N -e 'SHOW BINARY LOGS;'" \
        | grep -vE '^(INFO:|WARNING:|mysql: \[Warning\]|mysqldump: \[Warning\])' | grep -oE 'mysql-bin\.[0-9]+' || true)
  completed=$(printf '%s\n' "$all" | sed '$d') # last line is the new empty active binlog
  cand=$(binlogs_since "$since" $completed || true)

  if [ -z "$cand" ]; then
    printf -- '-- SERMS differential %s: no serms changes since full %s\n' "$ts" "$full_blob" > "$WORKDIR/diff.sql"
  else
    ensure_mysqlbinlog
    cand_paths=$(printf '%s\n' $cand | sed 's|^|/var/lib/mysql/|' | tr '\n' ' ' | sed 's/ *$//')
    # shellcheck disable=SC2086 # $cand_paths is a deliberate word list of binlog paths
    exec_mysql "LD_LIBRARY_PATH=/tmp/mysqltools/lib /tmp/mysqltools/bin/mysqlbinlog --database=$DB $cand_paths" \
      | grep -vE '^(INFO:|WARNING:|mysql: \[Warning\]|mysqldump: \[Warning\])' > "$WORKDIR/diff.sql" || fail "mysqlbinlog failed for: $cand"
    grep -qE 'BINLOG|^# at ' "$WORKDIR/diff.sql" || fail "differential looks wrong - refusing to upload"
  fi
  gzip -9 "$WORKDIR/diff.sql"
  blob="differential/${DB}-diff-${ts}.sql.gz"
  upload "$WORKDIR/diff.sql.gz" "$blob"
  printf 'full_blob=%s\ndifferential_blob=%s\nsince_binlog=%s\ncreated_utc=%s\n' \
    "$full_blob" "$blob" "$since" "$ts" > "$WORKDIR/latest-differential.txt"
  upload "$WORKDIR/latest-differential.txt" "manifest/latest-differential.txt"
  echo "DIFFERENTIAL $blob uploaded (since full $full_blob, from $since)"
}

prune_prefix() { # prefix days
  local cutoff names name
  cutoff=$(date -u -d "-$2 days" +%Y-%m-%dT%H:%M:%S.0000000Z)
  names=$(az storage blob list --account-name "$STORAGE_ACCOUNT" --account-key "$STORAGE_KEY" \
    --container-name "$CONTAINER" --prefix "$1" \
    --query "[?properties.lastModified<'$cutoff'].name" -o tsv || true)
  for name in $names; do
    echo "prune (> $2d): $name"
    az storage blob delete --account-name "$STORAGE_ACCOUNT" --account-key "$STORAGE_KEY" \
      --container-name "$CONTAINER" --name "$name" >/dev/null
  done
}

main() {
  local mode="${1:-auto}"
  if [ "$mode" = "--self-test" ]; then self_test; return; fi
  case "$mode" in
    auto|full|differential) ;;
    *) fail "usage: backup-serms.sh [auto|full|differential]" ;;
  esac
  [ "$mode" = "auto" ] && mode=$(mode_for_epoch "$(date +%s)")
  WORKDIR=$(mktemp -d)
  trap 'rm -rf "$WORKDIR"' EXIT
  resolve_storage
  echo "SERMS backup: mode=$mode db=$DB storage=$STORAGE_ACCOUNT/$CONTAINER"
  if [ "$mode" = "full" ]; then run_full; else run_differential; fi
  prune_prefix "full/" "$FULL_RETENTION_DAYS"
  prune_prefix "differential/" "$DIFF_RETENTION_DAYS"
  echo "SERMS backup done ($mode)"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
