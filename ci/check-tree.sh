#!/bin/bash
# Static checks on an unpacked tree, run on a clean runner (no build tools beyond the OS's own
# readelf/otool). Fails when any binary loads a library from outside the tree that
# ci/system-libs.txt does not allow for that recipe, platform and file.
#
#   check-tree.sh <tree> <postgres|valkey> <platform> <system-libs file>
#
# Linux: every ELF file's NEEDED entries either resolve inside the tree through its DT_RUNPATH
# (only $ORIGIN-relative entries allowed; no DT_RPATH) or are allowed system libraries; the
# glibc symbol versions it requires are at most $GLIBC_MAX (default 2.28); no libstdc++ or
# libgcc_s versions are required at all. The highest glibc version found is printed.
# macOS: every Mach-O file's load commands are @rpath/@loader_path references that resolve
# inside the tree through @loader_path-relative LC_RPATHs, or allowed system libraries; its
# minimum macOS (minos) is at most $MACOS_MINOS_MAX (default 13.0); its signature verifies.
set -euo pipefail
[ $# -eq 4 ] || { echo "usage: $0 <tree> <postgres|valkey> <platform> <system-libs file>" >&2; exit 2; }
tree=$(cd -- "$1" > /dev/null && pwd -P) recipe=$2 platform=$3 libs_file=$4
GLIBC_MAX=${GLIBC_MAX:-2.28}
MACOS_MINOS_MAX=${MACOS_MINOS_MAX:-13.0}
fail() { echo "check-tree: $*" >&2; exit 1; }

allow_lib=() allow_files=()
while read -r r p l f; do
  case "$r" in ''|'#'*) continue ;; esac
  [ "$r" = "$recipe" ] || continue
  # shellcheck disable=SC2254  # $p is a glob from the allowlist
  case "$platform" in $p) ;; *) continue ;; esac
  allow_lib+=("$l") allow_files+=("$f")
done < "$libs_file"
[ ${#allow_lib[@]} -gt 0 ] || fail "no allowlist rows for $recipe $platform in $libs_file"

# allowed <library> <file relative to the tree>
allowed() {
  local i
  for ((i = 0; i < ${#allow_lib[@]}; i++)); do
    if [ "${allow_lib[$i]}" = "$1" ]; then
      # shellcheck disable=SC2254
      case "$2" in ${allow_files[$i]}) return 0 ;; esac
    fi
  done
  return 1
}
# version_le <a> <b>: a <= b in version order
version_le() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$1" ]; }
inside() { case "$1" in "$tree"/*) return 0 ;; *) return 1 ;; esac; }

bad=0 count=0
case "$platform" in
  linux-*)
    command -v readelf > /dev/null || fail "readelf is required"
    max_glibc=0 max_glibc_file=
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      magic=$(head -c 4 "$f" | od -An -tx1 | tr -d ' \n')
      [ "$magic" = 7f454c46 ] || continue
      count=$((count + 1))
      rel=${f#"$tree"/}
      dir=$(dirname "$f")
      dyn=$(readelf -d -W "$f") || fail "readelf -d failed on $rel"
      if grep -q '(RPATH)' <<< "$dyn"; then echo "$rel: has a DT_RPATH"; bad=1; fi
      runpaths=$(sed -n 's/.*(RUNPATH).*\[\(.*\)\]$/\1/p' <<< "$dyn" | tr ':' '\n')
      while IFS= read -r rp; do
        [ -n "$rp" ] || continue
        # shellcheck disable=SC2016  # literal $ORIGIN
        case "$rp" in '$ORIGIN'|'$ORIGIN/'*) ;; *) echo "$rel: runpath $rp is not relative to the file"; bad=1 ;; esac
      done <<< "$runpaths"
      needed=$(sed -n 's/.*(NEEDED).*\[\(.*\)\]$/\1/p' <<< "$dyn")
      while IFS= read -r n; do
        [ -n "$n" ] || continue
        target=
        while IFS= read -r rp; do
          [ -n "$rp" ] || continue
          candidate="$dir${rp#\$ORIGIN}/$n"
          if [ -f "$candidate" ]; then target=$(readlink -f "$candidate"); break; fi
        done <<< "$runpaths"
        if [ -n "$target" ]; then
          inside "$target" || { echo "$rel: $n resolves outside the tree ($target)"; bad=1; }
        elif ! allowed "$n" "$rel"; then
          echo "$rel: needs $n, which is neither in the tree nor an allowed system library"; bad=1
        fi
      done <<< "$needed"
      vers=$(readelf -V -W "$f") || fail "readelf -V failed on $rel"
      if grep -Eq 'Name: (GLIBCXX|CXXABI|GCC)_' <<< "$vers"; then
        echo "$rel: requires the system C++ runtime or libgcc_s: $(grep -Eo 'Name: (GLIBCXX|CXXABI|GCC)_[0-9.]+' <<< "$vers" | sort -u | tr '\n' ' ')"; bad=1
      fi
      # (one version token per line; a file needing no glibc version yields none)
      # shellcheck disable=SC2013
      for v in $(grep -Eo 'Name: GLIBC_[0-9.]+' <<< "$vers" | sed 's/Name: GLIBC_//' | sort -u); do
        if ! version_le "$v" "$GLIBC_MAX"; then echo "$rel: requires GLIBC_$v (newer than $GLIBC_MAX)"; bad=1; fi
        if ! version_le "$v" "$max_glibc"; then max_glibc=$v max_glibc_file=$rel; fi
      done
    done <<< "$(find "$tree" -type f)"
    echo "check-tree: $count ELF files; highest glibc symbol version required: GLIBC_$max_glibc ($max_glibc_file); limit GLIBC_$GLIBC_MAX"
    ;;
  macos-*)
    max_minos=0
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      kind=$(file -b "$f")
      case "$kind" in Mach-O*) ;; *) continue ;; esac
      count=$((count + 1))
      rel=${f#"$tree"/}
      dir=$(dirname "$f")
      links=$(otool -L "$f") || fail "otool -L failed on $rel"
      loads=$(otool -l "$f") || fail "otool -l failed on $rel"
      rpaths=$(awk '/cmd LC_RPATH/{getline; getline; print $2}' <<< "$loads")
      for rp in $rpaths; do
        case "$rp" in @loader_path|@loader_path/*) ;; *) echo "$rel: LC_RPATH $rp is not relative to the file"; bad=1 ;; esac
      done
      deps=$(tail -n +2 <<< "$links" | awk '{print $1}')
      [ -n "$deps" ] || { echo "$rel: otool listed no libraries"; bad=1; }
      while IFS= read -r d; do
        [ -n "$d" ] || continue
        target=
        case "$d" in
          @loader_path/*) target="$dir/${d#@loader_path/}" ;;
          @rpath/*)
            for rp in $rpaths; do
              candidate="$dir${rp#@loader_path}/${d#@rpath/}"
              if [ -f "$candidate" ]; then target=$candidate; break; fi
            done ;;
        esac
        if [ -n "$target" ]; then
          [ -f "$target" ] || { echo "$rel: $d does not resolve"; bad=1; continue; }
          real=$(/usr/bin/python3 -I -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$target")
          inside "$real" || { echo "$rel: $d resolves outside the tree ($real)"; bad=1; }
        else
          case "$d" in @*) echo "$rel: $d does not resolve inside the tree"; bad=1; continue ;; esac
          allowed "$d" "$rel" || { echo "$rel: links $d, which is not an allowed system library"; bad=1; }
        fi
      done <<< "$deps"
      minos=$(awk '/cmd LC_BUILD_VERSION/{f=1} f && $1 == "minos" {print $2; exit}' <<< "$loads")
      [ -n "$minos" ] || minos=$(awk '/cmd LC_VERSION_MIN_MACOSX/{getline; getline; print $2; exit}' <<< "$loads")
      [ -n "$minos" ] || { echo "$rel: no minimum macOS version recorded"; bad=1; minos=0; }
      if ! version_le "$minos" "$MACOS_MINOS_MAX"; then echo "$rel: minimum macOS $minos (newer than $MACOS_MINOS_MAX)"; bad=1; fi
      if ! version_le "$minos" "$max_minos"; then max_minos=$minos; fi
      codesign --verify "$f" 2> /dev/null || { echo "$rel: signature does not verify"; bad=1; }
    done <<< "$(find "$tree" -type f)"
    echo "check-tree: $count Mach-O files; highest minimum macOS: $max_minos; limit $MACOS_MINOS_MAX"
    ;;
  *) fail "unknown platform $platform" ;;
esac
[ "$count" -gt 0 ] || fail "no binaries found in $tree"
[ "$bad" = 0 ] || fail "the tree links outside itself or needs a newer system than allowed"
echo "check-tree: $recipe $platform passed"
