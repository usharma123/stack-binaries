#!/usr/bin/env python3
"""Print the licence notices that exist only as comments in C sources.

    notices.py <dir or file>...

Each comment block that grants a licence, or names the public domain, is printed once, below the
files that carry it. Directories are searched to any depth, except tests. Fails if there is none.
"""
import os
import re
import sys

COMMENT = re.compile(r"/\*.*?\*/|(?:^[ \t]*//[^\n]*\n)+", re.S | re.M)
NOTICE = re.compile(
    r"redistribution and use|permission is (?:hereby )?granted|rights are granted|permission to use|boost software license"
    r"|(?:in|to|into) the public domain|disclaims? copyright|freely distribut",
    re.I)
SOURCE = (".c", ".h", ".y", ".l", ".cpp", ".S", ".inc")


def sources(path):
    if os.path.isfile(path):
        yield path
    for parent, dirs, files in os.walk(path):
        dirs[:] = sorted(d for d in dirs if d not in ("test", "tests"))
        yield from (os.path.join(parent, f) for f in sorted(files) if f.endswith(SOURCE))


def main(paths):
    found = {}
    for path in paths:
        root = os.path.dirname(os.path.abspath(path))
        for name in sources(path):
            with open(name, encoding="utf-8", errors="replace") as fh:
                text = fh.read()
            for block in COMMENT.findall(text):
                if NOTICE.search(block):
                    files = found.setdefault(re.sub(r"[\s*/]+", " ", block), (block.strip("\n"), []))[1]
                    files.append(os.path.relpath(os.path.abspath(name), root))
    if not found:
        sys.exit(f"notices: none in {' '.join(paths)}")
    for block, files in found.values():
        sys.stdout.buffer.write("\n".join([*dict.fromkeys(files), block, "", ""]).encode())


if __name__ == "__main__":
    main(sys.argv[1:])
