#!/usr/bin/env bash
# Build a relocatable Valkey 8 tree for the `redis` preset and pack it as a tarball. This file
# is only the launcher; the build is build-body.sh, which refuses to run unless this launcher
# started it.
#
#   build.sh <work-dir> <out-dir>
#
# The launcher does two things, unconditionally:
#   1. takes the recipe's lock, an atomic `mkdir` of <tmp>/stack-binaries.valkey.lock
#      (/private/tmp on macOS, /tmp on Linux). One Valkey build runs at a time; a second
#      invocation fails at once, naming the lock. The build body holds the lock through build,
#      gate, packing, publication and cleanup and removes it on exit. A lock left by a run that
#      died is never removed automatically: the message prints the command to remove it.
#   2. replaces itself with `env -i <allowlist> build-body.sh <marker> "$@"`. The only variables
#      that pass are HOME and JOBS (default 2). The marker is a file in the lock directory
#      holding this process's pid, which `exec` keeps; the body checks it and checks that its
#      environment holds nothing beyond the allowlist.
set -euo pipefail

case "$(uname -s)" in
  Darwin) LOCK=/private/tmp/stack-binaries.valkey.lock; owner() { stat -f %u "$1"; } ;;
  *) LOCK=/tmp/stack-binaries.valkey.lock; owner() { stat -c %u "$1"; } ;;
esac
# Where the body is, settled before the lock is taken: CDPATH unset (with it, `cd` prints the
# directory and `here` would capture two lines), cd's output discarded, and the result
# checked to be one line naming a directory that holds the body.
unset CDPATH
here=$(cd -- "$(dirname -- "$0")" > /dev/null && pwd -P)
body=$here/build-body.sh
case "$here" in *$'\n'*|'') echo "build.sh: cannot locate the recipe directory from $0" >&2; exit 2 ;; esac
[ -f "$body" ] || { echo "build.sh: the build body $body is missing" >&2; exit 2; }

if ! mkdir -m 0700 "$LOCK" 2>/dev/null; then
  holder=$(cat "$LOCK/launcher" 2>/dev/null || true)
  echo "build.sh: the lock $LOCK exists: another Valkey build is running${holder:+ (pid $holder)}, or one died without releasing it." >&2
  echo "build.sh: if no build is running, remove the lock by hand: rm -rf $LOCK" >&2
  exit 1
fi
# Until the exec below succeeds, a failure here releases the lock; after it the body owns it.
trap 'rm -rf "$LOCK"' EXIT
if [ -L "$LOCK" ] || [ "$(owner "$LOCK")" != "$(id -u)" ]; then
  echo "build.sh: $LOCK is not a directory owned by this user" >&2
  exit 1
fi
printf '%s\n' "$$" > "$LOCK/launcher"

exec /usr/bin/env -i HOME="${HOME:-/var/empty}" JOBS="${JOBS:-2}" \
  /bin/bash "$body" "$LOCK/launcher" "$@"
