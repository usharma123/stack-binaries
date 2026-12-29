#!/bin/bash
# Write postgres/<major>.env for new PostgreSQL releases.
#
#   bump.sh <major.minor>...        e.g. bump.sh 15.21 16.17 17.13 18.8
#
# Each source tarball is downloaded and checked against the digest upstream publishes beside it.
# SOURCE_DATE_EPOCH is the time of the newest file in it. The revision is 1, and none for 17
# (see README.md, "Revisions").
set -euo pipefail
[ $# -ge 1 ] || { echo "usage: $0 <major.minor>..." >&2; exit 2; }
cd -- "$(dirname -- "$0")" > /dev/null
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for version in "$@"; do
  [[ "$version" =~ ^[0-9]+\.[0-9]+$ ]] || { echo "bump: $version is not <major.minor>" >&2; exit 2; }
  major=${version%.*} revision=$'PG_REVISION=1\n'
  if [ "$major" = 17 ]; then revision=; fi
  url=https://ftp.postgresql.org/pub/source/v$version/postgresql-$version.tar.bz2
  curl -q -fsSL --proto '=https' --retry 3 -o "$tmp/$version" "$url"
  published=$(curl -q -fsSL --proto '=https' --retry 3 "$url.sha256" | cut -d' ' -f1)
  python3 -I - "$tmp/$version" "$published" > "$tmp/facts" <<'PY'
import hashlib, sys, tarfile
path, published = sys.argv[1:]
digest = hashlib.sha256(open(path, "rb").read()).hexdigest()
if digest != published: sys.exit(f"bump: the download has sha256 {digest}, upstream publishes {published!r}")
print(digest, int(max(m.mtime for m in tarfile.open(path) if m.isfile())))
PY
  read -r digest epoch < "$tmp/facts"
  cat > "$major.env" <<EOF
PG_VERSION=$version
${revision}PG_URL=$url
PG_SHA256=$digest
PG_SHA256_URL=$url.sha256
# The mtime of every member: the newest file in the source tarball.
SOURCE_DATE_EPOCH=$epoch
EOF
  echo "postgres/$major.env: $version $digest"
done
