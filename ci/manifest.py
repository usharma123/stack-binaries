#!/usr/bin/env python3
"""Collect the verified tarballs of one workflow run into release directories with manifests.

    manifest.py <input dir> <output dir> <repository> <commit> <run url>

<input dir> holds the downloaded build artifacts (searched recursively for *.tar.gz, each
with its .sha256 sibling). For each tool it writes <output dir>/<tag>/ containing

    <prefix>-<version>-<platform>.tar.gz           for macos-arm64, linux-x64, linux-arm64
    <prefix>-<version>-<platform>.tar.gz.sha256    "<64 hex>  <tarball name>\\n"
    <tag>-manifest.json                            every other file's name, sha256, size, URL

where the tag is postgres-<version> or valkey-<version> and the prefix postgresql or valkey.
Fails unless each tool has exactly one version and exactly one tarball per platform, and
every .sha256 sibling matches its tarball.
"""
import hashlib
import json
import os
import re
import shutil
import sys

TOOLS = {"postgresql": "postgres", "valkey": "valkey"}  # asset prefix -> tag prefix
PLATFORMS = ("macos-arm64", "linux-x64", "linux-arm64")
NAME = re.compile(r"(postgresql|valkey)-(\d[0-9A-Za-z.]*)-(macos-arm64|linux-x64|linux-arm64)\.tar\.gz")


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def die(msg):
    print(f"manifest: {msg}", file=sys.stderr)
    sys.exit(1)


def main(argv):
    if len(argv) != 5:
        sys.exit(__doc__.strip().splitlines()[2].strip())
    src, dst, repository, commit, run_url = argv
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        die(f"commit {commit!r} is not a full SHA-1")
    found = {}
    for dirpath, _, files in os.walk(src):
        for f in files:
            m = NAME.fullmatch(f)
            if not m:
                continue
            prefix, version, platform = m.groups()
            key = (prefix, platform)
            if key in found:
                die(f"two tarballs for {prefix} {platform}: {found[key][1]} and {os.path.join(dirpath, f)}")
            found[key] = (version, os.path.join(dirpath, f))
    if os.path.exists(dst):
        die(f"{dst} already exists")
    for prefix, tag_prefix in TOOLS.items():
        versions = {found[(prefix, p)][0] for p in PLATFORMS if (prefix, p) in found}
        missing = [p for p in PLATFORMS if (prefix, p) not in found]
        if missing:
            die(f"{prefix}: no tarball for {', '.join(missing)}")
        if len(versions) != 1:
            die(f"{prefix}: several versions {sorted(versions)}")
        version = versions.pop()
        tag = f"{tag_prefix}-{version}"
        out = os.path.join(dst, tag)
        os.makedirs(out)
        assets = []
        for platform in PLATFORMS:
            path = found[(prefix, platform)][1]
            name = os.path.basename(path)
            digest = sha256(path)
            with open(path + ".sha256", "rb") as fh:
                sidecar = fh.read()
            if sidecar != f"{digest}  {name}\n".encode():
                die(f"{name}.sha256 does not match {name} ({digest})")
            for f in (name, name + ".sha256"):
                shutil.copyfile(os.path.join(os.path.dirname(path), f), os.path.join(out, f))
                assets.append({
                    "name": f,
                    "platform": platform,
                    "sha256": sha256(os.path.join(out, f)),
                    "size": os.path.getsize(os.path.join(out, f)),
                    "url": f"https://github.com/{repository}/releases/download/{tag}/{f}",
                })
        manifest = {
            "schema": 1,
            "tag": tag,
            "tool": tag_prefix,
            "version": version,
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
