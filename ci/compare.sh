#!/bin/bash
# Reproducibility gate: two builds of the same recipe and platform, made in separate jobs on
# separate runners in different work directories, must give byte-identical tarballs. Also
# checks each tarball's .sha256 sibling, its layout and its licence files.
#
#   compare.sh <dir a> <dir b> <tag> <platform>
#
# Each directory must hold the planned tarball, its .sha256 and toolchain.txt, and nothing else.
#
# On a mismatch it prints the two toolchain records' differences and a member-by-member diff
# of the archives, then fails.
set -euo pipefail
[ $# -eq 4 ] || { echo "usage: $0 <dir a> <dir b> <tag> <platform>" >&2; exit 2; }
a=$1 b=$2 tag=$3 platform=$4
here=$(cd -- "$(dirname -- "$0")" > /dev/null && pwd -P)
fail() { echo "compare: $*" >&2; exit 1; }

name=${tag/#postgres-/postgresql-}-$platform.tar.gz
for d in "$a" "$b"; do
  held=$(cd "$d" && find . -mindepth 1 | LC_ALL=C sort)
  [ "$held" = "$(printf './%s\n' "$name" "$name.sha256" toolchain.txt | LC_ALL=C sort)" ] || fail "$d must hold only $name, its .sha256 and toolchain.txt, but holds: $held"
  python3 -I "$here/check-archive.py" "$d/$name" "$tag" "$platform" "$here/expected-licenses.txt"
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
