#!/usr/bin/env bash
# Prove the built tools can major-upgrade a cluster: pg_upgrade from the
# PREVIOUS major's server (+ its pg_controldata / pg_resetwal from the previous
# @equin/pg-client) to THIS build's major, with each side's bin dir assembled
# the way an embedded install has to — the server package's postgres / pg_ctl /
# initdb symlinked beside the client package's tools, since pg_upgrade takes ONE
# bin dir per cluster (check_bin_dir() in src/bin/pg_upgrade/exec.c).
#
# The old cluster gets data (a non-ASCII row, a sequence, a foreign key, an
# index, a second database); `pg_upgrade --check` runs against it LIVE, then the
# real upgrade runs with it stopped (--clone on macOS, --copy elsewhere — never
# --link, so the old data dir is left as it was). The new cluster must dump to
# the same plain SQL as the old one did (both dumped by this build's pg_dump),
# vacuumdb and psql must run against it, and the old cluster must still start
# on its own major afterwards (the manual revert path).
#
# Usage: scripts/upgrade-smoke-test.sh <old server pkg> <old client pkg> <new server pkg>
#   (each a package root holding native/bin; the new client is this repo's
#   packages/<platform> build, as in smoke-test.sh)
set -euo pipefail

OLD_SERVER_BIN="$(cd "$1" && pwd)/native/bin"
OLD_CLIENT_BIN="$(cd "$2" && pwd)/native/bin"
NEW_SERVER_BIN="$(cd "$3" && pwd)/native/bin"

OS=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in
  arm64|aarch64) ARCH="arm64" ;;
  x86_64)        ARCH="x64"   ;;
esac
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NEW_CLIENT_BIN="$(dirname "$SCRIPT_DIR")/packages/${OS}-${ARCH}/native/bin"

# Copy-on-write where the filesystem has it (APFS), a plain copy elsewhere.
if [ "$OS" = "darwin" ]; then MODE="--clone"; else MODE="--copy"; fi

WORK="$(mktemp -d)"
OLD_DATA="${WORK}/data-old"
NEW_DATA="${WORK}/data-new"
SOCK="${WORK}/sock"
OLD_PORT=54331
NEW_PORT=54332
mkdir -p "${SOCK}" "${WORK}/old-bin" "${WORK}/new-bin"
stop() {
  "${OLD_SERVER_BIN}/pg_ctl" -D "${OLD_DATA}" -m immediate stop >/dev/null 2>&1 || true
  "${NEW_SERVER_BIN}/pg_ctl" -D "${NEW_DATA}" -m immediate stop >/dev/null 2>&1 || true
  rm -rf "${WORK}"
}
trap stop EXIT

# ── Bin dirs: server binaries + client tools, one dir per major ──────────
for tool in postgres pg_ctl initdb; do
  ln -s "${OLD_SERVER_BIN}/${tool}" "${WORK}/old-bin/${tool}"
  ln -s "${NEW_SERVER_BIN}/${tool}" "${WORK}/new-bin/${tool}"
done
for tool in pg_controldata pg_resetwal; do
  [ -x "${OLD_CLIENT_BIN}/${tool}" ] \
    || { echo "ERROR: the previous major's client ships no ${tool} (${OLD_CLIENT_BIN})"; exit 1; }
  ln -s "${OLD_CLIENT_BIN}/${tool}" "${WORK}/old-bin/${tool}"
done
for tool in pg_upgrade pg_controldata pg_resetwal pg_dump pg_dumpall pg_restore psql vacuumdb; do
  ln -s "${NEW_CLIENT_BIN}/${tool}" "${WORK}/new-bin/${tool}"
done
OLD_BIN="${WORK}/old-bin"
NEW_BIN="${WORK}/new-bin"

OLD_V="$("${OLD_BIN}/postgres" --version | awk '{print $NF}')"
NEW_V="$("${NEW_BIN}/postgres" --version | awk '{print $NF}')"
echo "==> pg_upgrade ${OLD_V} → ${NEW_V} (${MODE})"
[ "${OLD_V%%.*}" -lt "${NEW_V%%.*}" ] \
  || { echo "ERROR: ${OLD_V} is not an older major than ${NEW_V}"; exit 1; }

# ── Old cluster, with data ────────────────────────────────────────────────
INITDB_OPTS=(-U smoke --auth=trust -E UTF8 --locale=C)
"${OLD_BIN}/initdb" -D "${OLD_DATA}" "${INITDB_OPTS[@]}" >/dev/null
start_old() {
  "${OLD_BIN}/pg_ctl" -D "${OLD_DATA}" -w -l "${WORK}/old.log" \
    -o "-k ${SOCK} -p ${OLD_PORT} -c listen_addresses=''" start >/dev/null
}
start_old
export PGHOST="${SOCK}" PGUSER=smoke
oldsql() { "${NEW_BIN}/psql" -X -q -v ON_ERROR_STOP=1 -p "${OLD_PORT}" "$@"; }
oldsql -d postgres -c 'CREATE DATABASE src' -c 'CREATE DATABASE other'
oldsql -d src <<'SQL'
CREATE TABLE parent (id bigserial PRIMARY KEY, name text NOT NULL);
CREATE TABLE child (id bigserial PRIMARY KEY, parent_id bigint REFERENCES parent(id), note text);
CREATE INDEX child_parent_idx ON child (parent_id);
INSERT INTO parent (name) SELECT 'p' || g FROM generate_series(1, 5000) g;
INSERT INTO parent (name) VALUES ('héllo wörld ✓');
INSERT INTO child (parent_id, note) SELECT (g % 5000) + 1, repeat('x', g % 50) FROM generate_series(1, 20000) g;
SQL
oldsql -d other -c 'CREATE TABLE t AS SELECT g AS n FROM generate_series(1, 100) g'

# PG 18+ plain dumps carry a random \restrict key per run, and name the
# server's version (which the upgrade changes) — drop those lines.
plain() {
  "${NEW_BIN}/pg_dump" -p "$1" "$2" | grep -Ev '^(\\(un)?restrict |-- Dumped from database version )'
}
plain "${OLD_PORT}" src > "${WORK}/before.sql"

# ── The new major's empty cluster, and the live pre-check ────────────────
"${NEW_BIN}/initdb" -D "${NEW_DATA}" "${INITDB_OPTS[@]}" >/dev/null
cd "${WORK}"   # pg_upgrade needs a writable cwd
UPGRADE=("${NEW_BIN}/pg_upgrade"
  -b "${OLD_BIN}" -B "${NEW_BIN}" -d "${OLD_DATA}" -D "${NEW_DATA}"
  -p "${OLD_PORT}" -P "${NEW_PORT}" -s "${SOCK}" -U smoke)
"${UPGRADE[@]}" --check
"${OLD_BIN}/pg_ctl" -D "${OLD_DATA}" -w stop >/dev/null

# ── The upgrade ───────────────────────────────────────────────────────────
"${UPGRADE[@]}" "${MODE}" --jobs 2

# The old dir is untouched (no --link: pg_control not renamed) and shut down clean.
[ -f "${OLD_DATA}/global/pg_control" ] \
  || { echo "ERROR: pg_upgrade renamed the old cluster's pg_control"; exit 1; }
"${OLD_BIN}/pg_controldata" -D "${OLD_DATA}" | grep -Eq '^Database cluster state: +shut down$' \
  || { echo "ERROR: the old cluster is not cleanly shut down"; exit 1; }

"${NEW_BIN}/pg_ctl" -D "${NEW_DATA}" -w -l "${WORK}/new.log" \
  -o "-k ${SOCK} -p ${NEW_PORT} -c listen_addresses=''" start >/dev/null
"${NEW_BIN}/vacuumdb" -p "${NEW_PORT}" --all --analyze-in-stages --missing-stats-only
plain "${NEW_PORT}" src > "${WORK}/after.sql"
diff -u "${WORK}/before.sql" "${WORK}/after.sql"
grep -q 'héllo wörld ✓' "${WORK}/after.sql"
[ "$("${NEW_BIN}/psql" -X -At -p "${NEW_PORT}" -d other -c 'SELECT sum(n) FROM t')" = 5050 ] \
  || { echo "ERROR: database 'other' did not survive the upgrade"; exit 1; }
[ "$("${NEW_BIN}/psql" -X -At -p "${NEW_PORT}" -d postgres -c 'SHOW server_version')" = "${NEW_V}" ] \
  || { echo "ERROR: the upgraded cluster is not running ${NEW_V}"; exit 1; }

# The old cluster still starts on its own major (the manual revert path).
"${NEW_BIN}/pg_ctl" -D "${NEW_DATA}" -w stop >/dev/null
start_old
[ "$(oldsql -d src -At -c 'SELECT count(*) FROM child')" = 20000 ] \
  || { echo "ERROR: the old cluster lost its data"; exit 1; }

echo "==> upgrade smoke test OK: ${OLD_V} → ${NEW_V} round-trips ($(wc -l < "${WORK}/after.sql") lines)"
