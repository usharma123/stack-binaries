#!/usr/bin/env bash
# The build behind build.sh: a relocatable Valkey 8 tree for the `redis` preset, packed as a
# tarball. Run build.sh, never this file: it refuses to start unless build.sh took the lock
# and started it under `env -i` (see there).
#
#   build.sh <work-dir> <out-dir>
#
# Every run is a release build from nothing: <work-dir> must be absent or empty, and its path
# must not contain whitespace. It receives the source tarball, the extracted source, the
# staging tree and the moved-tree gate. <out-dir> receives valkey-<version>-<platform>.tar.gz
# and its .sha256, written only after the archive itself is validated and has passed the gate,
# under names unique to the run, then renamed while the lock is held. There is no reuse or
# repack mode.
#
# PATH, the compiler and, on macOS, the SDK and deployment target are set explicitly below.
# make runs as `nice -n 10 make -j$JOBS` (JOBS default 2).
#
# Source: the official release tarball, pinned by SHA-256 and checked against the digest
# valkey-io/valkey-hashes publishes for it (https://github.com/valkey-io/valkey-hashes).
set -euo pipefail

case "$(uname -s)" in
  Darwin) LOCK=/private/tmp/stack-binaries.valkey.lock; owner() { stat -f %u "$1"; } ;;
  *) LOCK=/tmp/stack-binaries.valkey.lock; owner() { stat -c %u "$1"; } ;;
esac
refuse() { echo "build-body.sh: $* (run build.sh, not this file)" >&2; exit 2; }

# Started by build.sh, and nothing else: its marker (the lock's launcher file, holding the pid
# this process inherited through exec) is the first argument.
[ $# -ge 1 ] && [ "$1" = "$LOCK/launcher" ] || refuse "no launcher marker"
if [ -L "$LOCK" ] || [ ! -d "$LOCK" ] || [ "$(owner "$LOCK")" != "$(id -u)" ] \
   || [ -L "$LOCK/launcher" ] || [ ! -f "$LOCK/launcher" ] || [ "$(cat "$LOCK/launcher")" != "$$" ]; then
  refuse "the launcher marker $LOCK/launcher is not this process's"
fi
shift
# From here on this run owns the lock: the exit trap releases it, last.
# Every trap action below is guarded by a flag or name this run set when it created the thing.
own_lock=1 gate_created=0 gate_pid='' gate='' pub_tar='' pub_sum=''
cleanup() {
  local status=$?
  if [ -n "$gate_pid" ] && kill -0 "$gate_pid" 2>/dev/null; then
    kill -TERM "$gate_pid" 2>/dev/null || true
    wait "$gate_pid" 2>/dev/null || true
  fi
  if [ "$gate_created" = 1 ] && [ -d "$gate" ]; then chmod -R u+w "$gate" 2>/dev/null || true; fi
  # run-unique output names, created with noclobber, so never someone else's file
  rm -f ${pub_tar:+"$pub_tar"} ${pub_sum:+"$pub_sum"}
  if [ "$own_lock" = 1 ]; then rm -rf "$LOCK"; fi
  exit "$status"
}
trap cleanup EXIT
# A signal ends the run through the same cleanup (lock released last).
trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM

# The environment holds exactly the launcher's allowlist (bash itself adds PWD and SHLVL).
for v in $(compgen -e); do
  case "$v" in HOME|JOBS|PWD|SHLVL|OLDPWD|_) ;; *) refuse "inherited environment variable $v" ;; esac
done
echo "environment: $(compgen -e | tr '\n' ' ')"
case "${JOBS:-}" in ''|*[!0-9]*|0*) refuse "JOBS must be a positive integer, not '${JOBS:-}'" ;; esac
jobs=$JOBS
# Belt and braces: nothing below may come from the caller's environment.
unset SDKROOT DEVELOPER_DIR CONFIG_SITE MAKEFLAGS MFLAGS MAKELEVEL GNUMAKEFLAGS \
      CFLAGS CXXFLAGS CPPFLAGS LDFLAGS LIBS CC CXX CPP PKG_CONFIG PKG_CONFIG_PATH PKG_CONFIG_LIBDIR \
      CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH LD_LIBRARY_PATH LD_PRELOAD \
      DYLD_LIBRARY_PATH DYLD_FALLBACK_LIBRARY_PATH DYLD_INSERT_LIBRARIES MACOSX_DEPLOYMENT_TARGET
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C LANG=C TZ=UTC

VALKEY_VERSION=8.1.12
VALKEY_URL="https://github.com/valkey-io/valkey/archive/refs/tags/${VALKEY_VERSION}.tar.gz"
VALKEY_SHA256=675bd143a4c42022f7ce10fb012a7a61e0a70b139ff166e3e63fca2bdf05027b
HASHES_URL=https://raw.githubusercontent.com/valkey-io/valkey-hashes/main/README
# The release's publication time (2026-11-18T21:36:18Z): the server's build stamp and every
# tarball member's mtime.
SOURCE_DATE_EPOCH=1795037778

unset CDPATH
here=$(cd -- "$(dirname -- "$0")" >/dev/null && pwd -P)
reprotar=$here/../tools/reprotar.py
fail() { echo "build.sh: $*" >&2; exit 1; }
log() { printf '\n==> %s\n' "$*"; }

[ $# -eq 2 ] || { echo "usage: build.sh <work-dir> <out-dir>" >&2; exit 2; }
mkdir -p "$1" "$2"
work=$(cd -- "$1" >/dev/null && pwd -P)
out=$(cd -- "$2" >/dev/null && pwd -P)
case "$work" in *[[:space:]]*) fail "the work directory path contains whitespace: $work" ;; esac
# A release build starts from nothing. (Exclusivity is the lock's job, not this check's.)
[ -z "$(ls -A "$work")" ] || fail "the work directory $work is not empty (every build starts from nothing)"

case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) platform=macos-arm64 ;;
  Darwin-x86_64) platform=macos-x64 ;;
  Linux-x86_64) platform=linux-x64 ;;
  Linux-aarch64) platform=linux-arm64 ;;
  *) fail "unsupported host $(uname -s)-$(uname -m)" ;;
esac
name="valkey-${VALKEY_VERSION}-${platform}"
# Outputs are never overwritten: either final name already present (a published pair, or the
# checksum an interrupted publication left) stops the run before it builds anything.
for f in "$out/$name.tar.gz" "$out/$name.tar.gz.sha256"; do
  if [ -e "$f" ] || [ -L "$f" ]; then
    fail "the output $f already exists; outputs are never overwritten: remove it by hand (rm -f $f) or use another output directory"
  fi
done

# Toolchain, stated.
case "$platform" in
  macos-*)
    sdk=$(/usr/bin/xcrun --sdk macosx --show-sdk-path)
    sdk_version=$(/usr/bin/xcrun --sdk macosx --show-sdk-version)
    [ -d "$sdk" ] || fail "no macOS SDK at $sdk"
    export SDKROOT=$sdk CC=/usr/bin/clang MACOSX_DEPLOYMENT_TARGET=13.0
    cc_version=$("$CC" --version)
    toolchain="SDK $sdk_version, minimum macOS $MACOSX_DEPLOYMENT_TARGET, ${cc_version%%$'\n'*}"
    python=/usr/bin/python3 ;;
  linux-*)
    export CC=/usr/bin/gcc
    cc_version=$("$CC" --version)
    libc_version=$(ldd --version)
    toolchain="${cc_version%%$'\n'*}, ${libc_version%%$'\n'*}"
    python=/usr/bin/python3 ;;
esac
export TMPDIR=$work/tmp
mkdir -p "$TMPDIR"

sha256() {
  local d
  if command -v sha256sum >/dev/null; then d=$(sha256sum "$1" | cut -d' ' -f1); else d=$(shasum -a 256 "$1" | cut -d' ' -f1); fi
  case "$d" in *[!0-9a-f]*|'') fail "no SHA-256 for $1" ;; esac
  [ ${#d} = 64 ] || fail "'$d' is not a SHA-256"
  printf '%s\n' "$d"
}
curl_https() { curl -q -fsSL --proto '=https' --proto-redir '=https' --retry 3 "$@"; }

log "toolchain: $toolchain"

# 1. Fetch to a temporary name, check the pinned digest and the published one, rename.
log "fetching and verifying $VALKEY_URL"
src_tgz="$work/valkey-${VALKEY_VERSION}.tar.gz"
curl_https -o "$src_tgz.download" "$VALKEY_URL"
got=$(sha256 "$src_tgz.download")
[ "$got" = "$VALKEY_SHA256" ] || fail "checksum mismatch: got $got, pinned $VALKEY_SHA256"
hashes=$(curl_https "$HASHES_URL")
published=$(awk -v f="valkey-${VALKEY_VERSION}.tar.gz" '$1 == "hash" && $2 == f && $3 == "sha256" {print $4; exit}' <<< "$hashes")
[ "$published" = "$VALKEY_SHA256" ] || fail "valkey-hashes publishes '${published}' for $VALKEY_VERSION, pinned $VALKEY_SHA256"
mv "$src_tgz.download" "$src_tgz"

# 2. Extract.
src="$work/src"
mkdir -p "$src"
tar -xzf "$src_tgz" -C "$src" --strip-components=1

# 3. Build. Every option is spelled out so a changed upstream default cannot change the tree.
#    BUILD_TLS=no          Stack binds 127.0.0.1 without TLS; no OpenSSL to vendor (see README).
#    MALLOC                upstream's per-OS default, stated: jemalloc (vendored in deps/,
#                          linked statically) on Linux, libc on macOS.
#    USE_SYSTEMD=no        no libsystemd at run time; Stack supervises the process itself.
#    USE_REDIS_SYMLINKS    install redis-* names as relative links to the valkey-* binaries.
case "$platform" in
  linux-*) malloc=jemalloc ;;
  macos-*) malloc=libc ;;
esac
make_flags=(BUILD_TLS=no USE_SYSTEMD=no MALLOC="$malloc" USE_REDIS_SYMLINKS=yes V=1 CC="$CC")
# jemalloc fixes its page size when it is built. arm64 Linux kernels run 4, 16 or 64 KiB pages,
# so build for the largest: a binary built for 64 KiB pages also runs on smaller ones.
[ "$platform" = linux-arm64 ] && make_flags+=(JEMALLOC_CONFIGURE_OPTS=--with-lg-page=16)
# src/mkreleasehdr.sh stamps the binary with `git show-ref` of whatever repository encloses the
# source (sha=00000000 is right for a tarball build) and with `uname -n`-`date` unless
# SOURCE_DATE_EPOCH is set. Stop git at the work directory and pin the epoch, so no host name
# or foreign commit reaches `valkey-server --version` / INFO server. (Its dirty flag still
# reads 1: outside a repository `git diff -- ../src ../deps` falls back to --no-index.)
export GIT_CEILING_DIRECTORIES="$work" SOURCE_DATE_EPOCH
# No path of this build may reach the binaries, so two builds in different directories give
# identical files: -ffile-prefix-map rewrites __FILE__ and debug-info paths; on macOS the
# linker's debug map (N_OSO: object paths and mtimes) also feeds LC_UUID, so it is written
# relative (-oso_prefix) and with zero dates (ZERO_AR_DATE) before strip removes it. Both
# makefiles append these environment values to their own flags.
# On Linux the linker's build ID is a hash taken before strip, over debug sections that still
# name this build's directories (the vendored dependencies and the link-time optimiser's
# temporary objects are not covered by the prefix map), so it is left out.
build_env=(CFLAGS="-ffile-prefix-map=$src=." LDFLAGS="-Wl,--build-id=none")
case "$platform" in
  macos-*) build_env=(CFLAGS="-ffile-prefix-map=$src=." LDFLAGS="-Wl,-oso_prefix,$src/" ZERO_AR_DATE=1) ;;
esac
log "building (make -j$jobs, nice 10)"
(cd "$src" && env "${build_env[@]}" nice -n 10 make -j"$jobs" "${make_flags[@]}") >"$work/make.log" 2>&1 \
  || { tail -50 "$work/make.log" >&2; fail "make failed"; }

# 4. Install into a staging tree named like the tarball's top directory.
stage="$work/stage/$name"
mkdir -p "$stage"
(cd "$src" && env "${build_env[@]}" make install PREFIX="$stage" "${make_flags[@]}") >"$work/install.log" 2>&1 \
  || { tail -50 "$work/install.log" >&2; fail "make install failed"; }

# Every link must be a bare sibling name (not `.`, `..` or anything with a `/`), and following
# such names from the link's own directory must end at a regular file within a few hops
# (upstream chains redis-check-rdb -> valkey-check-rdb -> valkey-server). Stack's extractor
# refuses other links.
links=$(find "$stage" -type l)
while IFS= read -r link; do
  [ -n "$link" ] || continue
  dir=$(dirname "$link") hop=$link end=
  for _ in 1 2 3 4; do
    target=$(readlink "$hop")
    case "$target" in
      ''|.|..|*/*) fail "link $hop -> '$target' is not a sibling file name" ;;
    esac
    hop=$dir/$target
    if [ ! -L "$hop" ]; then end=$hop; break; fi
  done
  [ -n "$end" ] && [ -f "$end" ] || fail "link $link does not end at a regular file beside it"
done <<< "$links"

# The real executables: exactly these, each inspected below. "Executable" is the packer's
# predicate: any execute bit (user, group or other).
executables=$(find "$stage" -type f \( -perm -u+x -o -perm -g+x -o -perm -o+x \) | sort)
want_executables=$(printf '%s\n' "$stage/bin/valkey-benchmark" "$stage/bin/valkey-cli" "$stage/bin/valkey-server" | sort)
[ "$executables" = "$want_executables" ] || fail "unexpected executables in the tree: $executables"

# 5. Licences: Valkey's and every vendored dependency compiled into the binaries.
lic="$stage/share/licenses/valkey"
mkdir -p "$lic"
cp "$src/COPYING" "$lic/COPYING"
licenses=(COPYING)
for dep in hiredis lua hdr_histogram fpconv jemalloc; do
  [ "$dep" = jemalloc ] && [ "$malloc" != jemalloc ] && continue
  found=0
  for f in COPYING COPYING.txt COPYRIGHT LICENSE LICENSE.txt; do
    if [ -f "$src/deps/$dep/$f" ]; then cp "$src/deps/$dep/$f" "$lic/$dep-$f"; licenses+=("$dep-$f"); found=1; fi
  done
  [ "$found" = 1 ] || fail "no licence file for deps/$dep"
done
# linenoise keeps its licence in the source header only (its first comment block).
sed -n '1,/\*\//p' "$src/deps/linenoise/linenoise.c" >"$lic/linenoise-LICENSE"
licenses+=(linenoise-LICENSE)

# 6. Platform fix-ups and checks, on every real executable.
while IFS= read -r b; do
  rel=${b#"$stage"/}
  case "$platform" in
    macos-*)
      # Drop the debug map (absolute object-file paths of this build) and local symbols, then
      # sign ad hoc (arm64 kills unsigned code; strip invalidates the linker's signature).
      strip -S -x "$b"
      codesign --force -s - "$b"
      codesign --verify "$b" || fail "$rel: bad signature"
      deps=$(otool -L "$b") || fail "otool -L failed on $rel"
      deps=$(printf '%s\n' "$deps" | tail -n +2 | awk '{print $1}')
      [ -n "$deps" ] || fail "$rel: otool listed no libraries"
      while IFS= read -r d; do
        case "$d" in /usr/lib/*|/System/Library/*) ;; *) fail "$rel: non-system library $d" ;; esac
      done <<< "$deps"
      loads=$(otool -l "$b") || fail "otool -l failed on $rel"
      # A here-string, not `printf | grep -q`: under pipefail, grep -q exiting at the first
      # match can kill printf with SIGPIPE (status 141), and the `if` would skip the rejection.
      if grep -q LC_RPATH <<< "$loads"; then fail "$rel: has an LC_RPATH"; fi
      ;;
    linux-*)
      strip --strip-debug "$b"
      dyn=$(readelf -d "$b") || fail "readelf -d failed on $rel"
      needed=$(printf '%s\n' "$dyn" | awk '/\(NEEDED\)/ {print $5}' | tr -d '[]')
      [ -n "$needed" ] || fail "$rel: readelf listed no NEEDED libraries"
      while IFS= read -r n; do
        case "$n" in libc.so.*|libm.so.*|libdl.so.*|libpthread.so.*|librt.so.*|ld-linux*) ;;
          *) fail "$rel: unexpected shared library $n" ;; esac
      done <<< "$needed"
      if grep -Eq '\((RPATH|RUNPATH)\)' <<< "$dyn"; then fail "$rel: has an RPATH/RUNPATH"; fi
      notes=$(readelf -n "$b") || fail "readelf -n failed on $rel"
      if grep -q 'Build ID' <<< "$notes"; then fail "$rel: has a build ID (it depends on the build directory)"; fi
      ;;
  esac
done <<< "$executables"

# Smoke tests by every name Stack or a project runs. Output is captured first (a failing
# program fails the assignment), then matched.
v=$("$stage/bin/valkey-server" --version) || fail "valkey-server --version failed"
grep -Eq "^Valkey server v=${VALKEY_VERSION} sha=00000000:[01] " <<< "$v" || fail "unexpected version stamp: $v"
v=$("$stage/bin/redis-server" --version) || fail "redis-server --version failed"
grep -Eq "v=${VALKEY_VERSION} " <<< "$v" || fail "redis-server --version: $v"
v=$("$stage/bin/redis-cli" --version) || fail "redis-cli --version failed"
grep -Eq "^valkey-cli ${VALKEY_VERSION}" <<< "$v" || fail "redis-cli --version: $v"
v=$("$stage/bin/valkey-benchmark" --version) || fail "valkey-benchmark --version failed"
grep -Eq "${VALKEY_VERSION}" <<< "$v" || fail "valkey-benchmark --version: $v"

cat >"$stage/BUILDINFO" <<EOF
name=valkey
version=${VALKEY_VERSION}
platform=${platform}
source_url=${VALKEY_URL}
source_sha256=${VALKEY_SHA256}
make_flags=${make_flags[*]}
toolchain=${toolchain}
source_date_epoch=${SOURCE_DATE_EPOCH}
server_version=$("$stage/bin/valkey-server" --version)
EOF

# The work and output directories (host specific) may not be named anywhere in the tree.
for where in "$work" "$out"; do
  set +e; hits=$(grep -rlF -- "$where" "$stage"); rc=$?; set -e
  case $rc in 0) fail "files naming $where: $hits" ;; 1) ;; *) fail "grep failed looking for $where" ;; esac
done

# 7. Pack deterministically, twice, and require identical archives.
log "packing"
pack_dir="$work/pack"
mkdir -p "$pack_dir"
pack() {
  "$python" -I "$reprotar" pack "$work/stage" "$name" "$SOURCE_DATE_EPOCH" "$1.tar"
  gzip -n -9 -c "$1.tar" >"$1"
  rm -f "$1.tar"
}
pack "$pack_dir/first.tar.gz"
pack "$pack_dir/second.tar.gz"
cmp -s "$pack_dir/first.tar.gz" "$pack_dir/second.tar.gz" || fail "packing the same stage twice gave different archives"
tarball="$pack_dir/first.tar.gz"
rm -f "$pack_dir/second.tar.gz"

# 8. Validate the archive itself.
log "validating the archive"
req=(--require BUILDINFO)
for b in valkey-server valkey-cli valkey-benchmark; do req+=(--require "bin/$b"); done
for l in "${licenses[@]}"; do req+=(--require "share/licenses/valkey/$l"); done
"$python" -I "$reprotar" validate "$tarball" "$name" "$SOURCE_DATE_EPOCH" "${req[@]}"

# 9. Gate: the archive extracted elsewhere under another name, read-only, the build tree
#    moved away; the server started as Stack starts the preset, by its redis-server name.
log "moved-tree gate"
gate="$work/gate"
mkdir "$gate"
gate_created=1
mkdir -p "$gate/x" "$gate/moved" "$gate/data"
tar -xzf "$tarball" -C "$gate/x"
tree="$gate/moved/vk"
mv "$gate/x/$name" "$tree"
find "$tree" -type d -exec chmod 0555 {} +
find "$tree" -type f -exec chmod a-w {} +
mv "$work/stage" "$work/stage.unavailable"
port=$("$python" -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
run() { /usr/bin/env -i HOME="$gate" PATH="$tree/bin:/usr/bin:/bin" LC_ALL=C "$@"; }
/usr/bin/env -i HOME="$gate" PATH="$tree/bin:/usr/bin:/bin" LC_ALL=C \
  redis-server --bind 127.0.0.1 --port "$port" --dir "$gate/data" --appendonly yes >"$gate/server.log" 2>&1 &
gate_pid=$!
ok=0
for _ in $(seq 1 100); do
  if [ "$(run redis-cli -h 127.0.0.1 -p "$port" PING 2>/dev/null)" = PONG ]; then ok=1; break; fi
  kill -0 "$gate_pid" 2>/dev/null || { cat "$gate/server.log" >&2; fail "the server exited during start"; }
  sleep 0.1
done
[ "$ok" = 1 ] || { cat "$gate/server.log" >&2; fail "the server did not answer PING in 10 s"; }
[ "$(run redis-cli -h 127.0.0.1 -p "$port" SET gate:key "héllo")" = OK ] || fail "SET failed"
[ "$(run redis-cli -h 127.0.0.1 -p "$port" GET gate:key)" = "héllo" ] || fail "GET returned the wrong value"
info=$(run redis-cli -h 127.0.0.1 -p "$port" INFO server)
grep -q "^valkey_version:${VALKEY_VERSION}" <<< "$info" || fail "INFO server does not report Valkey ${VALKEY_VERSION}"
kill -TERM "$gate_pid"
set +e; wait "$gate_pid"; server_status=$?; set -e
gate_pid=''
[ "$server_status" = 0 ] || { cat "$gate/server.log" >&2; fail "the server exited with status $server_status"; }
grep -q "ready to exit, bye bye" "$gate/server.log" || fail "the server did not shut down cleanly"
mv "$work/stage.unavailable" "$work/stage"
chmod -R u+w "$gate"
rm -rf "$gate"
gate_created=0
echo "gate passed: redis-server and redis-cli by name from $tree"

# 10. Publish. publish <archive>: <archive> and its checksum into $out as $name.tar.gz and
#     $name.tar.gz.sha256, never overwriting. Each is first written under a name unique to this
#     run (created with noclobber; the exit trap removes it), then linked to its final name with
#     os.link (final_link), which refuses an existing name atomically, and the run-unique name
#     removed. The
#     checksum goes first and the archive last, so an archive's presence implies its
#     checksum's: an interrupted run leaves at most a checksum without an archive, which the
#     next run reports as an existing output to remove by hand.
log "publishing"
# final_link <file> <final name>: a hard link with Python's os.link, which fails when the final
# name exists in any form (file, directory, link), where `ln` would put the link inside a
# directory found there.
final_link() {
  "$python" -I -c 'import os, sys; os.link(sys.argv[1], sys.argv[2])' "$1" "$2"
}
publish() {
  local src=$1 run_id digest
  run_id=$$.$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
  # Each run-unique name is tracked for the exit trap before it is created, so a signal can
  # never leave a created file untracked; if creation fails (the name exists: not ours), the
  # tracking is dropped before failing.
  pub_tar="$out/.$name.tar.gz.$run_id"
  if ! (set -C; : >"$pub_tar"); then pub_tar=''; fail "cannot create $out/.$name.tar.gz.$run_id"; fi
  pub_sum="$out/.$name.tar.gz.sha256.$run_id"
  if ! (set -C; : >"$pub_sum"); then pub_sum=''; fail "cannot create $out/.$name.tar.gz.sha256.$run_id"; fi
  cp "$src" "$pub_tar"
  cmp -s "$src" "$pub_tar" || fail "copying the archive into $out changed it"
  digest=$(sha256 "$pub_tar")
  printf '%s  %s\n' "$digest" "$name.tar.gz" >"$pub_sum"
  final_link "$pub_sum" "$out/$name.tar.gz.sha256" || fail "$out/$name.tar.gz.sha256 exists; outputs are never overwritten"
  final_link "$pub_tar" "$out/$name.tar.gz" || fail "$out/$name.tar.gz exists; outputs are never overwritten"
  rm -f "$pub_sum" "$pub_tar"
  pub_tar='' pub_sum=''
}
publish "$tarball"
rm -f "$tarball"
ls -l "$out/$name.tar.gz"
cat "$out/$name.tar.gz.sha256"
