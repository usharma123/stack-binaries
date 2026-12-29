#!/bin/bash
# The build behind build-linux.sh. Builds a relocatable PostgreSQL tree for Linux (x86_64 or
# aarch64, glibc) from the official source tarballs pinned in versions.env, and packs it as
# postgresql-<ver>-linux-<arch>.tar.gz. Run build-linux.sh, never this file: it refuses to
# start unless build-linux.sh took the lock and started it under `env -i` (see there).
#
#   build-linux.sh <work dir> <output dir>
#
# This is build-macos-body.sh with the platform steps replaced; everything else (the lock, the
# environment allowlist, the fixed build root, download verification, the archive packing and
# validation, the moved-tree gate and the never-overwrite publication) is the same, so the
# README's description of the macOS recipe applies. What differs:
#   - fixed build root /tmp/stack-binaries/<name>, GNU stat, sha256sum/sha512sum;
#   - compiler /usr/bin/gcc and /usr/bin/g++ of the build host, whose glibc is the oldest the
#     tree supports (CI builds in AlmaLinux 8: glibc 2.28). Never build on a newer glibc;
#   - ELF relocation: every ELF file gets a DT_RUNPATH relative to $ORIGIN (patchelf), no
#     DT_RPATH, and no signing step;
#   - the tree links against glibc and nothing else from the system: zlib, libuuid, libxml2
#     and libxslt (system libraries on macOS) are built here, and ICU's C++ runtime is linked
#     statically. The build must run as a non-root user (initdb and postgres refuse root).
#
# Dependency strategy (see README.md, "Linux x64 / arm64 (glibc)"):
#   ICU 78.x           built from source, shipped as three .so files in lib/ (by SONAME), with
#                      libstdc++ and libgcc linked in statically and their symbols hidden
#   OpenSSL 3.x        built from source, libssl.so.3 and libcrypto.so.3 in lib/. Not static:
#                      libpq's build refuses a libpq that references atexit/pthread_exit
#   libxml2, libxslt   built from source, shipped as .so files in lib/ (by SONAME)
#   lz4, zstd, zlib    built from source, linked statically
#   libuuid            util-linux's library, built from source, linked statically (uuid-ossp)
#   system: glibc only (libc, libm, libdl, libpthread, librt and the dynamic loader)
#   readline/libedit   not linked: psql has no line editing or history on Linux
#   GSSAPI, LDAP, NLS, tcl/perl/python PLs   dropped
set -euo pipefail

LOCK=/tmp/stack-binaries.postgres-${PG_MAJOR:-17}.lock
refuse() { echo "build-linux-body: $* (run build-linux.sh, not this file)" >&2; exit 2; }

# Started by build-linux.sh, and nothing else: its marker (the lock's launcher file, holding
# the pid this process inherited through exec) is the first argument.
[ $# -ge 1 ] && [ "$1" = "$LOCK/launcher" ] || refuse "no launcher marker"
if [ -L "$LOCK" ] || [ ! -d "$LOCK" ] || [ "$(stat -c %u "$LOCK")" != "$(id -u)" ] \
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
  if [ "$root_created" = 1 ]; then
    if [ -d "$ROOT.unavailable" ] && [ ! -e "$ROOT" ]; then mv "$ROOT.unavailable" "$ROOT"; fi
    if [ "${KEEP_BUILD_ROOT:-0}" != 1 ]; then rm -rf "$ROOT"; else echo "kept $ROOT (remove it before the next build)"; fi
  fi
  rm -f ${pub_tar:+"$pub_tar"} ${pub_sum:+"$pub_sum"}
  if [ "$own_lock" = 1 ]; then rm -rf "$LOCK"; fi
  exit "$status"
}
trap cleanup EXIT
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
unset CONFIG_SITE MAKEFLAGS MFLAGS MAKELEVEL GNUMAKEFLAGS \
      CFLAGS CXXFLAGS CPPFLAGS LDFLAGS LIBS CC CXX CPP PKG_CONFIG PKG_CONFIG_PATH PKG_CONFIG_LIBDIR \
      CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH OBJC_INCLUDE_PATH LIBRARY_PATH \
      LD_LIBRARY_PATH LD_PRELOAD LD_RUN_PATH
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C LANG=C TZ=UTC

unset CDPATH
here=$(cd -- "$(dirname -- "$0")" > /dev/null && pwd -P)
reprotar=$here/../tools/reprotar.py
# shellcheck source=versions.env
. "$here/versions.env"
[ -f "$here/$PG_MAJOR.env" ] || refuse "no recipe for PostgreSQL $PG_MAJOR"
. "$here/$PG_MAJOR.env"
# Exported so OpenSSL's build information ("built on: ...") carries the pinned date.
export SOURCE_DATE_EPOCH

fail() { echo "build-linux: $*" >&2; exit 1; }
log() { printf '\n==> %s\n' "$*"; }

[ $# -eq 2 ] || { echo "usage: $0 <work dir> <output dir>" >&2; exit 2; }
# initdb and postgres refuse to run as root, so the gate below would fail late; say it now.
[ "$(id -u)" != 0 ] || fail "run as a non-root user (initdb and postgres refuse root)"
mkdir -p "$1" "$2"
WORK=$(cd -- "$1" > /dev/null && pwd -P)
OUT=$(cd -- "$2" > /dev/null && pwd -P)
case "$WORK" in *[[:space:]]*) fail "the work directory path contains whitespace: $WORK" ;; esac
[ -z "$(ls -A "$WORK")" ] || fail "the work directory $WORK is not empty (every build starts from nothing)"

[ "$(uname -s)" = Linux ] || fail "this recipe builds on Linux only (use build-macos.sh on macOS)"
case "$(uname -m)" in
  x86_64) ARCH=x64; OSSL_TARGET=linux-x86_64 ;;
  aarch64) ARCH=arm64; OSSL_TARGET=linux-aarch64 ;;
  *) fail "unsupported arch $(uname -m)" ;;
esac
PG_RELEASE=$PG_VERSION${PG_REVISION:+-$PG_REVISION}
NAME=postgresql-$PG_RELEASE-linux-$ARCH
for f in "$OUT/$NAME.tar.gz" "$OUT/$NAME.tar.gz.sha256"; do
  if [ -e "$f" ] || [ -L "$f" ]; then
    fail "the output $f already exists; outputs are never overwritten: remove it by hand (rm -f $f) or use another output directory"
  fi
done

# Toolchain, stated.
export CC=/usr/bin/gcc CXX=/usr/bin/g++
for tool in "$CC" "$CXX" /usr/bin/make /usr/bin/perl /usr/bin/python3 /usr/bin/patchelf /usr/bin/readelf /usr/bin/strip; do
  [ -x "$tool" ] || fail "missing build tool $tool"
done
GCC_VERSION=$("$CC" --version)
GCC_VERSION=${GCC_VERSION%%$'\n'*}
GLIBC_VERSION=$(getconf GNU_LIBC_VERSION)
PATCHELF_VERSION=$(patchelf --version)
MAKE="nice -n 10 make -j$JOBS"

# Fixed build root (see build-macos-body.sh).
BUILD_PARENT=/tmp/stack-binaries
ROOT=$BUILD_PARENT/$NAME
mkdir -m 0700 "$BUILD_PARENT" 2>/dev/null || [ -d "$BUILD_PARENT" ] || fail "cannot create $BUILD_PARENT"
[ ! -L "$BUILD_PARENT" ] && [ "$(stat -c %u "$BUILD_PARENT")" = "$(id -u)" ] \
  || fail "$BUILD_PARENT is not a directory owned by this user"
case "$(stat -c %A "$BUILD_PARENT")" in d????-??-?) ;; *) fail "$BUILD_PARENT is writable by others" ;; esac
for left in "$ROOT" "$ROOT.unavailable"; do
  if [ -e "$left" ] || [ -L "$left" ]; then fail "$left is left over from an earlier run; remove it by hand: rm -rf $left"; fi
done
mkdir "$ROOT"
root_created=1
SRC=$ROOT/src
DEPS=$ROOT/deps
STAGE=$ROOT/stage/$NAME
DL=$WORK/dl
GATE=$WORK/gate
export TMPDIR=$WORK/tmp
mkdir -p "$SRC" "$DEPS" "$DL" "$TMPDIR"

curl_https() { curl -q -fsSL --proto '=https' --proto-redir '=https' --retry 3 "$@"; }

# fetch <url> <algo 256|512> <pinned digest> <published-digest url>: download to a temporary
# name, check the pinned digest and the digest upstream publishes now, then rename. An empty
# published-digest URL (zlib and pgvector, which publish none; see versions.env) checks the pin only.
fetch() {
  local url=$1 algo=$2 want=$3 sums_url=$4 base file got sums published
  base=$(basename "$url")
  file=$DL/$base
  curl_https -o "$file.download" "$url"
  got=$("sha${algo}sum" "$file.download" | cut -d' ' -f1)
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

# soname <file>: the DT_SONAME of a shared library (empty if none).
soname() {
  local dyn
  dyn=$(readelf -d "$1") || fail "readelf -d failed on $1"
  sed -n 's/.*(SONAME).*\[\(.*\)\]$/\1/p' <<< "$dyn"
}

log "toolchain"
echo "$GCC_VERSION; glibc $GLIBC_VERSION; $PATCHELF_VERSION; build root $ROOT"

log "downloading and verifying sources"
fetch "$PG_URL" 256 "$PG_SHA256" "$PG_SHA256_URL"
fetch "$ICU_URL" 512 "$ICU_SHA512" "$ICU_SHA512_URL"
fetch "$OPENSSL_URL" 256 "$OPENSSL_SHA256" "$OPENSSL_SHA256_URL"
fetch "$LZ4_URL" 256 "$LZ4_SHA256" "$LZ4_SHA256_URL"
fetch "$ZSTD_URL" 256 "$ZSTD_SHA256" "$ZSTD_SHA256_URL"
fetch "$PGVECTOR_URL" 256 "$PGVECTOR_SHA256" ""
fetch "$LIBXML2_URL" 256 "$LIBXML2_SHA256" "$LIBXML2_SHA256_URL"
fetch "$LIBXSLT_URL" 256 "$LIBXSLT_SHA256" "$LIBXSLT_SHA256_URL"
fetch "$ZLIB_URL" 256 "$ZLIB_SHA256" "$ZLIB_SHA256_URL"
fetch "$UTIL_LINUX_URL" 256 "$UTIL_LINUX_SHA256" "$UTIL_LINUX_SHA256_URL"
[ "${ICU_VERSION%%.*}" = "$ICU_REQUIRED_MAJOR" ] || fail "ICU $ICU_VERSION is not major $ICU_REQUIRED_MAJOR (see versions.env)"

DEP_CFLAGS="-O2 -fPIC"

log "zstd $ZSTD_VERSION (static)"
unpack "$DL/$(basename "$ZSTD_URL")" zstd
CFLAGS="$DEP_CFLAGS" $MAKE -C "$SRC/zstd/lib" libzstd.a-mt
make -C "$SRC/zstd/lib" install-static install-includes PREFIX="$DEPS"

log "lz4 $LZ4_VERSION (static)"
unpack "$DL/$(basename "$LZ4_URL")" lz4
CFLAGS="$DEP_CFLAGS" $MAKE -C "$SRC/lz4/lib" liblz4.a
make -C "$SRC/lz4/lib" install PREFIX="$DEPS" BUILD_SHARED=no

# Static libraries only in $DEPS/lib, and no zlib or libuuid development files on the build
# host: -lz and -luuid can only resolve to these archives.
log "zlib $ZLIB_VERSION (static)"
unpack "$DL/$(basename "$ZLIB_URL")" zlib
(cd "$SRC/zlib" && CFLAGS="$DEP_CFLAGS" ./configure --static --prefix="$DEPS")
$MAKE -C "$SRC/zlib" libz.a
make -C "$SRC/zlib" install

log "libuuid from util-linux $UTIL_LINUX_VERSION (static)"
unpack "$DL/$(basename "$UTIL_LINUX_URL")" util-linux
(cd "$SRC/util-linux" && CFLAGS="$DEP_CFLAGS" ./configure --prefix="$DEPS" \
    --disable-all-programs --enable-libuuid --disable-shared --enable-static --with-pic \
    --disable-nls --disable-bash-completion --disable-asciidoc --disable-poman \
    --without-python --without-systemd --without-udev)
$MAKE -C "$SRC/util-linux" libuuid.la
make -C "$SRC/util-linux" install-usrlib_execLTLIBRARIES install-uuidincHEADERS
[ -f "$DEPS/lib/libuuid.a" ] && [ ! -e "$DEPS/lib/libuuid.so" ] || fail "libuuid was not installed as a static library only"

log "OpenSSL $OPENSSL_VERSION (shared, vendored)"
unpack "$DL/$(basename "$OPENSSL_URL")" openssl
# openssldir is only where OpenSSL looks for openssl.cnf and CA files at run time; Postgres
# uses neither unless ssl is configured, and then ssl_*_file name them explicitly.
(cd "$SRC/openssl" && ./Configure "$OSSL_TARGET" shared no-tests no-docs no-module \
    --prefix="$DEPS" --libdir=lib --openssldir=/etc/ssl)
$MAKE -C "$SRC/openssl" build_libs
make -C "$SRC/openssl" install_dev
rm -f "$DEPS"/lib/libssl.a "$DEPS"/lib/libcrypto.a

log "ICU $ICU_VERSION (shared, vendored)"
unpack "$DL/$(basename "$ICU_URL")" icu
# libstdc++ and libgcc are linked into each ICU library statically (GCC Runtime Library
# Exception), with their symbols kept out of the libraries' exports, so the tree needs no C++
# runtime from the system.
(cd "$SRC/icu/source" && CFLAGS="$DEP_CFLAGS" CXXFLAGS="$DEP_CFLAGS -std=c++17" \
    LDFLAGS="-static-libstdc++ -static-libgcc -Wl,--exclude-libs,ALL" \
    ./runConfigureICU Linux --prefix="$DEPS" --enable-release --disable-debug \
    --disable-samples --disable-tests --disable-extras --disable-icuio --disable-layoutex)
$MAKE -C "$SRC/icu/source"
make -C "$SRC/icu/source" install
icu_major=${ICU_VERSION%%.*}

log "libxml2 $LIBXML2_VERSION (shared, vendored)"
unpack "$DL/$(basename "$LIBXML2_URL")" libxml2
(cd "$SRC/libxml2" && CFLAGS="$DEP_CFLAGS" ./configure --prefix="$DEPS" --enable-shared --disable-static \
    --without-python --without-icu --without-zlib --without-readline --without-history \
    --without-http --without-debug --without-docs)
$MAKE -C "$SRC/libxml2"
make -C "$SRC/libxml2" install

log "libxslt $LIBXSLT_VERSION (shared, vendored)"
unpack "$DL/$(basename "$LIBXSLT_URL")" libxslt
# --with-libxml-prefix makes configure use $DEPS/bin/xml2-config, the libxml2 just built.
(cd "$SRC/libxslt" && CFLAGS="$DEP_CFLAGS" ./configure --prefix="$DEPS" --enable-shared --disable-static \
    --with-libxml-prefix="$DEPS" --without-python --without-crypto --without-plugins \
    --without-debugger --without-profiler)
$MAKE -C "$SRC/libxslt"
make -C "$SRC/libxslt" install

log "PostgreSQL $PG_VERSION"
unpack "$DL/$(basename "$PG_URL")" postgres
# -rpath-link lets the linker follow libpq's own dependencies into $DEPS without recording
# anything; --as-needed keeps libraries a program does not use out of its NEEDED list. There is
# no build ID, as patchelf 0.12 cannot edit every program that has one.
(cd "$SRC/postgres" && ./configure \
    --prefix="$STAGE" \
    --with-icu --with-openssl --with-lz4 --with-zstd --with-uuid=e2fs \
    --with-libxml --with-libxslt --without-readline \
    --without-gssapi --without-ldap --disable-nls --disable-rpath \
    CC="$CC" \
    CFLAGS="-O2" \
    CPPFLAGS="-I$DEPS/include" \
    LDFLAGS="-L$DEPS/lib -Wl,-rpath-link,$DEPS/lib -Wl,--as-needed -Wl,--build-id=none" \
    ICU_CFLAGS="-I$DEPS/include" ICU_LIBS="-L$DEPS/lib -licui18n -licuuc -licudata" \
    LZ4_CFLAGS="-I$DEPS/include" LZ4_LIBS="$DEPS/lib/liblz4.a" \
    ZSTD_CFLAGS="-I$DEPS/include" ZSTD_LIBS="$DEPS/lib/libzstd.a" \
    XML2_CFLAGS="-I$DEPS/include/libxml2" XML2_LIBS="-L$DEPS/lib -lxml2")
# Programs the build runs while installing (zic for the time zone data) find the vendored
# libraries through LD_LIBRARY_PATH, set for these two commands only; nothing records it.
LD_LIBRARY_PATH=$DEPS/lib $MAKE -C "$SRC/postgres" world-bin
LD_LIBRARY_PATH=$DEPS/lib make -C "$SRC/postgres" install-world-bin

log "pgvector $PGVECTOR_VERSION"
unpack "$DL/$(basename "$PGVECTOR_URL")" pgvector
# OPTFLAGS is empty so that no option can name the build machine's own processor.
LD_LIBRARY_PATH=$DEPS/lib $MAKE -C "$SRC/pgvector" OPTFLAGS= PG_CONFIG="$STAGE/bin/pg_config"
LD_LIBRARY_PATH=$DEPS/lib make -C "$SRC/pgvector" install OPTFLAGS= PG_CONFIG="$STAGE/bin/pg_config"

log "making the tree relocatable"
# Each vendored library is copied (its content, not a link) under its SONAME, the name the
# loader looks for.
vendored=()
for lib in "libicudata.so.$icu_major" "libicuuc.so.$icu_major" "libicui18n.so.$icu_major" \
           libssl.so.3 libcrypto.so.3 "$(soname "$DEPS/lib/libxml2.so")" "$(soname "$DEPS/lib/libxslt.so")"; do
  case "$lib" in ''|*/*) fail "no SONAME for a vendored library" ;; esac
  [ -f "$DEPS/lib/$lib" ] || fail "vendored library $DEPS/lib/$lib is missing"
  cp "$DEPS/lib/$lib" "$STAGE/lib/$lib"
  vendored+=("$lib")
done
rm -rf "$STAGE"/lib/*.a "$STAGE/lib/pkgconfig"

# Licence notices of PostgreSQL and of every dependency shipped in or linked into the tree.
LICENSES="postgresql/COPYRIGHT icu/LICENSE openssl/LICENSE.txt lz4/LICENSE zstd/LICENSE zstd/COPYING pgvector/LICENSE libxml2/Copyright libxslt/Copyright zlib/LICENSE libuuid/COPYING libuuid/COPYING.BSD-3-Clause postgresql/NOTICES snowball/COPYING icu/NOTICES openssl/NOTICES zstd/NOTICES libxml2/NOTICES libxslt/NOTICES libuuid/NOTICES"
lic=$STAGE/share/licenses
mkdir -p "$lic/postgresql" "$lic/snowball" "$lic/icu" "$lic/openssl" "$lic/lz4" "$lic/zstd" "$lic/pgvector" "$lic/libxml2" "$lic/libxslt" "$lic/zlib" "$lic/libuuid"
cp "$SRC/postgres/COPYRIGHT" "$lic/postgresql/COPYRIGHT"
cp "$SRC/icu/LICENSE" "$lic/icu/LICENSE"
cp "$SRC/openssl/LICENSE.txt" "$lic/openssl/LICENSE.txt"
cp "$SRC/lz4/lib/LICENSE" "$lic/lz4/LICENSE"          # the library's (BSD-2-Clause)
cp "$SRC/zstd/LICENSE" "$lic/zstd/LICENSE"            # BSD-3-Clause ...
cp "$SRC/zstd/COPYING" "$lic/zstd/COPYING"            # ... or GPLv2, at the user's choice
cp "$SRC/pgvector/LICENSE" "$lic/pgvector/LICENSE"
cp "$SRC/libxml2/Copyright" "$lic/libxml2/Copyright"  # MIT
cp "$SRC/libxslt/Copyright" "$lic/libxslt/Copyright"  # MIT (libxslt and libexslt)
cp "$SRC/zlib/LICENSE" "$lic/zlib/LICENSE"            # zlib licence
cp "$SRC/util-linux/libuuid/COPYING" "$lic/libuuid/COPYING"   # BSD-3-Clause, text below
cp "$SRC/util-linux/Documentation/licenses/COPYING.BSD-3-Clause" "$lic/libuuid/COPYING.BSD-3-Clause"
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
notices libxml2 libxml2
notices libxslt libxslt/libxslt libxslt/libexslt
notices libuuid util-linux/libuuid/src

# ELF files: regular files starting with \x7fELF.
elfs=()
while IFS= read -r f; do
  [ -n "$f" ] || continue
  magic=$(head -c 4 "$f" | od -An -tx1 | tr -d ' \n')
  if [ "$magic" = 7f454c46 ]; then elfs+=("$f"); fi
done <<< "$(find "$STAGE/bin" "$STAGE/lib" -type f)"
[ ${#elfs[@]} -gt 40 ] || fail "found only ${#elfs[@]} ELF files in $STAGE"

for f in "${elfs[@]}"; do
  chmod u+w "$f"
  # The runpath leads from the file's own directory to lib/: $ORIGIN in lib/, $ORIGIN/../lib
  # in bin/, deeper for pgxs's test programs (lib/pgxs/src/test/...).
  dir_rel=$(dirname "${f#"$STAGE"/}")
  if [ "$dir_rel" = lib ]; then
    # shellcheck disable=SC2016  # a literal $ORIGIN, expanded by the loader
    runpath='$ORIGIN'
  else
    ups=$(printf '%s\n' "$dir_rel" | awk -F/ '{for (i = 0; i < NF; i++) printf "../"}')
    runpath="\$ORIGIN/${ups}lib"
  fi
  # Debug sections name the build's object files; strip before patchelf rewrites the file.
  strip --strip-debug "$f"
  # --set-rpath writes DT_RUNPATH (and removes any DT_RPATH libtool recorded).
  patchelf --set-rpath "$runpath" "$f" || fail "patchelf failed on ${f#"$STAGE"/}"
done

log "checking the tree"
# glibc's own libraries: the only ones the tree may take from the system.
SYSTEM_LIBS=" libc.so.6 libm.so.6 libdl.so.2 libpthread.so.0 librt.so.1 ld-linux-x86-64.so.2 ld-linux-aarch64.so.1 "
bad=0
stage_real=$(cd "$STAGE" && pwd -P)
for f in "${elfs[@]}"; do
  rel=${f#"$STAGE"/}
  dir=$(dirname "$f")
  dyn=$(readelf -d "$f") || fail "readelf -d failed on $rel"
  if grep -q '(RPATH)' <<< "$dyn"; then echo "$rel: has a DT_RPATH"; bad=1; fi
  runpaths=$(sed -n 's/.*(RUNPATH).*\[\(.*\)\]$/\1/p' <<< "$dyn" | tr ':' '\n')
  while IFS= read -r rp; do
    [ -n "$rp" ] || continue
    # shellcheck disable=SC2016  # literal $ORIGIN
    case "$rp" in '$ORIGIN'|'$ORIGIN/'*) ;; *) echo "$rel: runpath $rp is not relative to the file"; bad=1 ;; esac
  done <<< "$runpaths"
  needed=$(sed -n 's/.*(NEEDED).*\[\(.*\)\]$/\1/p' <<< "$dyn")
  # libicudata is pure data and links nothing; every other file needs at least libc.
  if [ -z "$needed" ] && [ "$(basename "$f")" != "libicudata.so.$icu_major" ]; then
    echo "$rel: no NEEDED entries read"; bad=1
  fi
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    case "$SYSTEM_LIBS" in *" $n "*) continue ;; esac
    target=
    while IFS= read -r rp; do
      [ -n "$rp" ] || continue
      candidate="$dir${rp#\$ORIGIN}/$n"
      if [ -f "$candidate" ]; then target=$candidate; break; fi
    done <<< "$runpaths"
    if [ -z "$target" ]; then echo "$rel: $n does not resolve inside the tree"; bad=1; continue; fi
    target_real=$(/usr/bin/python3 -I -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$target") \
      || fail "realpath failed on $target"
    case "$target_real" in "$stage_real"/*) ;; *) echo "$rel: $n resolves outside the tree"; bad=1 ;; esac
  done <<< "$needed"
done
for lib in "${vendored[@]}"; do
  [ "$(soname "$STAGE/lib/$lib")" = "$lib" ] || { echo "lib/$lib: SONAME is not its file name"; bad=1; }
done
[ "$bad" = 0 ] || fail "the tree is not relocatable"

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
postgresql $PG_RELEASE built by postgres/build-linux.sh
platform linux-$ARCH, glibc $GLIBC_VERSION (the oldest it runs on), $GCC_VERSION, $PATCHELF_VERSION
build root $ROOT (compiled-in anchor only; the tree locates itself at run time)
source $PG_URL sha256 $PG_SHA256
pgvector $PGVECTOR_VERSION, source $PGVECTOR_URL sha256 $PGVECTOR_SHA256
icu $ICU_VERSION (vendored, collator $ICU_COLLATOR_VERSION, static libstdc++), openssl $OPENSSL_VERSION (vendored), libxml2 $LIBXML2_VERSION (vendored), libxslt $LIBXSLT_VERSION (vendored), lz4 $LZ4_VERSION (static), zstd $ZSTD_VERSION (static), zlib $ZLIB_VERSION (static), libuuid from util-linux $UTIL_LINUX_VERSION (static)
system: glibc only; no readline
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
required=(BUILD-INFO.txt bin/postgres bin/initdb "lib/libicuuc.so.$icu_major" lib/libssl.so.3)
for l in "${vendored[@]}"; do required+=("lib/$l"); done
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
CREATE EXTENSION "uuid-ossp";   -- the static libuuid
CREATE EXTENSION vector;
DO \$\$ BEGIN
  IF encode(digest('abc', 'sha256'), 'hex') <> 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad' THEN
    RAISE EXCEPTION 'pgcrypto digest is wrong'; END IF;
  IF '[1,2,3]'::vector <-> '[1,2,5]' <> 2 THEN RAISE EXCEPTION 'pgvector distance is wrong'; END IF;
  IF uuid_generate_v4() IS NULL THEN RAISE EXCEPTION 'uuid-ossp failed'; END IF;
  PERFORM set_config('TimeZone', 'America/New_York', false);
  IF (timestamptz '2026-07-01 12:00:00+00')::text <> '2026-07-01 08:00:00-04' THEN
    RAISE EXCEPTION 'time zone America/New_York gives %', (timestamptz '2026-07-01 12:00:00+00')::text; END IF;
  IF (SELECT pg_collation_actual_version(oid) FROM pg_collation WHERE collname = 'en-x-icu') <> '$ICU_COLLATOR_VERSION' THEN
    RAISE EXCEPTION 'ICU collator version is not $ICU_COLLATOR_VERSION'; END IF;
  IF NOT ('b' COLLATE "en-x-icu" < 'C' COLLATE "en-x-icu") THEN RAISE EXCEPTION 'ICU collation is not in use'; END IF;
  -- the vendored libxml2
  IF xpath('/a/b/text()', '<a><b>x</b></a>'::xml)::text <> '{x}' THEN RAISE EXCEPTION 'libxml2 xpath failed'; END IF;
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
echo "gate passed: initdb, pgcrypto + uuid-ossp + vector, America/New_York, ICU $ICU_COLLATOR_VERSION, libxml2 from $tree"

log "publishing"
# Same never-overwrite publication as build-macos-body.sh: run-unique names created with
# noclobber, then os.link to the final names, checksum first, archive last.
final_link() {
  /usr/bin/python3 -I -c 'import os, sys; os.link(sys.argv[1], sys.argv[2])' "$1" "$2"
}
publish() {
  local src=$1 run_id digest
  run_id=$$.$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
  pub_tar=$OUT/.$NAME.tar.gz.$run_id
  if ! (set -C; : > "$pub_tar"); then pub_tar=''; fail "cannot create $OUT/.$NAME.tar.gz.$run_id"; fi
  pub_sum=$OUT/.$NAME.tar.gz.sha256.$run_id
  if ! (set -C; : > "$pub_sum"); then pub_sum=''; fail "cannot create $OUT/.$NAME.tar.gz.sha256.$run_id"; fi
  cp "$src" "$pub_tar"
  cmp -s "$src" "$pub_tar" || fail "copying the archive into $OUT changed it"
  digest=$(sha256sum "$pub_tar" | cut -d' ' -f1)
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
