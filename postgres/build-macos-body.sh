#!/bin/bash
# Draft: the build behind build-macos.sh. Builds a relocatable PostgreSQL tree for macOS
# (arm64 or x86_64) from the official source tarballs pinned in versions.env, and packs it as
# postgresql-<ver>-macos-<arch>.tar.gz. Run build-macos.sh, never this file: it refuses to
# start unless build-macos.sh took the lock and started it under `env -i` (see there).
#
#   build-macos.sh <work dir> <output dir>
#
# Every run is a release build from nothing: <work dir> must be absent or empty, and its path
# must not contain whitespace. It receives the downloads and the moved-tree gate. Compilation
# happens in a fixed build root, /private/tmp/stack-binaries/<name>, which must not exist
# either (nor its gate-time name <name>.unavailable). The absolute prefix PostgreSQL and
# OpenSSL compile into their binaries (pg_config, ENGINESDIR, ...) is therefore the same on
# every machine. The build root is removed on exit (KEEP_BUILD_ROOT=1 keeps it for debugging;
# such a run still packs only what it just built, and the next run refuses until it is
# removed). Leftovers are never removed automatically: the error prints the command.
# There is no reuse or repack mode.
#
# PATH, the compiler, the SDK and the deployment target are set explicitly below.
# Parallelism is JOBS (default 2) under `nice -n 10`.
#
# Dependency strategy (see README.md):
#   ICU 78.x      built from source, shipped as three dylibs in lib/ (@rpath)
#   OpenSSL 3.x   built from source, shipped as two dylibs in lib/ (@rpath). Not static:
#                 libpq's build refuses a libpq that references atexit/pthread_exit, which
#                 static libcrypto brings in (init.c, thread_posix.c)
#   lz4, zstd     built from source, linked statically
#   zlib, libedit, libxml2, libxslt, libc++, uuid
#                 the macOS SDK's system libraries (/usr/lib), which every Mac has
#   GSSAPI, LDAP, NLS, tcl/perl/python PLs   dropped
set -euo pipefail

LOCK=/private/tmp/stack-binaries.postgres-${PG_MAJOR:-17}.lock
refuse() { echo "build-macos-body: $* (run build-macos.sh, not this file)" >&2; exit 2; }

# Started by build-macos.sh, and nothing else: its marker (the lock's launcher file, holding
# the pid this process inherited through exec) is the first argument.
[ $# -ge 1 ] && [ "$1" = "$LOCK/launcher" ] || refuse "no launcher marker"
if [ -L "$LOCK" ] || [ ! -d "$LOCK" ] || [ "$(stat -f %u "$LOCK")" != "$(id -u)" ] \
   || [ -L "$LOCK/launcher" ] || [ ! -f "$LOCK/launcher" ] || [ "$(cat "$LOCK/launcher")" != "$$" ]; then
  refuse "the launcher marker $LOCK/launcher is not this process's"
fi
shift
# From here on this run owns the lock: the exit trap releases it, last.
# Every trap action below is guarded by a flag or name this run set when it created the thing.
own_lock=1 root_created=0 gate_created=0 gate_pid='' GATE='' ROOT='' pub_tar='' pub_sum=''
cleanup() {
  local status=$?
  if [ -n "$gate_pid" ] && kill -0 "$gate_pid" 2>/dev/null; then
    kill -INT "$gate_pid" 2>/dev/null || true
    wait "$gate_pid" 2>/dev/null || true
  fi
  if [ "$gate_created" = 1 ] && [ -d "$GATE" ]; then chmod -R u+w "$GATE" 2>/dev/null || true; fi
  # Only what this run created: its build root (renamed during the gate) and its unpublished
  # output names (created with noclobber, so never someone else's file).
  if [ "$root_created" = 1 ]; then
    if [ -d "$ROOT.unavailable" ] && [ ! -e "$ROOT" ]; then mv "$ROOT.unavailable" "$ROOT"; fi
    if [ "${KEEP_BUILD_ROOT:-0}" != 1 ]; then rm -rf "$ROOT"; else echo "kept $ROOT (remove it before the next build)"; fi
  fi
  rm -f ${pub_tar:+"$pub_tar"} ${pub_sum:+"$pub_sum"}
  if [ "$own_lock" = 1 ]; then rm -rf "$LOCK"; fi
  exit "$status"
}
trap cleanup EXIT
# A signal ends the run through the same cleanup (lock released last).
trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM

# The environment holds exactly the launcher's allowlist (bash itself adds PWD and SHLVL).
for v in $(compgen -e); do
  case "$v" in HOME|JOBS|KEEP_BUILD_ROOT|PG_MAJOR|PWD|SHLVL|OLDPWD|_) ;; *) refuse "inherited environment variable $v" ;; esac
done
echo "environment: $(compgen -e | tr '\n' ' ')"
case "${JOBS:-}" in ''|*[!0-9]*|0*) refuse "JOBS must be a positive integer, not '${JOBS:-}'" ;; esac
case "${PG_MAJOR:-}" in ''|*[!0-9]*) refuse "PG_MAJOR must be a PostgreSQL major, not '${PG_MAJOR:-}'" ;; esac
case "${KEEP_BUILD_ROOT:-}" in 0|1) ;; *) refuse "KEEP_BUILD_ROOT must be 0 or 1" ;; esac
# Belt and braces: nothing below may come from the caller's environment.
unset SDKROOT DEVELOPER_DIR CONFIG_SITE MAKEFLAGS MFLAGS MAKELEVEL GNUMAKEFLAGS \
      CFLAGS CXXFLAGS CPPFLAGS LDFLAGS LIBS CC CXX CPP PKG_CONFIG PKG_CONFIG_PATH PKG_CONFIG_LIBDIR \
      CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH OBJC_INCLUDE_PATH LIBRARY_PATH \
      DYLD_LIBRARY_PATH DYLD_FALLBACK_LIBRARY_PATH DYLD_INSERT_LIBRARIES MACOSX_DEPLOYMENT_TARGET
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C LANG=C TZ=UTC

unset CDPATH
here=$(cd -- "$(dirname -- "$0")" > /dev/null && pwd -P)
reprotar=$here/../tools/reprotar.py
# shellcheck source=versions.env
. "$here/versions.env"
[ -f "$here/$PG_MAJOR.env" ] || refuse "no recipe for PostgreSQL $PG_MAJOR"
. "$here/$PG_MAJOR.env"
# Exported so OpenSSL's build information ("built on: ...") carries the pinned date, not the
# clock: with it, two builds of this script give byte-identical tarballs.
export SOURCE_DATE_EPOCH

fail() { echo "build-macos: $*" >&2; exit 1; }
log() { printf '\n==> %s\n' "$*"; }

[ $# -eq 2 ] || { echo "usage: $0 <work dir> <output dir>" >&2; exit 2; }
mkdir -p "$1" "$2"
WORK=$(cd -- "$1" > /dev/null && pwd -P)
OUT=$(cd -- "$2" > /dev/null && pwd -P)
case "$WORK" in *[[:space:]]*) fail "the work directory path contains whitespace: $WORK" ;; esac
[ -z "$(ls -A "$WORK")" ] || fail "the work directory $WORK is not empty (every build starts from nothing)"

case "$(uname -m)" in
  arm64) ARCH=arm64; OSSL_TARGET=darwin64-arm64-cc ;;
  x86_64) ARCH=x64; OSSL_TARGET=darwin64-x86_64-cc ;;
  *) fail "unsupported arch $(uname -m)" ;;
esac
PG_RELEASE=$PG_VERSION${PG_REVISION:+-$PG_REVISION}
NAME=postgresql-$PG_RELEASE-macos-$ARCH
# Outputs are never overwritten: either final name already present (a published pair, or the
# checksum an interrupted publication left) stops the run before it builds anything.
for f in "$OUT/$NAME.tar.gz" "$OUT/$NAME.tar.gz.sha256"; do
  if [ -e "$f" ] || [ -L "$f" ]; then
    fail "the output $f already exists; outputs are never overwritten: remove it by hand (rm -f $f) or use another output directory"
  fi
done

# Toolchain, stated.
SDK=$(/usr/bin/xcrun --sdk macosx --show-sdk-path)
SDK_VERSION=$(/usr/bin/xcrun --sdk macosx --show-sdk-version)
[ -d "$SDK" ] || fail "no macOS SDK at $SDK"
export SDKROOT=$SDK CC=/usr/bin/clang CXX=/usr/bin/clang++ MACOSX_DEPLOYMENT_TARGET=11.0
CLANG_VERSION=$("$CC" --version)
CLANG_VERSION=${CLANG_VERSION%%$'\n'*}
MAKE="nice -n 10 make -j$JOBS"

# Fixed build root (see the header).
BUILD_PARENT=/private/tmp/stack-binaries
ROOT=$BUILD_PARENT/$NAME
mkdir -m 0700 "$BUILD_PARENT" 2>/dev/null || [ -d "$BUILD_PARENT" ] || fail "cannot create $BUILD_PARENT"
[ ! -L "$BUILD_PARENT" ] && [ "$(stat -f %u "$BUILD_PARENT")" = "$(id -u)" ] \
  || fail "$BUILD_PARENT is not a directory owned by this user"
case "$(stat -f %Sp "$BUILD_PARENT")" in d????-??-?) ;; *) fail "$BUILD_PARENT is writable by others" ;; esac
# The lock makes this run the only Postgres build; anything here is a leftover of an earlier
# run, which the user removes by hand.
for left in "$ROOT" "$ROOT.unavailable"; do
  if [ -e "$left" ] || [ -L "$left" ]; then fail "$left is left over from an earlier run; remove it by hand: rm -rf $left"; fi
done
mkdir "$ROOT"
root_created=1
SRC=$ROOT/src
DEPS=$ROOT/deps
# The prefix contains "postgresql", so Postgres installs its modules in lib/ and its data in
# share/ directly (no lib/postgresql, share/postgresql), the layout the conda build has.
STAGE=$ROOT/stage/$NAME
DL=$WORK/dl
GATE=$WORK/gate
export TMPDIR=$WORK/tmp
mkdir -p "$SRC" "$DEPS" "$DL" "$TMPDIR"

curl_https() { curl -q -fsSL --proto '=https' --proto-redir '=https' --retry 3 "$@"; }

# fetch <url> <algo 256|512> <pinned digest> <published-digest url>: download to a temporary
# name, check the pinned digest and the digest upstream publishes now, then rename. An empty
# published-digest URL (pgvector) checks the pin only.
fetch() {
  local url=$1 algo=$2 want=$3 sums_url=$4 base file got sums published
  base=$(basename "$url")
  file=$DL/$base
  curl_https -o "$file.download" "$url"
  got=$(shasum -a "$algo" "$file.download" | cut -d' ' -f1)
  [ "$got" = "$want" ] || fail "digest mismatch for $base: $got, pinned $want"
  if [ -z "$sums_url" ]; then
    mv "$file.download" "$file"
    echo "verified sha$algo $base $want (pinned digest; upstream publishes none)"
    return 0
  fi
  sums=$(curl_https "$sums_url")
  published=$(awk -v f="$base" '{n=$2; sub(/^\*/, "", n)} n == f {print $1; exit}' <<< "$sums")
  [ "$published" = "$want" ] || fail "published digest for $base is '${published}', pinned $want"
  mv "$file.download" "$file"
  echo "verified sha$algo $base $want"
}

unpack() { rm -rf "${SRC:?}/${2:?}"; mkdir -p "$SRC/$2"; tar -xf "$1" -C "$SRC/$2" --strip-components=1; }

log "toolchain"
echo "$CLANG_VERSION; SDK $SDK_VERSION ($SDK); minimum macOS $MACOSX_DEPLOYMENT_TARGET; build root $ROOT"

log "downloading and verifying sources"
fetch "$PG_URL" 256 "$PG_SHA256" "$PG_SHA256_URL"
fetch "$ICU_URL" 512 "$ICU_SHA512" "$ICU_SHA512_URL"
fetch "$OPENSSL_URL" 256 "$OPENSSL_SHA256" "$OPENSSL_SHA256_URL"
fetch "$LZ4_URL" 256 "$LZ4_SHA256" "$LZ4_SHA256_URL"
fetch "$ZSTD_URL" 256 "$ZSTD_SHA256" "$ZSTD_SHA256_URL"
fetch "$PGVECTOR_URL" 256 "$PGVECTOR_SHA256" ""
[ "${ICU_VERSION%%.*}" = "$ICU_REQUIRED_MAJOR" ] || fail "ICU $ICU_VERSION is not major $ICU_REQUIRED_MAJOR (see versions.env)"

DEP_CFLAGS="-O2 -fPIC -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"

log "zstd $ZSTD_VERSION (static)"
unpack "$DL/$(basename "$ZSTD_URL")" zstd
CFLAGS="$DEP_CFLAGS" $MAKE -C "$SRC/zstd/lib" libzstd.a-mt
make -C "$SRC/zstd/lib" install-static install-includes PREFIX="$DEPS"

log "lz4 $LZ4_VERSION (static)"
unpack "$DL/$(basename "$LZ4_URL")" lz4
CFLAGS="$DEP_CFLAGS" $MAKE -C "$SRC/lz4/lib" liblz4.a
make -C "$SRC/lz4/lib" install PREFIX="$DEPS" BUILD_SHARED=no

log "OpenSSL $OPENSSL_VERSION (shared, vendored)"
unpack "$DL/$(basename "$OPENSSL_URL")" openssl
# openssldir is only where OpenSSL looks for openssl.cnf and CA files at run time; Postgres
# uses neither unless ssl is configured, and then ssl_*_file name them explicitly.
(cd "$SRC/openssl" && ./Configure "$OSSL_TARGET" shared no-tests no-docs no-module \
    --prefix="$DEPS" --libdir=lib --openssldir=/private/etc/ssl \
    -mmacosx-version-min="$MACOSX_DEPLOYMENT_TARGET")
$MAKE -C "$SRC/openssl" build_libs
make -C "$SRC/openssl" install_dev
rm -f "$DEPS"/lib/libssl.a "$DEPS"/lib/libcrypto.a

log "ICU $ICU_VERSION (shared, vendored)"
unpack "$DL/$(basename "$ICU_URL")" icu
(cd "$SRC/icu/source" && CFLAGS="$DEP_CFLAGS" CXXFLAGS="$DEP_CFLAGS -std=c++17" \
    ./runConfigureICU MacOSX --prefix="$DEPS" --enable-release --disable-debug \
    --disable-samples --disable-tests --disable-extras --disable-icuio --disable-layoutex)
$MAKE -C "$SRC/icu/source"
make -C "$SRC/icu/source" install
icu_major=${ICU_VERSION%%.*}

log "PostgreSQL $PG_VERSION"
unpack "$DL/$(basename "$PG_URL")" postgres
(cd "$SRC/postgres" && ./configure \
    --prefix="$STAGE" \
    --with-icu --with-openssl --with-lz4 --with-zstd --with-uuid=e2fs \
    --with-libxml --with-libxslt --with-libedit-preferred \
    --without-gssapi --without-ldap --disable-nls --disable-rpath \
    CC="$CC" \
    CFLAGS="-O2 -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" \
    CPPFLAGS="-I$DEPS/include" \
    LDFLAGS="-L$DEPS/lib -Wl,-headerpad_max_install_names" \
    ICU_CFLAGS="-I$DEPS/include" ICU_LIBS="-L$DEPS/lib -licui18n -licuuc -licudata" \
    LZ4_CFLAGS="-I$DEPS/include" LZ4_LIBS="$DEPS/lib/liblz4.a" \
    ZSTD_CFLAGS="-I$DEPS/include" ZSTD_LIBS="$DEPS/lib/libzstd.a" \
    XML2_CFLAGS="-I$SDK/usr/include/libxml2" XML2_LIBS="-lxml2")
$MAKE -C "$SRC/postgres" world-bin
make -C "$SRC/postgres" install-world-bin

log "pgvector $PGVECTOR_VERSION"
unpack "$DL/$(basename "$PGVECTOR_URL")" pgvector
# OPTFLAGS is empty so that no option can name the build machine's own processor.
$MAKE -C "$SRC/pgvector" OPTFLAGS= PG_CONFIG="$STAGE/bin/pg_config"
make -C "$SRC/pgvector" install OPTFLAGS= PG_CONFIG="$STAGE/bin/pg_config"

log "making the tree relocatable"
cp "$DEPS/lib/libicudata.$icu_major.dylib" "$DEPS/lib/libicuuc.$icu_major.dylib" \
   "$DEPS/lib/libicui18n.$icu_major.dylib" "$DEPS/lib/libssl.3.dylib" "$DEPS/lib/libcrypto.3.dylib" \
   "$STAGE/lib/"
# Static archives and pkg-config files name the build prefix and are not needed to run.
rm -rf "$STAGE"/lib/*.a "$STAGE/lib/pkgconfig"

# Licence notices of PostgreSQL and of every dependency shipped in or linked into the tree.
LICENSES="postgresql/COPYRIGHT icu/LICENSE openssl/LICENSE.txt lz4/LICENSE zstd/LICENSE zstd/COPYING pgvector/LICENSE postgresql/NOTICES snowball/COPYING icu/NOTICES openssl/NOTICES zstd/NOTICES"
lic=$STAGE/share/licenses
mkdir -p "$lic/postgresql" "$lic/snowball" "$lic/icu" "$lic/openssl" "$lic/lz4" "$lic/zstd" "$lic/pgvector"
cp "$SRC/postgres/COPYRIGHT" "$lic/postgresql/COPYRIGHT"
cp "$SRC/icu/LICENSE" "$lic/icu/LICENSE"
cp "$SRC/openssl/LICENSE.txt" "$lic/openssl/LICENSE.txt"
cp "$SRC/lz4/lib/LICENSE" "$lic/lz4/LICENSE"          # the library's (BSD-2-Clause)
cp "$SRC/zstd/LICENSE" "$lic/zstd/LICENSE"            # BSD-3-Clause ...
cp "$SRC/zstd/COPYING" "$lic/zstd/COPYING"            # ... or GPLv2, at the user's choice
cp "$SRC/pgvector/LICENSE" "$lic/pgvector/LICENSE"
# The stemmers in PostgreSQL's sources. A major that vendors a later Snowball has its own copy.
snowball=$here/snowball-COPYING-$PG_MAJOR
[ -f "$snowball" ] || snowball=$here/snowball-COPYING
cp "$snowball" "$lic/snowball/COPYING"
# The notices that exist only as comments in the sources.
notices() { local to=$1; shift; (cd "$SRC" && /usr/bin/python3 -I "$here/../tools/notices.py" "$@") > "$lic/$to/NOTICES"; }
notices postgresql postgres/src postgres/contrib
notices icu icu/source/common icu/source/i18n
notices openssl openssl/crypto openssl/ssl openssl/providers openssl/include
notices zstd zstd/lib

all_files=$(find "$STAGE/bin" "$STAGE/lib" -type f)
machos=()
while IFS= read -r f; do
  kind=$(file -b "$f")
  case "$kind" in Mach-O*) machos+=("$f") ;; esac
done <<< "$all_files"
[ ${#machos[@]} -gt 40 ] || fail "found only ${#machos[@]} Mach-O files in $STAGE"

for f in "${machos[@]}"; do
  chmod u+w "$f"
  # The rpath leads from the file's own directory to lib/: @loader_path in lib/,
  # @loader_path/../lib in bin/, deeper for pgxs's test programs (lib/pgxs/src/test/...).
  dir_rel=$(dirname "${f#"$STAGE"/}")
  if [ "$dir_rel" = lib ]; then
    rpath=@loader_path
  else
    ups=$(printf '%s\n' "$dir_rel" | awk -F/ '{for (i = 0; i < NF; i++) printf "../"}')
    rpath=@loader_path/${ups}lib
  fi
  args=()
  kind=$(file -b "$f")
  case "$kind" in *"dynamically linked shared library"*) args+=(-id "@rpath/$(basename "$f")") ;; esac
  # Every reference into the build (the staged libdir, the dependency prefix, or a bare name
  # as ICU records its own libraries) becomes @rpath/<name>; system libraries (/usr/lib,
  # /System) are left as they are.
  links=$(otool -L "$f")
  while read -r dep; do
    case "$dep" in
      "$STAGE"/*|"$DEPS"/*|[!/@]*) args+=(-change "$dep" "@rpath/$(basename "$dep")") ;;
    esac
  done < <(printf '%s\n' "$links" | tail -n +2 | awk '{print $1}')
  loads=$(otool -l "$f")
  have=0
  while read -r rp; do
    [ -n "$rp" ] || continue
    if [ "$rp" = "$rpath" ]; then have=1; else args+=(-delete_rpath "$rp"); fi
  done < <(printf '%s\n' "$loads" | awk '/LC_RPATH/{getline; getline; print $2}')
  [ "$have" = 1 ] || args+=(-add_rpath "$rpath")
  # (bash 3.2, which macOS ships, calls an empty array unbound under set -u)
  if [ ${#args[@]} -gt 0 ]; then install_name_tool "${args[@]}" "$f"; fi
  # -S drops the debug map (object file paths of the build), -x local symbols; global
  # symbols stay, as extension modules resolve the server's through them.
  strip -S -x "$f"
  # install_name_tool and strip invalidate the ad-hoc signature arm64 requires.
  codesign --force --sign - "$f"
done

log "checking the tree"
bad=0
# resolve <file> <load path>: print the file a load command names, if it is inside the tree.
resolve() {
  local f=$1 dep=$2 dir name rp candidate
  dir=$(dirname "$f")
  case "$dep" in
    @loader_path/*) candidate="$dir/${dep#@loader_path/}"; if [ -f "$candidate" ]; then echo "$candidate"; fi ;;
    @rpath/*)
      name=${dep#@rpath/}
      for rp in $3; do
        case "$rp" in @loader_path*) candidate="$dir${rp#@loader_path}/$name" ;; *) continue ;; esac
        if [ -f "$candidate" ]; then echo "$candidate"; return 0; fi
      done ;;
  esac
  return 0
}
stage_real=$(cd "$STAGE" && pwd -P)
for f in "${machos[@]}"; do
  rel=${f#"$STAGE"/}
  links=$(otool -L "$f") || fail "otool -L failed on $rel"
  loads=$(otool -l "$f") || fail "otool -l failed on $rel"
  rpaths=$(printf '%s\n' "$loads" | awk '/LC_RPATH/{getline; getline; print $2}')
  for rp in $rpaths; do
    case "$rp" in @loader_path|@loader_path/*) ;; *) echo "$rel: rpath $rp is not relative to the file"; bad=1 ;; esac
  done
  kind=$(file -b "$f")
  case "$kind" in *"dynamically linked shared library"*)
    id=$(otool -D "$f" | tail -n +2) || fail "otool -D failed on $rel"
    [ "$id" = "@rpath/$(basename "$f")" ] || { echo "$rel: install name $id"; bad=1; } ;;
  esac
  deps=$(printf '%s\n' "$links" | tail -n +2 | awk '{print $1}')
  [ -n "$deps" ] || { echo "$rel: no load commands read"; bad=1; }
  while read -r dep; do
    case "$dep" in
      /usr/lib/*|/System/Library/*) ;;          # the OS (dyld shared cache)
      @rpath/*|@loader_path/*)
        target=$(resolve "$f" "$dep" "$rpaths")
        if [ -z "$target" ]; then echo "$rel: $dep does not resolve inside the tree"; bad=1; continue; fi
        # Every symlink on the way, the last component's included.
        target_real=$(/usr/bin/python3 -I -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$target") \
          || fail "realpath failed on $target"
        case "$target_real" in "$stage_real"/*) ;; *) echo "$rel: $dep resolves outside the tree"; bad=1 ;; esac ;;
      *) echo "$rel: reference outside the tree: $dep"; bad=1 ;;
    esac
  done <<< "$deps"
  codesign --verify "$f" || { echo "$rel: bad signature"; bad=1; }
done
[ "$bad" = 0 ] || fail "the tree is not relocatable"

# The work and output directories (host specific) may not be named anywhere in the tree;
# the fixed build root may, as it is the same on every machine.
for where in "$WORK" "$OUT"; do
  set +e; hits=$(grep -rlF -- "$where" "$STAGE"); rc=$?; set -e
  case $rc in
    0) fail "files naming $where: $hits" ;;
    1) ;;
    *) fail "grep failed while looking for $where" ;;
  esac
done

configure_line=$("$STAGE/bin/pg_config" --configure)
cat > "$STAGE/BUILD-INFO.txt" <<EOF
postgresql $PG_RELEASE built by postgres/build-macos.sh
platform macos-$ARCH, minimum macOS $MACOSX_DEPLOYMENT_TARGET, SDK $SDK_VERSION, $CLANG_VERSION
build root $ROOT (compiled-in anchor only; the tree locates itself at run time)
source $PG_URL sha256 $PG_SHA256
pgvector $PGVECTOR_VERSION, source $PGVECTOR_URL sha256 $PGVECTOR_SHA256
icu $ICU_VERSION (vendored dylibs, collator $ICU_COLLATOR_VERSION), openssl $OPENSSL_VERSION (vendored dylibs), lz4 $LZ4_VERSION (static), zstd $ZSTD_VERSION (static)
system: zlib, libedit, libxml2, libxslt, libc++, uuid (libSystem)
configure: $configure_line
EOF

log "packing"
PACK=$WORK/pack
mkdir -p "$PACK"
pack() {
  /usr/bin/python3 -I "$reprotar" pack "$ROOT/stage" "$NAME" "$SOURCE_DATE_EPOCH" "$1.tar"
  gzip -n -9 -c "$1.tar" > "$1"
  rm -f "$1.tar"
}
pack "$PACK/first.tar.gz"
pack "$PACK/second.tar.gz"
cmp -s "$PACK/first.tar.gz" "$PACK/second.tar.gz" || fail "packing the same stage twice gave different archives"
tarball=$PACK/first.tar.gz
rm -f "$PACK/second.tar.gz"

log "validating the archive"
required=(BUILD-INFO.txt bin/postgres bin/initdb "lib/libicuuc.$icu_major.dylib" lib/libssl.3.dylib)
for l in $LICENSES; do required+=("share/licenses/$l"); done
req_args=()
for r in "${required[@]}"; do req_args+=(--require "$r"); done
/usr/bin/python3 -I "$reprotar" validate "$tarball" "$NAME" "$SOURCE_DATE_EPOCH" "${req_args[@]}"

log "moved-tree gate (from the archive, read-only, build root unavailable)"
mkdir "$GATE"
gate_created=1
mkdir -p "$GATE/x"
tar -xzf "$tarball" -C "$GATE/x"
tree="$GATE/moved/pg"
mkdir -p "$GATE/moved"
mv "$GATE/x/$NAME" "$tree"
find "$tree" -type d -exec chmod 0555 {} +
find "$tree" -type f -exec chmod a-w {} +
mv "$ROOT" "$ROOT.unavailable"
[ ! -e "$STAGE" ] || fail "the build root is still reachable"
port=$(/usr/bin/python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
run() { /usr/bin/env -i HOME="$GATE" PATH="$tree/bin:/usr/bin:/bin" LC_ALL=C.UTF-8 TZ=UTC "$@"; }
run initdb -D "$GATE/data" -U postgres --auth=trust > "$GATE/initdb.log" 2>&1 \
  || { cat "$GATE/initdb.log" >&2; fail "initdb failed in the moved tree"; }
/usr/bin/env -i HOME="$GATE" PATH="$tree/bin:/usr/bin:/bin" LC_ALL=C.UTF-8 TZ=UTC \
  postgres -D "$GATE/data" -p "$port" -h 127.0.0.1 -k "" > "$GATE/server.log" 2>&1 &
gate_pid=$!
# postmaster.pid's eighth line is the server's status, space-padded to 8 characters ("ready   ").
# Line 1 must be this server's pid, so no other server's file can pass.
gate_ready() {
  [ "$(sed -n 1p "$GATE/data/postmaster.pid" 2>/dev/null)" = "$gate_pid" ] &&
    [ "$(sed -n 8p "$GATE/data/postmaster.pid" 2>/dev/null | tr -d ' ')" = ready ]
}
for _ in $(seq 1 150); do
  gate_ready && break
  kill -0 "$gate_pid" 2>/dev/null || { cat "$GATE/server.log" >&2; fail "the server exited during start"; }
  sleep 0.2
done
gate_ready || fail "the server was not ready in 30 s"
run psql -X -q -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$port" -U postgres -d postgres <<SQL
CREATE EXTENSION pgcrypto;      -- vendored OpenSSL
CREATE EXTENSION "uuid-ossp";
CREATE EXTENSION vector;
DO \$\$ BEGIN
  IF encode(digest('abc', 'sha256'), 'hex') <> 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad' THEN
    RAISE EXCEPTION 'pgcrypto digest is wrong'; END IF;
  IF '[1,2,3]'::vector <-> '[1,2,5]' <> 2 THEN RAISE EXCEPTION 'pgvector distance is wrong'; END IF;
  IF uuid_generate_v4() IS NULL THEN RAISE EXCEPTION 'uuid-ossp failed'; END IF;
  -- a named zone from the bundled tz data
  PERFORM set_config('TimeZone', 'America/New_York', false);
  IF (timestamptz '2026-07-01 12:00:00+00')::text <> '2026-07-01 08:00:00-04' THEN
    RAISE EXCEPTION 'time zone America/New_York gives %', (timestamptz '2026-07-01 12:00:00+00')::text; END IF;
  -- the vendored ICU, at the collator version existing clusters recorded
  IF (SELECT pg_collation_actual_version(oid) FROM pg_collation WHERE collname = 'en-x-icu') <> '$ICU_COLLATOR_VERSION' THEN
    RAISE EXCEPTION 'ICU collator version is not $ICU_COLLATOR_VERSION'; END IF;
  IF NOT ('b' COLLATE "en-x-icu" < 'C' COLLATE "en-x-icu") THEN RAISE EXCEPTION 'ICU collation is not in use'; END IF;
END \$\$;
SQL
kill -INT "$gate_pid"
set +e; wait "$gate_pid"; server_status=$?; set -e
gate_pid=
[ "$server_status" = 0 ] || { cat "$GATE/server.log" >&2; fail "the server exited with status $server_status"; }
if grep -E "WARNING|ERROR|FATAL|PANIC" "$GATE/server.log"; then fail "the server logged warnings or errors"; fi
grep -q "database system is shut down" "$GATE/server.log" || fail "the server did not shut down cleanly"
mv "$ROOT.unavailable" "$ROOT"
chmod -R u+w "$GATE"
rm -rf "$GATE"
gate_created=0
echo "gate passed: initdb, pgcrypto + uuid-ossp + vector, America/New_York, ICU $ICU_COLLATOR_VERSION from $tree"

log "publishing"
# publish <archive>: <archive> and its checksum into $OUT as $NAME.tar.gz and
# $NAME.tar.gz.sha256, never overwriting. Each is first written under a name unique to this run
# (created with noclobber; the exit trap removes it), then linked to its final name with
# os.link (final_link), which refuses an existing name atomically, and the run-unique name
# removed. The checksum
# goes first and the archive last, so an archive's presence implies its checksum's: an
# interrupted run leaves at most a checksum without an archive, which the next run reports as
# an existing output to remove by hand.
# final_link <file> <final name>: a hard link with Python's os.link, which fails when the final
# name exists in any form (file, directory, link), where `ln` would put the link inside a
# directory found there.
final_link() {
  /usr/bin/python3 -I -c 'import os, sys; os.link(sys.argv[1], sys.argv[2])' "$1" "$2"
}
publish() {
  local src=$1 run_id digest
  run_id=$$.$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
  # Each run-unique name is tracked for the exit trap before it is created, so a signal can
  # never leave a created file untracked; if creation fails (the name exists: not ours), the
  # tracking is dropped before failing.
  pub_tar=$OUT/.$NAME.tar.gz.$run_id
  if ! (set -C; : > "$pub_tar"); then pub_tar=''; fail "cannot create $OUT/.$NAME.tar.gz.$run_id"; fi
  pub_sum=$OUT/.$NAME.tar.gz.sha256.$run_id
  if ! (set -C; : > "$pub_sum"); then pub_sum=''; fail "cannot create $OUT/.$NAME.tar.gz.sha256.$run_id"; fi
  cp "$src" "$pub_tar"
  cmp -s "$src" "$pub_tar" || fail "copying the archive into $OUT changed it"
  digest=$(shasum -a 256 "$pub_tar" | cut -d' ' -f1)
  case "$digest" in *[!0-9a-f]*|'') fail "no digest for $pub_tar" ;; esac
  [ ${#digest} = 64 ] || fail "digest '$digest' is not SHA-256"
  printf '%s  %s\n' "$digest" "$NAME.tar.gz" > "$pub_sum"
  final_link "$pub_sum" "$OUT/$NAME.tar.gz.sha256" || fail "$OUT/$NAME.tar.gz.sha256 exists; outputs are never overwritten"
  final_link "$pub_tar" "$OUT/$NAME.tar.gz" || fail "$OUT/$NAME.tar.gz exists; outputs are never overwritten"
  rm -f "$pub_sum" "$pub_tar"
  pub_tar='' pub_sum=''
}
publish "$tarball"
rm -f "$tarball"
ls -l "$OUT/$NAME.tar.gz"
cat "$OUT/$NAME.tar.gz.sha256"
