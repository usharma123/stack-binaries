#!/usr/bin/env python3
"""Deterministic tar packing and archive validation for the stack-binaries recipes.

    reprotar.py pack <parent dir> <top> <epoch> <out.tar>
        Write an uncompressed tar of <parent dir>/<top>: members sorted by name, owner and
        group 0 with empty names, every mtime <epoch>, modes normalised (directories and
        files with any execute bit 0755, other files 0644, symbolic links 0777). Only
        directories, regular files and symbolic links are accepted; a file with several hard
        links is stored as a regular file each time. Any directory that cannot be read is
        fatal. Compress the result with `gzip -n`.

    reprotar.py validate <archive.tar.gz> <top> <epoch> [--require <path>]...
        Check the archive itself, with blunt rules (no path normalisation): a gzip header
        with no name and mtime 0; one top directory <top>; member names relative, with no
        empty, `.` or `..` component; every member's ancestors present as directory members;
        only directories, regular files and symbolic links (no hard links: pack never writes
        them); every symbolic link target a plain sibling name (no `/`, not `.` or `..`) of a
        member in the same directory, and a chain of such links ending at a regular file; no
        setuid, setgid or sticky bit; the normalised modes, owner and mtime above; members in
        sorted order; every --require path (relative to <top>) present as a regular file.

Exit status 0 when everything holds, 1 with one line per problem otherwise.
"""
import os
import posixpath
import stat
import sys
import tarfile

FILE_MODES = {0o755, 0o644}


def die(msg):
    print(f"reprotar: {msg}", file=sys.stderr)
    sys.exit(1)


def pack(parent, top, epoch, out):
    root = os.path.join(parent, top)
    if not os.path.isdir(root) or os.path.islink(root):
        die(f"{root} is not a directory")
    names = [top]

    def walk_error(err):
        # os.walk skips a directory it cannot read unless told otherwise: that is fatal here.
        raise err

    for dirpath, dirnames, filenames in os.walk(root, onerror=walk_error):
        rel = os.path.relpath(dirpath, parent)
        for n in dirnames + filenames:
            names.append(posixpath.join(rel.replace(os.sep, "/"), n))
    names.sort(key=lambda n: n.encode())
    with open(out, "wb") as fh, tarfile.open(fileobj=fh, mode="w", format=tarfile.GNU_FORMAT) as tar:
        for name in names:
            path = os.path.join(parent, name)
            st = os.lstat(path)
            info = tarfile.TarInfo(name)
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            info.mtime = epoch
            if stat.S_ISDIR(st.st_mode):
                info.type, info.mode = tarfile.DIRTYPE, 0o755
                tar.addfile(info)
            elif stat.S_ISLNK(st.st_mode):
                info.type, info.mode, info.linkname = tarfile.SYMTYPE, 0o777, os.readlink(path)
                tar.addfile(info)
            elif stat.S_ISREG(st.st_mode):
                info.type, info.size = tarfile.REGTYPE, st.st_size
                info.mode = 0o755 if st.st_mode & 0o111 else 0o644
                with open(path, "rb") as data:
                    tar.addfile(info, data)
            else:
                die(f"{name}: not a directory, regular file or symbolic link")


def validate(archive, top, epoch, required):
    problems = []
    with open(archive, "rb") as fh:
        header = fh.read(10)
    if len(header) < 10 or header[:2] != b"\x1f\x8b":
        die(f"{archive} is not gzip")
    if header[3] & 0x08:
        problems.append("gzip header stores a file name (use gzip -n)")
    if header[4:8] != b"\0\0\0\0":
        problems.append("gzip header stores a timestamp (use gzip -n)")
    members = {}
    order = []
    with tarfile.open(archive, "r:gz") as tar:
        for m in tar:
            order.append(m.name)
            name = m.name
            parts = name.split("/")
            if name.startswith("/") or any(p in ("", ".", "..") for p in parts):
                problems.append(f"{name!r}: not a clean relative name")
                continue
            if parts[0] != top:
                problems.append(f"{name}: outside the top directory {top}")
            if name in members:
                problems.append(f"{name}: stored twice")
            members[name] = m
            if m.mode & (stat.S_ISUID | stat.S_ISGID | stat.S_ISVTX):
                problems.append(f"{name}: setuid, setgid or sticky bit ({m.mode:o})")
            if m.uid != 0 or m.gid != 0 or m.uname or m.gname:
                problems.append(f"{name}: owner {m.uid}:{m.gid} {m.uname!r}:{m.gname!r}, want 0:0 unnamed")
            if m.mtime != epoch:
                problems.append(f"{name}: mtime {m.mtime}, want {epoch}")
            if m.isdir():
                if m.mode != 0o755:
                    problems.append(f"{name}: directory mode {m.mode:o}")
            elif m.isreg():
                if m.mode not in FILE_MODES:
                    problems.append(f"{name}: file mode {m.mode:o}")
            elif m.issym():
                if m.mode != 0o777:
                    problems.append(f"{name}: link mode {m.mode:o}")
            elif m.islnk():
                problems.append(f"{name}: hard link to {m.linkname!r} (not allowed)")
            else:
                problems.append(f"{name}: special file (type {m.type!r})")
    if order != sorted(order, key=lambda n: n.encode()):
        problems.append("members are not in sorted order")

    for name, m in members.items():
        parts = name.split("/")
        for i in range(1, len(parts)):
            ancestor = "/".join(parts[:i])
            a = members.get(ancestor)
            if a is None or not a.isdir():
                problems.append(f"{name}: ancestor {ancestor} is not a directory member")
                break
        if not m.issym():
            continue
        # Plain sibling names only, followed within the link's own directory.
        directory = name.rsplit("/", 1)[0]
        cur, target, seen = name, m.linkname, {name}
        while True:
            if target in ("", ".", "..") or "/" in target:
                problems.append(f"{name}: link target {target!r} (from {cur}) is not a plain sibling name")
                break
            sibling = f"{directory}/{target}"
            t = members.get(sibling)
            if t is None:
                problems.append(f"{name}: link target {target!r} is not a member beside it")
                break
            if t.isreg():
                break
            if not t.issym():
                problems.append(f"{name}: link target {target!r} is not a regular file or a link")
                break
            if sibling in seen:
                problems.append(f"{name}: link loop")
                break
            seen.add(sibling)
            cur, target = sibling, t.linkname
    for rel in required:
        m = members.get(f"{top}/{rel}")
        if m is None or not m.isreg():
            problems.append(f"required file {rel} is missing")
    if top not in members or not members[top].isdir():
        problems.append(f"no top directory entry {top}")
    for p in problems:
        print(f"reprotar: {archive}: {p}", file=sys.stderr)
    if problems:
        sys.exit(1)
    print(f"reprotar: {archive}: {len(members)} members valid")


def main(argv):
    if len(argv) == 5 and argv[0] == "pack":
        pack(argv[1], argv[2], int(argv[3]), argv[4])
    elif len(argv) >= 4 and argv[0] == "validate":
        required, rest = [], argv[4:]
        while rest:
            if rest[0] != "--require" or len(rest) < 2:
                die("usage: validate <archive> <top> <epoch> [--require <path>]...")
            required.append(rest[1])
            rest = rest[2:]
        validate(argv[1], argv[2], int(argv[3]), required)
    else:
        die(__doc__.strip().splitlines()[2].strip())


if __name__ == "__main__":
    main(sys.argv[1:])
