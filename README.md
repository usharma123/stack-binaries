# stack-binaries

Build recipes and release tarballs for the service binaries that Stack's presets install:

- **PostgreSQL** for the `postgres` preset (17.12 so far), and
- **Valkey** for the `redis` preset (8.1.12; Valkey keeps the `redis-server` and `redis-cli`
  names as links, so the preset and project tasks keep working).

Each recipe builds one relocatable tree from the official, digest-pinned upstream source and
packs it as one reproducible `.tar.gz` with a `.sha256` beside it. Stack does not trust a
tarball because of where it came from: it installs a tarball only when the tarball's SHA-256
equals the digest recorded in its lock file.

## Layout

| Path | What it is |
| --- | --- |
| `postgres/` | PostgreSQL recipe: `build-macos.sh` / `build-macos-body.sh` (macOS), `build-linux.sh` / `build-linux-body.sh` (Linux, glibc), `versions.env` (pinned sources, ICU rule), `compat/` (data-directory compatibility checks), `README.md` |
| `valkey/` | Valkey recipe (macOS and Linux): `build.sh` (launcher), `build-body.sh` (the build), `compat/`, `README.md`, `VERSION-MAPPING.md` (how existing `redis` version requests map to Valkey 8) |
| `tools/reprotar.py` | Shared deterministic packer and archive validator |
| `.github/workflows/build.yml` | CI: builds, reproducibility check, smoke tests, manifest, release |
| `ci/` | The scripts and data the workflow runs (see "CI builds") |
| `THIRD_PARTY.md` | Every component in the tarballs, its version, licence and source |
| `LICENSE` | MIT, for this repository's own files only (see "Licence") |

Each recipe's own README has the details: dependency choices, every check the build makes,
and the compatibility results.

## Building by hand (macOS arm64)

Requirements: Xcode command-line tools (`clang`, the macOS SDK, `otool`, `codesign`), the
system `/usr/bin/python3`, and network access to the upstream download sites. Nothing from
Homebrew, MacPorts or conda is used: each build runs in an emptied environment with an
explicit `PATH`.

```sh
# PostgreSQL 17.12 -> <out>/postgresql-17.12-macos-arm64.tar.gz (+ .sha256)
JOBS=2 postgres/build-macos.sh <work dir> <out dir>

# Valkey 8.1.12 -> <out>/valkey-8.1.12-macos-arm64.tar.gz (+ .sha256)
JOBS=2 valkey/build.sh <work dir> <out dir>
```

- `<work dir>` must be absent or empty, and its path must not contain whitespace. Every run is
  a release build from nothing; there is no reuse or repack mode. `make` runs under
  `nice -n 10` with `JOBS` jobs (default 2).
- One build per recipe at a time: each launcher takes a lock
  (`/private/tmp/stack-binaries.<recipe>.lock`, `/tmp/...` on Linux) and a second invocation
  fails at once. A lock or build root left by a run that died is reported with the command to
  remove it; nothing is removed automatically.
- The launcher always re-executes the build body under `env -i` with a short allowlist
  (`HOME`, `JOBS`, and for Postgres `KEEP_BUILD_ROOT`). The body refuses to run any other way.
- Before publishing, each build validates the archive itself and runs a moved-tree gate:
  the archive is extracted elsewhere, made read-only, and the build tree hidden, then the
  server is started from it (Postgres: `initdb`, extensions, a named time zone, the ICU
  collator version; Valkey: `redis-server`/`redis-cli` by those names).

Linux tarballs are built only in CI, inside AlmaLinux 8 (`ci/linux-build.sh` installs the
tools and runs `postgres/build-linux.sh` or `valkey/build.sh` as an unprivileged user). A
Linux build on a newer distribution would produce binaries that need that distribution's
newer glibc.

## CI builds

`.github/workflows/build.yml` runs on every pull request and on manual dispatch (no schedule,
no push trigger). Jobs:

1. **build**: each recipe on each platform, **twice**, in separate jobs on separate runners
   (12 jobs). The two attempts use different work-directory paths.
   - `macos-arm64`: runner `macos-15`, with a fixed Xcode (`XCODE_VERSION` in the workflow;
     the job fails if the image lacks it).
   - `linux-x64` (`ubuntu-24.04`) and `linux-arm64` (`ubuntu-24.04-arm`): inside the
     `almalinux:8.10` container, pinned by digest. The build tools come from AlmaLinux's
     signed repositories (plus EPEL for `patchelf`); `toolchain.txt` in each build artifact
     records every installed package.
2. **compare** (6 jobs): the two builds of each tarball must have the same SHA-256, or the
   job fails and prints the toolchain differences and a member-by-member archive diff
   (`ci/compare.sh`, `ci/tardiff.py`). It also checks the `.sha256` sibling, the layout (one
   top directory, `bin/`, `share/licenses/<component>/`, Valkey's `redis-server` and
   `redis-cli` links) and every licence file in `ci/expected-licenses.txt`
   (`ci/check-archive.py`).
3. **smoke** (10 jobs): on a clean runner, the tarball is unpacked into a fresh directory and
   moved to another name, then (`ci/smoke.sh`):
   - library checks: no binary may load a library from outside the tree except those
     `ci/system-libs.txt` allows (macOS: the documented `/usr/lib` libraries; Linux: glibc
     only). `ci/check-tree.sh` reads the binaries (`readelf`/`otool`), `ci/check-ldd.sh` asks
     the dynamic loader;
   - glibc floor: no Linux binary may require a glibc symbol version newer than **2.28**
     (`GLIBC_MAX`; `readelf -V`), and every Linux tarball is also run in a bare AlmaLinux 8
     container (glibc 2.28), unprivileged and without network;
   - Postgres: `initdb`, start, a query, `SHOW server_version`, `CREATE EXTENSION pgcrypto`
     and `uuid-ossp`, the ICU collator version, an XPath query, a clean stop;
   - Valkey: start, `PING` (also through `redis-cli`), `SET`/`GET`, the reported version,
     SIGTERM and a clean exit.
4. **manifest**: collects one build of each tarball (the other is byte-identical) into
   `release-assets`, one directory per release with the tarballs, their `.sha256` files and
   `<tag>-manifest.json` (every asset's name, SHA-256, size and URL).
5. **release**: see below. It never runs on pull requests.

Every action is pinned to a full commit SHA, the workflow's default token permissions are
none (`contents: read` for the jobs that check out, `contents: write` only in the release
job), checkouts do not keep credentials, and no secret reaches a build job. Every source
archive the recipes download is checked against a SHA-256 pinned in this repository (and,
except zlib, against the digest upstream publishes).

## Releases

A release is cut by a manual run of the **build** workflow on `main` with the `release`
input set to `postgres`, `valkey` or `both`. The release job runs only if every build,
comparison and smoke test of that same run passed. It refuses to run if the tag already
exists or any release (draft included) uses it, creates a draft with the verified files,
checks the stored assets against the manifest, publishes it (never marked "latest"), and
then downloads every asset from its public URL to check its SHA-256. The `release` GitHub
environment can require an approval before the job starts.

One release per tool version. Tags and asset URLs:

```
https://github.com/usharma123/stack-binaries/releases/download/postgres-<ver>/postgresql-<ver>-<platform>.tar.gz
https://github.com/usharma123/stack-binaries/releases/download/postgres-<ver>/postgresql-<ver>-<platform>.tar.gz.sha256
https://github.com/usharma123/stack-binaries/releases/download/valkey-<ver>/valkey-<ver>-<platform>.tar.gz
https://github.com/usharma123/stack-binaries/releases/download/valkey-<ver>/valkey-<ver>-<platform>.tar.gz.sha256
```

`<platform>` is `macos-arm64`, `linux-x64` or `linux-arm64`. Each `.sha256` file is one line,
`<64 hex>  <tarball file name>`. Each release also has `<tag>-manifest.json`. Each tarball
has exactly one top-level directory, named like the file without `.tar.gz`.

- **Releases are immutable.** A published tag and its assets are never replaced. Rebuilding
  or changing the recipe for a version that is already released is out of scope for now:
  there is no revision scheme, so a fix needs a new upstream version.
- **Tag names are reserved.** Stack lists versions from this repository's Git tags, so
  nothing other than a release may be tagged `postgres-*` or `valkey-*`.
- Nothing should rely on the repository's "latest release".

## Publication rule (local builds)

Outputs are never overwritten. A build fails before it starts if
`<name>.tar.gz` or `<name>.tar.gz.sha256` already exists in the output directory, and prints
the path to remove by hand. At the end, the checksum is put in place **before** the archive,
each with a hard link that refuses any existing name. So an archive's presence implies its
checksum is already there. An interrupted run leaves at most a checksum without an archive,
which the next run reports as an existing output.

## Reproducibility

Archives are packed deterministically: sorted members, owner 0:0, every mtime set to the
release's `SOURCE_DATE_EPOCH`, normalised modes, `gzip -n`. The caller's work and output
directories never reach the binaries. Postgres is built under one fixed internal root, which
stays in the tree as strings (`pg_config`, OpenSSL's module paths) and is not needed at run
time: the recipe's gate runs the installed tree with that root unavailable. Two fresh builds of each recipe in different work directories gave byte-identical
archives.

**Limit:** by hand this was shown on one macOS arm64 machine only. CI now checks it per
platform on every run (two builds in separate jobs), but only between two runners of the same
image in the same run; reproducibility across Xcode versions, runner images or months apart
is not claimed.

Build results from the reviewed recipes (macOS arm64, by hand). These are **build results,
not published releases**.

| Tarball | Bytes | SHA-256 |
| --- | --- | --- |
| `postgresql-17.12-macos-arm64.tar.gz` | 28,418,287 | `7ff9bc1972af712f5919bf8337401f3e7bb1ce74bb6710483ef8d390d53d662c` |
| `valkey-8.1.12-macos-arm64.tar.gz` | 1,148,018 | `c6854681d54baf5f69588234daae3d324061c53c4a4935db82232dc768e60edb` |

The Postgres archive contains `BUILD-INFO.txt`, whose first line names the recipe script by
its path. In this repository that path is `postgres/build-macos.sh`, so a build from this
repository will give a different Postgres archive than the one above. Repacking the reviewed
tree with only that line changed gives 28,418,288 bytes, SHA-256
`303ffdb2998f982e61344164ee0c3b2466feadacdeabf4e6f8c2d6317e190f50`. That digest is a
prediction and has not been built. The Valkey archive names no path and is unaffected. A CI
build uses another Xcode than the hand build, so its digests may differ from both.

## Licence

This repository's own files (recipes, tools, workflow, documentation) are under the MIT
licence in `LICENSE`. It does **not** cover the software in the tarballs: PostgreSQL, Valkey
and the libraries built into them keep their own licences, whose notices ship in each
tarball under `share/licenses/` and are listed in `THIRD_PARTY.md`.

## Not yet done

- **First CI run:** the workflow and the Linux recipes have not run yet. The Linux-specific
  steps (`build-linux-body.sh`, the Valkey recipe's `readelf` checks, the CI checks) have
  never been exercised.
- **Intel Mac** (macOS x64): not built or tested.
- **Other PostgreSQL majors:** only 17 has a recipe.
- **musl** (Alpine): not built. It would need its own build container (for example Alpine),
  a musl variant of every check (`ldd` and the glibc version check do not apply), its own
  platform names and assets, and Stack choosing the asset by C library.
