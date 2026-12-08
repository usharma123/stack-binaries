#!/usr/bin/env bash
# Read back what seed.sh wrote; exits non-zero on the first mismatch. Usage: verify.sh <cli> <port>
set -euo pipefail
cli=("$1" -h 127.0.0.1 -p "$2")
check() { local want=$1; shift; local got; got=$("${cli[@]}" "$@" | tr '\n' ' ' | sed 's/ $//'); [ "$got" = "$want" ] || { echo "FAIL $*: got [$got] want [$want]"; exit 1; }; echo "ok   $* -> $got"; }
check "héllo wörld" GET k:string
check "f1 v1 f2 v2 f3 3" HGETALL k:hash
check "a b c d" LRANGE k:list 0 -1
check "x y z" SORT k:set ALPHA
check "one 1 two 2 three 3.5" ZRANGE k:zset 0 -1 WITHSCORES
check "1-1 field value 2-1 field2 value2" XRANGE k:stream - +
check "name grp consumers 0 pending 0 last-delivered-id 0-0 entries-read  lag 2" XINFO GROUPS k:stream
check "expiring" GET k:ttl
ttl=$("${cli[@]}" TTL k:ttl); [ "$ttl" -gt 86000 ] && [ "$ttl" -le 86400 ] || { echo "FAIL TTL $ttl"; exit 1; }; echo "ok   TTL k:ttl -> $ttl"
check "41" GET k:counter
check "3" PFCOUNT k:hll
check "300" HLEN k:bighash
check "10" DBSIZE
