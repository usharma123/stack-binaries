#!/usr/bin/env python3
"""Collect the verified tarballs of one workflow run into release directories with manifests.

    manifest.py <input dir> <output dir> <repository> <commit> <run url> <tag>...

<input dir> holds the downloaded build artifacts: for every planned tag and platform one
directory build-<target>-<platform>-a with the tarball, its .sha256 sibling and toolchain.txt, the
files ci/compare.sh compared. Fails if any file is missing or not one of these. For each release
it writes <output dir>/<tag>/ containing

    <prefix>-<version>-<platform>.tar.gz           for macos-arm64, linux-x64, linux-arm64
    <prefix>-<version>-<platform>.tar.gz.sha256    "<64 hex>  <tarball name>\\n"
    <tag>-manifest.json                            every other file's name, sha256, size, URL

where the tag is postgres-<version> or valkey-<version>, the prefix postgresql or valkey, and a
version may end in a revision (18.7-1). Fails if a .sha256 sibling does not match its tarball.
"""
import hashlib
import json
import os
import re
import shutil
import sys

PLATFORMS = ("macos-arm64", "linux-x64", "linux-arm64")


def die(msg):
    print(f"manifest: {msg}", file=sys.stderr)
    sys.exit(1)


def main(argv):
    if len(argv) < 6:
        sys.exit(__doc__.strip().splitlines()[2].strip())
    src, dst, repository, commit, run_url, *tags = argv
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        die(f"commit {commit!r} is not a full SHA-1")
    if os.path.exists(dst):
        die(f"{dst} already exists")
    tarballs = {}
    for tag in tags:
        tool, _, version = tag.partition("-")
        target = f"{tool}-{version.split('.')[0]}" if tool == "postgres" else tool
        for platform in PLATFORMS:
            name = f"{tag.replace('postgres-', 'postgresql-', 1)}-{platform}.tar.gz"
            tarballs[tag, platform] = os.path.join(src, f"build-{target}-{platform}-a", name)
    want = {f for t in tarballs.values() for f in (t, t + ".sha256", os.path.join(os.path.dirname(t), "toolchain.txt"))}
    have = {os.path.join(parent, f) for parent, _, files in os.walk(src) for f in files}
    if have != want:
        die(f"missing {sorted(want - have)}, not planned {sorted(have - want)}")
    for tag in tags:
        out = os.path.join(dst, tag)
        os.makedirs(out)
        assets = []
        for platform in PLATFORMS:
            path = tarballs[tag, platform]
            for f in (path, path + ".sha256"):
                with open(f, "rb") as fh:
                    content = fh.read()
                digest = hashlib.sha256(content).hexdigest()
                name = os.path.basename(f)
                if f == path:
                    sidecar = f"{digest}  {name}\n".encode()
                elif content != sidecar:
                    die(f"{name} does not match its tarball")
                shutil.copyfile(f, os.path.join(out, name))
                assets.append({
                    "name": name,
                    "platform": platform,
                    "sha256": digest,
                    "size": len(content),
                    "url": f"https://github.com/{repository}/releases/download/{tag}/{name}",
                })
        manifest = {
            "schema": 1,
            "tag": tag,
            "tool": tag.partition("-")[0],
            "version": tag.partition("-")[2],
            "repository": repository,
            "commit": commit,
            "workflow_run": run_url,
            "assets": sorted(assets, key=lambda a: a["name"]),
        }
        with open(os.path.join(out, f"{tag}-manifest.json"), "w", encoding="utf-8") as fh:
            json.dump(manifest, fh, indent=2, sort_keys=True)
            fh.write("\n")
        for a in manifest["assets"]:
            print(f"{tag}  {a['name']}  {a['size']}  {a['sha256']}")


if __name__ == "__main__":
    main(sys.argv[1:])
