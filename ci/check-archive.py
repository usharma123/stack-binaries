#!/usr/bin/env python3
"""Check a built tarball's layout and licence files.

    check-archive.py <tarball> <tag> <platform> <expected-licenses file>

Fails (exit 1, one line per problem) unless:
  - the file is named after the release tag (postgresql-<version>-<platform>.tar.gz for
    postgres-<version>, valkey-<version>-<platform>.tar.gz for valkey-<version>) and has a sibling
    <file>.sha256 whose single line is "<64 hex>  <file name>" matching the file;
  - the archive has exactly one top-level directory, named like the file without .tar.gz, with
    bin/ directly beneath it and share/licenses/<component>/ (postgresql or valkey);
  - every licence file listed for this recipe and platform is a non-empty regular file that
    contains the text listed with it, if any;
  - Postgres: bin/postgres, bin/initdb, bin/pg_ctl and bin/psql are executable regular files;
  - Valkey: bin/valkey-server and bin/valkey-cli are executable regular files, and
    bin/redis-server and bin/redis-cli are symbolic links to exactly valkey-server and
    valkey-cli.
"""
import fnmatch
import hashlib
import os
import sys
import tarfile

PREFIX = {"postgres": "postgresql", "valkey": "valkey"}
PLATFORMS = ("macos-arm64", "linux-x64", "linux-arm64")


def main(argv):
    if len(argv) != 4:
        sys.exit(__doc__.strip().splitlines()[2].strip())
    path, tag, platform, expected_file = argv
    recipe, _, version = tag.partition("-")
    problems = []
    if recipe not in PREFIX or platform not in PLATFORMS:
        sys.exit(f"check-archive: unknown tag {tag!r} or platform {platform!r}")
    prefix = PREFIX[recipe]
    name = os.path.basename(path)
    if name != f"{prefix}-{version}-{platform}.tar.gz":
        problems.append(f"file name {name!r} is not {prefix}-{version}-{platform}.tar.gz")
    top = name[: -len(".tar.gz")]

    digest = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            digest.update(chunk)
    sidecar = path + ".sha256"
    try:
        with open(sidecar, "rb") as fh:
            content = fh.read()
        want = f"{digest.hexdigest()}  {name}\n".encode()
        if content != want:
            problems.append(f"{os.path.basename(sidecar)} is {content!r}, want {want!r}")
    except FileNotFoundError:
        problems.append(f"{os.path.basename(sidecar)} is missing")

    members = {}
    texts = {}
    tops = set()
    with tarfile.open(path, "r:gz") as tar:
        for info in tar:
            members[info.name] = info
            tops.add(info.name.split("/", 1)[0])
            if info.isreg() and info.name.startswith(f"{top}/share/licenses/"):
                texts[info.name] = tar.extractfile(info).read().decode("utf-8", "replace")
    if tops != {top}:
        problems.append(f"top-level entries {sorted(tops)}, want exactly [{top!r}]")
    if top not in members or not members[top].isdir():
        problems.append(f"{top}/ is not a directory member")

    def need_dir(rel):
        m = members.get(f"{top}/{rel}")
        if m is None or not m.isdir():
            problems.append(f"{rel}/ is missing")

    def need_exe(rel):
        m = members.get(f"{top}/{rel}")
        if m is None or not m.isreg() or not m.mode & 0o111:
            problems.append(f"{rel} is not an executable regular file")

    def need_link(rel, target):
        m = members.get(f"{top}/{rel}")
        if m is None or not m.issym() or m.linkname != target:
            got = "missing" if m is None else (f"-> {m.linkname!r}" if m.issym() else "not a link")
            problems.append(f"{rel} must be a symbolic link to {target!r} ({got})")

    need_dir("bin")
    need_dir(f"share/licenses/{prefix}")
    if recipe == "postgres":
        for exe in ("postgres", "initdb", "pg_ctl", "psql"):
            need_exe(f"bin/{exe}")
    else:
        need_exe("bin/valkey-server")
        need_exe("bin/valkey-cli")
        need_link("bin/redis-server", "valkey-server")
        need_link("bin/redis-cli", "valkey-cli")

    expected = 0
    with open(expected_file, encoding="utf-8") as fh:
        for line in fh:
            fields = line.split("#", 1)[0].split()
            if not fields:
                continue
            if len(fields) not in (3, 4):
                sys.exit(f"check-archive: bad line in {expected_file}: {line!r}")
            r, pattern, rel = fields[:3]
            if r != recipe or not fnmatch.fnmatchcase(platform, pattern):
                continue
            expected += 1
            m = members.get(f"{top}/{rel}")
            if m is None or not m.isreg():
                problems.append(f"licence file {rel} is missing")
            elif m.size == 0:
                problems.append(f"licence file {rel} is empty")
            elif fields[3:] and fields[3] not in texts[m.name]:
                problems.append(f"licence file {rel} does not contain {fields[3]}")
    if expected == 0:
        problems.append(f"no expected licence files listed for {recipe} {platform}")

    for p in problems:
        print(f"check-archive: {name}: {p}", file=sys.stderr)
    if problems:
        sys.exit(1)
    print(f"check-archive: {name}: layout and {expected} licence files present; sha256 {digest.hexdigest()}")


if __name__ == "__main__":
    main(sys.argv[1:])
