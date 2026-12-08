#!/usr/bin/env bash
# Write one key of each common type through redis-cli. Usage: seed.sh <redis-cli> <port>
set -euo pipefail
cli=("$1" -h 127.0.0.1 -p "$2")
"${cli[@]}" SET k:string "héllo wörld" >/dev/null
"${cli[@]}" HSET k:hash f1 v1 f2 v2 f3 3 >/dev/null
"${cli[@]}" RPUSH k:list a b c d >/dev/null
"${cli[@]}" SADD k:set x y z >/dev/null
"${cli[@]}" ZADD k:zset 1 one 2 two 3.5 three >/dev/null
"${cli[@]}" XADD k:stream 1-1 field value >/dev/null
"${cli[@]}" XADD k:stream 2-1 field2 value2 >/dev/null
"${cli[@]}" XGROUP CREATE k:stream grp 0 >/dev/null
"${cli[@]}" SET k:ttl expiring EX 86400 >/dev/null
"${cli[@]}" INCRBY k:counter 41 >/dev/null
"${cli[@]}" PFADD k:hll a b c >/dev/null
# A large hash, to get the listpack -> hashtable encoding into the file too.
for i in $(seq 1 300); do printf 'HSET k:bighash f%s %s\n' "$i" "$i"; done | "${cli[@]}" >/dev/null
