#!/bin/bash
# Reproducibility gate: two builds of the same recipe and platform, made in separate jobs on
# separate runners in different work directories, must give byte-identical tarballs. Also
# checks each tarball's .sha256 sibling, its layout and its licence files.
#
#   compare.sh <dir a> <dir b> <postgres|valkey> <platform>
#
# On a mismatch it prints the two toolchain records' differences and a member-by-member diff
# of the archives, then fails.
set -euo pipefail
[ $# -eq 4 ] || { echo "usage: $0 <dir a> <dir b> <postgres|valkey> <platform>" >&2; exit 2; }
a=$1 b=$2 recipe=$3 platform=$4
here=$(cd -- "$(dirname -- "$0")" > /dev/null && pwd -P)
fail() { echo "compare: $*" >&2; exit 1; }

one_tarball() {
  local found
  found=$(find "$1" -maxdepth 1 -name '*.tar.gz' -type f)
  [ -n "$found" ] && [ "$(printf '%s\n' "$found" | wc -l | tr -d ' ')" = 1 ] || fail "$1 must hold exactly one tarball, found: ${found:-none}"
  basename "$found"
}
name=$(one_tarball "$a")
[ "$(one_tarball "$b")" = "$name" ] || fail "the two builds named their tarballs differently: $name, $(one_tarball "$b")"

for d in "$a" "$b"; do
  python3 -I "$here/check-archive.py" "$d/$name" "$recipe" "$platform" "$here/expected-licenses.txt"
done
da=$(cut -d' ' -f1 "$a/$name.sha256")
db=$(cut -d' ' -f1 "$b/$name.sha256")
size=$(wc -c < "$a/$name" | tr -d ' ')
if [ "$da" != "$db" ]; then
  echo "::error::$name is not reproducible: build a gave $da, build b gave $db"
  echo "--- toolchain differences (a vs b)"
  diff "$a/toolchain.txt" "$b/toolchain.txt" || true
  echo "--- archive differences (a vs b)"
  python3 -I "$here/tardiff.py" "$a/$name" "$b/$name"
  fail "$name differs between the two builds"
fi
echo "compare: $name reproducible: sha256 $da, $size bytes"
{
  echo "### $name"
  echo
  echo "Reproducible across two builds: \`$da\`, $size bytes."
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
