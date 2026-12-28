#!/bin/bash
# Build a relocatable PostgreSQL tree for Linux (x86_64 or aarch64, glibc) and pack it as
# postgresql-<ver>-linux-<arch>.tar.gz. This file is only the launcher; the build is
# build-linux-body.sh, which refuses to run unless this launcher started it. It is the Linux
# counterpart of build-macos.sh and works the same way.
#
#   build-linux.sh <work dir> <output dir>
#
# The launcher does two things, unconditionally:
#   1. takes the recipe's lock, an atomic `mkdir` of /tmp/stack-binaries.postgres.lock.
#      One Postgres build runs at a time; a second invocation fails at once, naming the lock.
#      The build body holds the lock through build, gate, packing, publication and cleanup and
#      removes it on exit. A lock left by a run that died is never removed automatically:
#      the message prints the command to remove it.
#   2. replaces itself with `env -i <allowlist> build-linux-body.sh <marker> "$@"`. The only
#      variables that pass are HOME, JOBS (default 2) and KEEP_BUILD_ROOT (default 0). The
#      marker is a file in the lock directory holding this process's pid, which `exec` keeps;
#      the body checks it and checks that its environment holds nothing beyond the allowlist.
set -euo pipefail

LOCK=/tmp/stack-binaries.postgres-${PG_MAJOR:-17}.lock
unset CDPATH
here=$(cd -- "$(dirname -- "$0")" > /dev/null && pwd -P)
body=$here/build-linux-body.sh
case "$here" in *$'\n'*|'') echo "build-linux: cannot locate the recipe directory from $0" >&2; exit 2 ;; esac
[ -f "$body" ] || { echo "build-linux: the build body $body is missing" >&2; exit 2; }

if ! mkdir -m 0700 "$LOCK" 2>/dev/null; then
  holder=$(cat "$LOCK/launcher" 2>/dev/null || true)
  echo "build-linux: the lock $LOCK exists: another Postgres build is running${holder:+ (pid $holder)}, or one died without releasing it." >&2
  echo "build-linux: if no build is running, remove the lock by hand: rm -rf $LOCK" >&2
  exit 1
fi
# Until the exec below succeeds, a failure here releases the lock; after it the body owns it.
trap 'rm -rf "$LOCK"' EXIT
if [ -L "$LOCK" ] || [ "$(stat -c %u "$LOCK")" != "$(id -u)" ]; then
  echo "build-linux: $LOCK is not a directory owned by this user" >&2
  exit 1
fi
printf '%s\n' "$$" > "$LOCK/launcher"

exec /usr/bin/env -i HOME="${HOME:-/var/empty}" JOBS="${JOBS:-2}" KEEP_BUILD_ROOT="${KEEP_BUILD_ROOT:-0}" PG_MAJOR="${PG_MAJOR:-17}" \
  /bin/bash "$body" "$LOCK/launcher" "$@"
