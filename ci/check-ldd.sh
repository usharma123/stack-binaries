#!/bin/bash
# Run-time library check on Linux: ask the dynamic loader of the system it runs on (ldd) what
# every ELF file in the tree loads. Fails on any "not found" (a missing library or a missing
# glibc symbol version) and on any library loaded from outside the tree that
# ci/system-libs.txt does not allow. Run it on the oldest supported system (AlmaLinux 8) and on
# a current one. It needs only bash, coreutils and glibc's ldd.
#
#   check-ldd.sh <tree> <postgres|valkey> <platform> <system-libs file>
set -euo pipefail
[ $# -eq 4 ] || { echo "usage: $0 <tree> <postgres|valkey> <platform> <system-libs file>" >&2; exit 2; }
tree=$(cd -- "$1" > /dev/null && pwd -P) recipe=$2 platform=$3 libs_file=$4
fail() { echo "check-ldd: $*" >&2; exit 1; }
command -v ldd > /dev/null || fail "ldd is required"

allowed=" "
while read -r r p l f; do
  case "$r" in ''|'#'*) continue ;; esac
  [ "$r" = "$recipe" ] || continue
  # shellcheck disable=SC2254
  case "$platform" in $p) ;; *) continue ;; esac
  # ldd cannot tell which file asked for a library, so the per-file restriction is
  # check-tree.sh's job; here any allowed name passes.
  allowed="$allowed$l "
  : "$f"
done < "$libs_file"

bad=0 count=0
while IFS= read -r f; do
  [ -n "$f" ] || continue
  magic=$(head -c 4 "$f" | od -An -tx1 | tr -d ' \n')
  [ "$magic" = 7f454c46 ] || continue
  count=$((count + 1))
  rel=${f#"$tree"/}
  out=$(ldd "$f" 2>&1) || { echo "$rel: ldd failed: $out"; bad=1; continue; }
  if grep -q 'not found' <<< "$out"; then echo "$rel:"; grep 'not found' <<< "$out"; bad=1; fi
  while IFS= read -r line; do
    line=${line#"${line%%[![:space:]]*}"}
    case "$line" in
      # "statically linked" is what ldd prints for a shared library with no dependencies
      # (ICU's data library): nothing is loaded, so there is nothing to check.
      ''|linux-vdso.so.*|linux-gate.so.*|*'not found'*|'statically linked') continue ;;
      *' => '*) name=${line%% => *} path=${line#* => }; path=${path%% (*} ;;
      /*) path=${line%% (*} name=$(basename "$path") ;;
      *) echo "$rel: cannot read ldd line: $line"; bad=1; continue ;;
    esac
    real=$(readlink -f "$path")
    case "$real" in "$tree"/*) continue ;; esac
    case "$allowed" in *" $name "*) ;; *) echo "$rel: loads $name from $path, outside the tree and not allowed"; bad=1 ;; esac
  done <<< "$out"
done <<< "$(find "$tree" -type f)"
[ "$count" -gt 0 ] || fail "no ELF files found in $tree"
[ "$bad" = 0 ] || fail "$count ELF files checked; some load libraries they should not, or cannot load at all, on $(getconf GNU_LIBC_VERSION)"
echo "check-ldd: $count ELF files load only the tree and glibc on $(getconf GNU_LIBC_VERSION)"
