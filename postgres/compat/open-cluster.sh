#!/bin/bash
# Start the Postgres in <tree> on a COPY of a data directory another build initialised, the
# way Stack's preset starts it (`postgres -D <dir> -p <port> -h 127.0.0.1 -k ""`, LC_ALL=C.UTF-8,
# only that tree's bin on PATH), run verify.sql against it, and stop it with SIGINT (Stack's
# stop signal for Postgres). Fails when: the server is not ready in 120 s; any verify.sql
# assertion fails; the server exits non-zero or without "database system is shut down"; its
# log has a WARNING, ERROR, FATAL or PANIC line; or the `fact` lines differ from
# <expected facts>. Writes <out prefix>.log (server), .out (psql) and .facts.
#
#   open-cluster.sh <clean|crash> <tree> <data dir copy> <port> <out prefix> <expected facts>
#
# The scenario says what the data directory must hold, and verify.sql checks exactly that:
# clean = seed.sql only (400 rows); crash = seed.sql, then crash.sql followed by kill -9
# (450 rows: the 50 inserted, the 40 updated with their new value).
set -euo pipefail
usage() { echo "usage: $0 <clean|crash> <tree> <data dir copy> <port> <out prefix> <expected facts>" >&2; exit 2; }
[ $# -eq 6 ] || usage
scenario=$1 tree=$2 data=$3 port=$4 out=$5 expected=$6
case "$scenario" in clean|crash) ;; *) usage ;; esac
unset CDPATH
here=$(cd -- "$(dirname -- "$0")" > /dev/null && pwd -P)
fail() { echo "open-cluster: $*" >&2; exit 1; }
[ -f "$expected" ] || fail "no expected facts file $expected"

pid=
stop_server() {
  local status=$?
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    kill -INT "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  exit "$status"
}
trap stop_server EXIT

run() { /usr/bin/env -i HOME="${HOME:-/var/empty}" PATH="$tree/bin:/usr/bin:/bin" LC_ALL=C.UTF-8 "$@"; }

# Started directly, not through `run`: a backgrounded function is a subshell, and $! would be
# the subshell's pid, not the server's.
/usr/bin/env -i HOME="${HOME:-/var/empty}" PATH="$tree/bin:/usr/bin:/bin" LC_ALL=C.UTF-8 \
  postgres -D "$data" -p "$port" -h 127.0.0.1 -k "" > "$out.log" 2>&1 &
pid=$!
# Readiness from postmaster.pid, so no connection attempt is logged while the server recovers:
# line 1 must be this server's pid (a data directory copied after a crash still holds the dead
# server's file, status and all) and line 8 its status, space-padded to 8 characters
# ("ready   ").
ready() {
  [ "$(sed -n 1p "$data/postmaster.pid" 2>/dev/null)" = "$pid" ] &&
    [ "$(sed -n 8p "$data/postmaster.pid" 2>/dev/null | tr -d ' ')" = ready ]
}
for _ in $(seq 1 600); do
  ready && break
  kill -0 "$pid" 2>/dev/null || { cat "$out.log" >&2; fail "the server exited during start"; }
  sleep 0.2
done
ready || { cat "$out.log" >&2; fail "the server was not ready in 120 s"; }

run psql -X -At -F' | ' -v ON_ERROR_STOP=1 -v scenario="$scenario" -h 127.0.0.1 -p "$port" -U postgres -d postgres \
  -f "$here/verify.sql" > "$out.out" 2>&1 || { cat "$out.out" >&2; fail "verify.sql failed"; }

kill -INT "$pid"
set +e; wait "$pid"; status=$?; set -e
pid=
[ "$status" = 0 ] || { cat "$out.log" >&2; fail "the server exited with status $status"; }
grep -q "database system is shut down" "$out.log" || fail "the server did not shut down cleanly"
if grep -E "WARNING|ERROR|FATAL|PANIC" "$out.log"; then fail "the server log has warnings or errors"; fi

grep '^fact' "$out.out" > "$out.facts" || fail "verify.sql printed no facts"
diff -u "$expected" "$out.facts" || fail "facts differ from $expected"
echo "open-cluster: $data passed ($scenario, $(wc -l < "$out.facts" | tr -d ' ') facts)"
