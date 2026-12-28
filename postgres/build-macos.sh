#!/bin/bash
# Draft: build a relocatable PostgreSQL tree for macOS (arm64 or x86_64) and pack it as
# postgresql-<ver>-macos-<arch>.tar.gz. This file is only the launcher; the build is
# build-macos-body.sh, which refuses to run unless this launcher started it.
#
#   build-macos.sh <work dir> <output dir>
#
# The launcher does two things, unconditionally:
#   1. takes the recipe's lock, an atomic `mkdir` of /private/tmp/stack-binaries.postgres.lock.
#      One Postgres build runs at a time; a second invocation fails at once, naming the lock.
#      The build body holds the lock through build, gate, packing, publication and cleanup and
#      removes it on exit. A lock left by a run that died is never removed automatically:
#      the message prints the command to remove it.
#   2. replaces itself with `env -i <allowlist> build-macos-body.sh <marker> "$@"`. The only
#      variables that pass are HOME, JOBS (default 2) and KEEP_BUILD_ROOT (default 0). The
#      marker is a file in the lock directory holding this process's pid, which `exec` keeps;
#      the body checks it and checks that its environment holds nothing beyond the allowlist.
set -euo pipefail

LOCK=/private/tmp/stack-binaries.postgres-${PG_MAJOR:-17}.lock
# Where the body is, settled before the lock is taken: CDPATH unset (with it, `cd` prints the
# directory and `here` would capture two lines), cd's output discarded, and the result
# checked to be one line naming a directory that holds the body.
unset CDPATH
here=$(cd -- "$(dirname -- "$0")" > /dev/null && pwd -P)
body=$here/build-macos-body.sh
case "$here" in *$'\n'*|'') echo "build-macos: cannot locate the recipe directory from $0" >&2; exit 2 ;; esac
[ -f "$body" ] || { echo "build-macos: the build body $body is missing" >&2; exit 2; }

if ! mkdir -m 0700 "$LOCK" 2>/dev/null; then
  holder=$(cat "$LOCK/launcher" 2>/dev/null || true)
  echo "build-macos: the lock $LOCK exists: another Postgres build is running${holder:+ (pid $holder)}, or one died without releasing it." >&2
  echo "build-macos: if no build is running, remove the lock by hand: rm -rf $LOCK" >&2
  exit 1
fi
# Until the exec below succeeds, a failure here releases the lock; after it the body owns it.
trap 'rm -rf "$LOCK"' EXIT
if [ -L "$LOCK" ] || [ "$(stat -f %u "$LOCK")" != "$(id -u)" ]; then
  echo "build-macos: $LOCK is not a directory owned by this user" >&2
  exit 1
fi
printf '%s\n' "$$" > "$LOCK/launcher"

exec /usr/bin/env -i HOME="${HOME:-/var/empty}" JOBS="${JOBS:-2}" KEEP_BUILD_ROOT="${KEEP_BUILD_ROOT:-0}" PG_MAJOR="${PG_MAJOR:-17}" \
  /bin/bash "$body" "$LOCK/launcher" "$@"
