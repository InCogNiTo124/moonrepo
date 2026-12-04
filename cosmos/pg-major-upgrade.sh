#!/usr/bin/env bash
# PostgreSQL major-version dump/restore upgrade (see cosmos/RUNBOOK.md).
#
# Run on the server (or pipe over SSH: `ssh root@<host> bash -s -- ... < cosmos/pg-major-upgrade.sh`):
#   --dump [dump_path]                          On OLD server before deploy (default: /data/pg_dumpall.sql)
#   --yes-upgrade-from <old_major> [dump_path]  On NEW server after tripwire halt
set -euo pipefail

DEFAULT_DUMP="/data/pg_dumpall.sql"

usage() {
  echo "usage: $0 --dump [dump_path]" >&2
  echo "       $0 --yes-upgrade-from <old_major> [dump_path]" >&2
  exit 64
}

detect_installed_major() {
  local dirs=()
  for d in /etc/postgresql/[0-9]*/main; do
    [ -f "${d}/postgresql.conf" ] || continue
    dirs+=("$(basename "$(dirname "${d}")")")
  done
  if [ "${#dirs[@]}" -ne 1 ]; then
    echo "FATAL: expected exactly one installed /etc/postgresql/<major>/main, found: ${dirs[*]:-none}" >&2
    exit 1
  fi
  echo "${dirs[0]}"
}

PG_MAJOR="$(detect_installed_major)"
DATADIR="/data/postgres/${PG_MAJOR}/main"
BINDIR="/usr/lib/postgresql/${PG_MAJOR}/bin"

case "${1:-}" in
  --dump)
    DUMP_FILE="${2:-${DEFAULT_DUMP}}"
    echo "[pg-upgrade] Stopping k3s and backup timers for a quiescent dump (PG ${PG_MAJOR})..."
    systemctl stop k3s 2>/dev/null || true
    if [ -x /usr/local/bin/k3s-killall.sh ]; then
      /usr/local/bin/k3s-killall.sh >/dev/null 2>&1 || true
    fi
    systemctl stop pgbackrest-full.timer pgbackrest-diff.timer 2>/dev/null || true
    systemctl stop pgbackrest-full.service pgbackrest-diff.service 2>/dev/null || true

    sudo -u postgres pg_isready -q || { echo "FATAL: Postgres is not running." >&2; exit 1; }

    TMP_DUMP="${DUMP_FILE}.tmp.$$"
    install -m 600 -o postgres -g postgres /dev/null "${TMP_DUMP}"
    echo "[pg-upgrade] Dumping PG ${PG_MAJOR} to ${DUMP_FILE}..."
    sudo -u postgres pg_dumpall > "${TMP_DUMP}"
    tail -n 20 "${TMP_DUMP}" | grep -q 'PostgreSQL database dump complete' || {
      echo "FATAL: dump did not finish cleanly; keeping ${TMP_DUMP} for inspection." >&2
      exit 1
    }
    mv -f "${TMP_DUMP}" "${DUMP_FILE}"
    chown root:root "${DUMP_FILE}"
    chmod 600 "${DUMP_FILE}"
    echo "[pg-upgrade] Dump complete: $(ls -lh "${DUMP_FILE}")"
    echo "[pg-upgrade] Next: deploy pg_major bump, then run --yes-upgrade-from ${PG_MAJOR} on the rebuilt server."
    ;;

  --yes-upgrade-from)
    OLD_MAJOR="${2:-}"
    DUMP_FILE="${3:-${DEFAULT_DUMP}}"
    case "${OLD_MAJOR}" in
      ""|*[!0-9]*) usage ;;
    esac
    if [ "${OLD_MAJOR}" = "${PG_MAJOR}" ]; then
      echo "FATAL: old_major (${OLD_MAJOR}) matches installed PG_MAJOR (${PG_MAJOR})." >&2
      exit 1
    fi

    OLD_DIR="/data/postgres/${OLD_MAJOR}"
    if [ ! -f "${OLD_DIR}/main/PG_VERSION" ] || [ "$(cat "${OLD_DIR}/main/PG_VERSION")" != "${OLD_MAJOR}" ]; then
      echo "FATAL: ${OLD_DIR}/main/PG_VERSION does not match ${OLD_MAJOR}." >&2
      exit 1
    fi
    if [ -f "${DATADIR}/PG_VERSION" ]; then
      echo "FATAL: ${DATADIR} already initialized; refusing to overwrite." >&2
      exit 1
    fi
    if [ ! -s "${DUMP_FILE}" ] || ! tail -n 20 "${DUMP_FILE}" | grep -q 'PostgreSQL database dump complete'; then
      echo "FATAL: ${DUMP_FILE} is missing or incomplete." >&2
      exit 1
    fi

    systemctl stop k3s 2>/dev/null || true
    systemctl stop "postgresql@${PG_MAJOR}-main" 2>/dev/null || true
    if pgrep -x postgres >/dev/null; then
      echo "FATAL: postgres is still running; stop it before upgrading." >&2
      exit 1
    fi

    BACKUP_OLD="/data/postgres/${OLD_MAJOR}.pre-upgrade"
    if [ -e "${BACKUP_OLD}" ]; then
      BACKUP_OLD="${BACKUP_OLD}.$(date +%s)"
    fi
    echo "[pg-upgrade] Parking ${OLD_DIR} -> ${BACKUP_OLD}"
    mv "${OLD_DIR}" "${BACKUP_OLD}"

    TEMP_PG_STARTED=0
    cleanup() {
      if [ "${TEMP_PG_STARTED}" = "1" ]; then
        sudo -u postgres "${BINDIR}/pg_ctl" -D "${DATADIR}" -m fast stop >/dev/null 2>&1 || true
      fi
    }
    trap cleanup EXIT

    echo "[pg-upgrade] Initializing PostgreSQL ${PG_MAJOR} at ${DATADIR}..."
    install -d -o postgres -g postgres -m 700 "$(dirname "${DATADIR}")" "${DATADIR}"
    install -d -o postgres -g postgres -m 2775 /var/run/postgresql
    sudo -u postgres "${BINDIR}/initdb" -D "${DATADIR}" \
      --encoding=UTF8 --locale-provider=builtin --builtin-locale=C.UTF-8 \
      --auth-host=scram-sha-256 --auth-local=peer

    echo "[pg-upgrade] Starting temporary PG ${PG_MAJOR} (archive_mode=off) for restore..."
    sudo -u postgres "${BINDIR}/pg_ctl" -D "${DATADIR}" -l "/tmp/pg-upgrade-${PG_MAJOR}.log" \
      -o "-c config_file=/etc/postgresql/${PG_MAJOR}/main/postgresql.conf -c archive_mode=off -c listen_addresses=127.0.0.1" \
      start
    TEMP_PG_STARTED=1

    RESTORE_ERR="/tmp/pg-upgrade-${PG_MAJOR}-restore.err"
    echo "[pg-upgrade] Restoring ${DUMP_FILE} (stderr -> ${RESTORE_ERR})..."
    # Pipe via stdin so root reads the 0600 dump without exposing it to other users
    sudo -u postgres "${BINDIR}/psql" -q -f - postgres < "${DUMP_FILE}" 2>"${RESTORE_ERR}"
    # Expected single benign error: CREATE ROLE postgres (already exists from initdb)
    unexpected="$(grep -E '^(psql:.*)?ERROR:' "${RESTORE_ERR}" | grep -v 'role "postgres" already exists' || true)"
    if [ -n "${unexpected}" ]; then
      echo "FATAL: unexpected errors during restore (pgBackRest repo untouched):" >&2
      echo "${unexpected}" >&2
      echo "Rollback: rm -rf /data/postgres/${PG_MAJOR} && mv ${BACKUP_OLD} ${OLD_DIR}" >&2
      exit 1
    fi

    echo "[pg-upgrade] Verifying restored databases..."
    expected_dbs=(kine)
    while read -r db; do
      [ -n "${db}" ] && expected_dbs+=("${db}")
    done < <(awk '$1=="host" && $4=="10.42.0.0/16" {print $2}' "/etc/postgresql/${PG_MAJOR}/main/pg_hba.conf")

    for db in "${expected_dbs[@]}"; do
      sudo -u postgres "${BINDIR}/psql" -v ON_ERROR_STOP=1 -tAc "SELECT 1 FROM pg_database WHERE datname = '${db}'" | grep -q 1 || {
        echo "FATAL: database '${db}' missing after restore." >&2
        exit 1
      }
    done
    kine_rows="$(sudo -u postgres "${BINDIR}/psql" -v ON_ERROR_STOP=1 -d kine -tAc "SELECT count(*) FROM kine")"
    backup_rows="$(sudo -u postgres "${BINDIR}/psql" -v ON_ERROR_STOP=1 -d postgres -tAc "SELECT count(*) FROM cosmos.backup_status")"
    echo "[pg-upgrade] Verified DBs (${expected_dbs[*]}): kine rows=${kine_rows}, cosmos.backup_status rows=${backup_rows}"

    echo "[pg-upgrade] Running vacuumdb --all --analyze-in-stages..."
    sudo -u postgres "${BINDIR}/vacuumdb" --all --analyze-in-stages >/dev/null

    echo "[pg-upgrade] Stopping temporary PG ${PG_MAJOR}..."
    sudo -u postgres "${BINDIR}/pg_ctl" -D "${DATADIR}" -m fast stop
    TEMP_PG_STARTED=0
    for _ in $(seq 30); do pgrep -x postgres >/dev/null || break; sleep 1; done

    if [ -d /backups/pgbackrest ]; then
      chown -R postgres:postgres /backups/pgbackrest
    fi

    echo "[pg-upgrade] Upgrading pgBackRest stanza (offline)..."
    sudo -u postgres pgbackrest --stanza=cosmos --no-online stanza-upgrade

    echo "[pg-upgrade] Running pg-bootstrap.sh to start service and re-sync passwords..."
    /opt/cosmos/pg-bootstrap.sh

    echo "[pg-upgrade] Verifying pgBackRest and taking fresh full backup..."
    sudo -u postgres pgbackrest --stanza=cosmos check
    systemctl start pgbackrest-full.service

    echo "[pg-upgrade] Upgrade to PostgreSQL ${PG_MAJOR} complete."
    echo "[pg-upgrade] Next steps:"
    echo "  1. cloud-init clean --logs && reboot   # finishes k3s install cleanly"
    echo "  2. Verify node Ready, ArgoCD Healthy, and pgbackrest --stanza=cosmos info"
    echo "  3. shred -u ${DUMP_FILE}"
    echo "  4. After 24-48h soak: rm -rf ${BACKUP_OLD}"
    ;;

  *)
    usage
    ;;
esac
