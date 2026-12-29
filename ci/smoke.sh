#!/bin/bash
# Smoke test of one built tarball on a clean machine: unpack it into a fresh directory, move
# the tree to another name (as Stack's installer strips the top directory), optionally run
# the library checks, then start the service from the tree and exercise it.
#
#   smoke.sh <tag> <platform> <dir with the tarball> <checks>
#
# <checks> is a comma-separated list of: tree (ci/check-tree.sh, needs readelf or otool),
# ldd (ci/check-ldd.sh, Linux), none. Only bash, tar, gzip and coreutils are needed beyond
# that, so it also runs in a bare AlmaLinux 8 container as an unprivileged user.
#
# Postgres: initdb, start (pg_ctl), one query, the server version, two contrib extensions
# (pgcrypto, which needs the vendored OpenSSL, and uuid-ossp), pgvector with both of its index
# types, the ICU collator version
# (EXPECTED_ICU_COLLATOR) and an XPath query (libxml2), then a clean fast stop.
# Valkey: start valkey-server, PING (by both valkey-cli and the redis-cli link), SET/GET a
# UTF-8 value, the reported version, then SIGTERM (Stack's stop signal) and a clean exit.
set -euo pipefail
[ $# -eq 4 ] || { echo "usage: $0 <tag> <platform> <dir with the tarball> <checks>" >&2; exit 2; }
tag=$1 platform=$2 checks=$4
recipe=${tag%%-*} version=${tag#*-} base=${tag/#postgres-/postgresql-}-$platform.tar.gz
release=${version%%-*} tarball=$3/$base
here=$(cd -- "$(dirname -- "$0")" > /dev/null && pwd -P)
fail() { echo "smoke: $*" >&2; exit 1; }

[ -f "$tarball" ] || fail "no $base in $3"
dir=$(mktemp -d "${TMPDIR:-/tmp}/smoke.XXXXXX")
server_pid=
cleanup() {
  local status=$?
  if [ -n "$server_pid" ] && kill -0 "$server_pid" 2> /dev/null; then
    # SIGINT: a fast shutdown for Postgres; Valkey treats it like SIGTERM.
    kill -INT "$server_pid" 2> /dev/null || true
    wait "$server_pid" 2> /dev/null || true
  fi
  if [ "$status" != 0 ]; then
    for log in "$dir"/*.log; do [ -f "$log" ] && { echo "--- $log"; tail -n 50 "$log"; }; done
  fi
  exit "$status"
}
trap cleanup EXIT

mkdir "$dir/unpacked"
tar -xzf "$tarball" -C "$dir/unpacked"
top=$(ls -A "$dir/unpacked")
[ "$(printf '%s\n' "$top" | wc -l | tr -d ' ')" = 1 ] || fail "the tarball has more than one top-level entry"
mv "$dir/unpacked/$top" "$dir/tree"
tree=$dir/tree
echo "smoke: $base unpacked to $tree"

IFS=, read -r -a check_list <<< "$checks"
for c in "${check_list[@]}"; do
  case "$c" in
    tree) "$here/check-tree.sh" "$tree" "$recipe" "$platform" "$here/system-libs.txt" ;;
    ldd) "$here/check-ldd.sh" "$tree" "$recipe" "$platform" "$here/system-libs.txt" ;;
    none) ;;
    *) fail "unknown check $c" ;;
  esac
done

smoke_postgres() {
  local port=${SMOKE_PORT:-54329} out
  [ -n "${EXPECTED_ICU_COLLATOR:-}" ] || fail "EXPECTED_ICU_COLLATOR is not set"
  run() { /usr/bin/env -i HOME="$dir" PATH="$tree/bin:/usr/bin:/bin" LC_ALL=C.UTF-8 TZ=UTC "$@"; }
  sql() { run psql -X -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$port" -U postgres -d postgres "$@"; }
  run initdb -D "$dir/data" -U postgres --auth=trust > "$dir/initdb.log" 2>&1 || fail "initdb failed"
  run pg_ctl -D "$dir/data" -l "$dir/server.log" -w -t 60 \
    -o "-p $port -h 127.0.0.1 -k $dir" start > "$dir/pg_ctl.log" 2>&1 || fail "the server did not start"
  server_pid=$(head -n 1 "$dir/data/postmaster.pid")
  out=$(sql -c 'SELECT 40 + 2') || fail "the query failed"
  [ "$out" = 42 ] || fail "SELECT 40 + 2 returned '$out'"
  out=$(sql -c 'SHOW server_version') || fail "SHOW server_version failed"
  [ "$out" = "$release" ] || fail "the server reports version '$out', the tarball is $version"
  sql -q > "$dir/extensions.out" <<SQL || fail "the extension checks failed (see above)"
CREATE EXTENSION pgcrypto;
CREATE EXTENSION "uuid-ossp";
CREATE EXTENSION vector;
CREATE TABLE items (id int, v vector(3));
INSERT INTO items SELECT n, ARRAY[n, n % 7, 1]::vector FROM generate_series(1, 500) n;
CREATE INDEX hnsw ON items USING hnsw (v vector_l2_ops);
CREATE INDEX ivfflat ON items USING ivfflat (v vector_cosine_ops) WITH (lists = 5);
SET enable_seqscan = off;
SET ivfflat.probes = 5;
DO \$\$ BEGIN
  IF encode(digest('abc', 'sha256'), 'hex') <> 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad' THEN
    RAISE EXCEPTION 'pgcrypto digest is wrong'; END IF;
  IF uuid_generate_v4()::text !~ '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\$' THEN
    RAISE EXCEPTION 'uuid-ossp returned a malformed UUID'; END IF;
  IF (SELECT pg_collation_actual_version(oid) FROM pg_collation WHERE collname = 'en-x-icu') <> '$EXPECTED_ICU_COLLATOR' THEN
    RAISE EXCEPTION 'ICU collator version is not $EXPECTED_ICU_COLLATOR'; END IF;
  IF xpath('/a/b/text()', '<a><b>x</b></a>'::xml)::text <> '{x}' THEN
    RAISE EXCEPTION 'XPath over xml failed'; END IF;
END \$\$;
SELECT id FROM items ORDER BY v <-> '[250,5,1]' LIMIT 1;
SELECT id FROM items ORDER BY v <=> '[250,5,1]' LIMIT 1;
SELECT extname FROM pg_extension WHERE extname IN ('pgcrypto', 'uuid-ossp', 'vector') ORDER BY 1;
SQL
  [ "$(cat "$dir/extensions.out")" = "$(printf '250\n250\npgcrypto\nuuid-ossp\nvector')" ] || fail "unexpected extension results: $(cat "$dir/extensions.out")"
  out=$(sql -c "SET enable_seqscan = off; EXPLAIN SELECT id FROM items ORDER BY v <-> '[250,5,1]' LIMIT 1; EXPLAIN SELECT id FROM items ORDER BY v <=> '[250,5,1]' LIMIT 1")
  [[ "$out" == *"Index Scan using hnsw"*"Index Scan using ivfflat"* ]] || fail "the vector queries do not use the two indexes: $out"
  run pg_ctl -D "$dir/data" -m fast -w -t 60 stop > "$dir/pg_ctl-stop.log" 2>&1 || fail "pg_ctl stop failed"
  server_pid=
  grep -q "database system is shut down" "$dir/server.log" || fail "the server did not shut down cleanly"
  if grep -E "WARNING|ERROR|FATAL|PANIC" "$dir/server.log"; then fail "the server logged warnings or errors"; fi
  echo "smoke: postgres $version: initdb, start, query, pgcrypto, uuid-ossp, vector, ICU $EXPECTED_ICU_COLLATOR, xml, stop"
}

smoke_valkey() {
  local port=${SMOKE_PORT:-63799} out status ok=0
  run() { /usr/bin/env -i HOME="$dir" PATH="$tree/bin:/usr/bin:/bin" LC_ALL=C "$@"; }
  cli() { run valkey-cli -h 127.0.0.1 -p "$port" "$@"; }
  mkdir "$dir/data"
  # Started as a command, not through run(): a function in the background is a subshell, and
  # $! would be that subshell's pid, not the server's.
  /usr/bin/env -i HOME="$dir" PATH="$tree/bin:/usr/bin:/bin" LC_ALL=C \
    valkey-server --bind 127.0.0.1 --port "$port" --dir "$dir/data" --appendonly yes > "$dir/server.log" 2>&1 &
  server_pid=$!
  for _ in $(seq 1 100); do
    if [ "$(cli PING 2> /dev/null)" = PONG ]; then ok=1; break; fi
    kill -0 "$server_pid" 2> /dev/null || fail "the server exited during start"
    sleep 0.1
  done
  [ "$ok" = 1 ] || fail "the server did not answer PING in 10 s"
  [ "$(run redis-cli -h 127.0.0.1 -p "$port" PING)" = PONG ] || fail "PING through the redis-cli name failed"
  [ "$(cli SET smoke:key 'héllo wörld')" = OK ] || fail "SET failed"
  out=$(cli GET smoke:key)
  [ "$out" = 'héllo wörld' ] || fail "GET returned '$out'"
  out=$(cli INFO server)
  grep -Fxq "valkey_version:$release" <<< "${out//$'\r'/}" || fail "INFO server does not report Valkey $version"
  kill -TERM "$server_pid"
  set +e; wait "$server_pid"; status=$?; set -e
  server_pid=
  [ "$status" = 0 ] || fail "the server exited with status $status"
  grep -q "ready to exit, bye bye" "$dir/server.log" || fail "the server did not shut down cleanly"
  echo "smoke: valkey $version: start, PING (valkey-cli and redis-cli), SET/GET, version, stop"
}

"smoke_$recipe"
