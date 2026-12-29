#!/bin/bash
# Runs as root inside the AlmaLinux 8 build container (glibc 2.28, the oldest glibc the Linux
# tarballs support): installs the build tools from the distribution's signed repositories,
# records them, creates an unprivileged user with the runner's uid, and runs the recipe's
# launcher as that user. Nothing else from the runner reaches the build: the launcher starts
# the build body under `env -i`.
#
#   linux-build.sh <postgres-<major>|valkey> <uid> <work dir> <out dir> <jobs>
#
# <out dir> is the bind-mounted output directory; it receives the tarball, its .sha256 and
# toolchain.txt (every installed package, the compiler and the glibc version).
set -euo pipefail
[ $# -eq 5 ] || { echo "usage: $0 <postgres-<major>|valkey> <uid> <work dir> <out dir> <jobs>" >&2; exit 2; }
recipe=${1%%-*} major=${1#*-} uid=$2 work=$3 out=$4 jobs=$5
src=$(cd -- "$(dirname -- "$0")/.." > /dev/null && pwd -P)

case "$recipe" in
  postgres) launcher=$src/postgres/build-linux.sh ;;
  valkey) launcher=$src/valkey/build.sh ;;
  *) echo "linux-build: unknown recipe $recipe" >&2; exit 2 ;;
esac
case "$uid" in ''|*[!0-9]*|0) echo "linux-build: uid must be a non-zero number" >&2; exit 2 ;; esac

# Common tools for both recipes (coreutils is already present as coreutils-single).
# which: Valkey's Makefile runs `which python3`. shadow-utils: useradd. util-linux: runuser.
pkgs=(gcc make binutils tar gzip xz findutils diffutils curl python3 which shadow-utils util-linux)
if [ "$recipe" = postgres ]; then
  # perl: OpenSSL's Configure. bzip2: the PostgreSQL tarball. pkgconf: util-linux's configure.
  # libstdc++-static (PowerTools): ICU links libstdc++ statically. patchelf (EPEL): runpaths.
  # Deliberately absent: zlib-devel, libuuid-devel, libxml2-devel, readline-devel, so nothing
  # can link against a system copy of those.
  # bison, flex: PostgreSQL tarballs from 17 on do not ship the generated parser and scanner.
  pkgs+=(gcc-c++ perl bzip2 pkgconf-pkg-config bison flex)
fi
dnf -y --setopt=install_weak_deps=False install "${pkgs[@]}"
if [ "$recipe" = postgres ]; then
  dnf -y --setopt=install_weak_deps=False --enablerepo=powertools install libstdc++-static
  dnf -y --setopt=install_weak_deps=False install epel-release
  dnf -y --setopt=install_weak_deps=False install patchelf
fi
for absent in /usr/include/zlib.h /usr/include/uuid/uuid.h /usr/include/libxml2 /usr/include/readline; do
  if [ -e "$absent" ]; then echo "linux-build: $absent is present; the build would link a system library" >&2; exit 1; fi
done

{
  echo "image: $(cat /etc/almalinux-release)"
  echo "glibc: $(getconf GNU_LIBC_VERSION)"
  echo "gcc: $(gcc --version | head -n1)"
  echo "python3: $(python3 --version 2>&1)"
  if command -v patchelf > /dev/null; then echo "patchelf: $(patchelf --version)"; fi
  echo "packages:"
  rpm -qa --qf '  %{NAME}-%{EPOCHNUM}:%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort
} > "$out/toolchain.txt"

useradd --create-home --uid "$uid" builder
# The work directory's parent must exist and belong to the builder (the recipe creates the
# directory itself and requires it to be empty).
runuser -u builder -- mkdir -p "$(dirname "$work")"
exec runuser -u builder -- /usr/bin/env -i HOME=/home/builder JOBS="$jobs" PG_MAJOR="$major" \
  /bin/bash "$launcher" "$work" "$out"
