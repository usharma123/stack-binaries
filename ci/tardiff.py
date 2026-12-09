#!/usr/bin/env python3
"""Show how two tarballs that should be identical differ, member by member.

    tardiff.py <a.tar.gz> <b.tar.gz>

Prints members present in only one archive and members whose type, mode, owner, mtime, link
target, size or content (SHA-256) differ. Diagnostic only: always exits 0 after printing, so
the caller decides what a difference means.
"""
import hashlib
import sys
import tarfile


def describe(path):
    out = {}
    with tarfile.open(path, "r:gz") as tar:
        for m in tar:
            content = ""
            if m.isreg():
                content = hashlib.sha256(tar.extractfile(m).read()).hexdigest()
            out[m.name] = (m.type, oct(m.mode), m.uid, m.gid, m.mtime, m.linkname, m.size, content)
    return out


def main(argv):
    if len(argv) != 2:
        sys.exit(__doc__.strip().splitlines()[2].strip())
    a, b = describe(argv[0]), describe(argv[1])
    fields = ("type", "mode", "uid", "gid", "mtime", "link", "size", "sha256")
    shown = 0
    for name in sorted(set(a) | set(b)):
        if name not in b:
            print(f"only in A: {name}")
        elif name not in a:
            print(f"only in B: {name}")
        elif a[name] != b[name]:
            diffs = [f"{f}: {x} != {y}" for f, x, y in zip(fields, a[name], b[name]) if x != y]
            print(f"differs: {name}: " + "; ".join(diffs))
        else:
            continue
        shown += 1
        if shown >= 200:
            print("... (more differences not shown)")
            break
    if shown == 0:
        print("tardiff: the members are identical; the difference is in the tar or gzip stream itself")


if __name__ == "__main__":
    main(sys.argv[1:])
