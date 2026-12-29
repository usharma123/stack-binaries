# stack-binaries

Build recipes and release tarballs for the service binaries that Stack's presets install:

- **PostgreSQL** 15, 16, 17, 18 and 19 for the `postgres` preset, each with
  [pgvector](https://github.com/pgvector/pgvector) and the contrib extensions, and
- **Valkey** for the `redis` preset (8.1.12; Valkey keeps the `redis-server` and `redis-cli`
  names as links, so the preset and project tasks keep working).

Each recipe builds one relocatable tree from the official, digest-pinned upstream source and
packs it as one reproducible `.tar.gz` with a `.sha256` beside it. Stack does not trust a
tarball because of where it came from: it installs a tarball only when the tarball's SHA-256
equals the digest recorded in its lock file.

## Layout

| Path | What it is |
| --- | --- |
| `postgres/` | PostgreSQL recipe: `build-macos.sh` / `build-macos-body.sh` (macOS), `build-linux.sh` / `build-linux-body.sh` (Linux, glibc), `<major>.env` (the PostgreSQL release and revision), `versions.env` (the other pinned sources, ICU rule), `bump.sh` (writes `<major>.env` for a new release), `compat/` (data-directory compatibility checks), `README.md` |
| `valkey/` | Valkey recipe (macOS and Linux): `build.sh` (launcher), `build-body.sh` (the build), `version.env` (the Valkey release and revision), `compat/`, `README.md`, `VERSION-MAPPING.md` (how existing `redis` version requests map to Valkey 8) |
| `tools/reprotar.py` | Shared deterministic packer and archive validator |
| `tools/notices.py` | Collects the licence notices that exist only as comments in the sources |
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
# PostgreSQL 18.7, revision 1 -> <out>/postgresql-18.7-1-macos-arm64.tar.gz (+ .sha256)
PG_MAJOR=18 JOBS=2 postgres/build-macos.sh <work dir> <out dir>

# Valkey 8.1.12, revision 1 -> <out>/valkey-8.1.12-1-macos-arm64.tar.gz (+ .sha256)
JOBS=2 valkey/build.sh <work dir> <out dir>
```

- `<work dir>` must be absent or empty, and its path must not contain whitespace. Every run is
  a release build from nothing; there is no reuse or repack mode. `make` runs under
  `nice -n 10` with `JOBS` jobs (default 2).
- One build per target at a time: each launcher takes a lock
  (`/private/tmp/stack-binaries.postgres-<major>.lock` or `.valkey.lock`, `/tmp/...` on Linux)
  and a second invocation fails at once. A lock or build root left by a run that died is reported with the command to
  remove it; nothing is removed automatically.
- The launcher always re-executes the build body under `env -i` with a short allowlist
  (`HOME`, `JOBS`, and for Postgres `PG_MAJOR` and `KEEP_BUILD_ROOT`). The body refuses to run any other way.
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
no push trigger). A target is one PostgreSQL major (`postgres-15` to `postgres-19`) or `valkey`.
Jobs, per target:

1. **plan** (one job for the run): the targets and the release tag of each (`ci/plan.sh`, from the
   values the recipes read). Every later job takes the exact file names from these tags. A pull
   request builds what its files can affect: `postgres/17.env` only `postgres-17`, `valkey/` only
   `valkey`, the shared recipe every PostgreSQL major, `ci/` and the workflow everything,
   documentation nothing. A manual run builds its `targets` input: by default every target whose
   tag does not exist yet.
1. **build**: each target on each platform, **twice**, in separate jobs on separate runners
   (6 jobs). The two attempts use different work-directory paths.
   - `macos-arm64`: runner `macos-15`, with a fixed Xcode (`XCODE_VERSION` in the workflow;
     the job fails if the image lacks it).
   - `linux-x64` (`ubuntu-24.04`) and `linux-arm64` (`ubuntu-24.04-arm`): inside the
     `almalinux:8.10` container, pinned by digest. The build tools come from AlmaLinux's
     signed repositories (plus EPEL for `patchelf`); `toolchain.txt` in each build artifact
     records every installed package.
1. **compare** (3 jobs): the two builds of each tarball must have the same SHA-256, or the
   job fails and prints the toolchain differences and a member-by-member archive diff
   (`ci/compare.sh`, `ci/tardiff.py`). It also refuses any file that is not part of the build, and
   checks the `.sha256` sibling, the layout (one top directory, `bin/`,
   `share/licenses/<component>/`, Valkey's `redis-server` and `redis-cli` links) and every licence
   file in `ci/expected-licenses.txt` (`ci/check-archive.py`).
1. **smoke** (5 jobs): on a clean runner, the tarball is unpacked into a fresh directory and
   moved to another name, then (`ci/smoke.sh`):
   - library checks: no binary may load a library from outside the tree except those
     `ci/system-libs.txt` allows (macOS: the documented `/usr/lib` libraries; Linux: glibc
     only). `ci/check-tree.sh` reads the binaries (`readelf`/`otool`), `ci/check-ldd.sh` asks
     the dynamic loader;
   - glibc floor: no Linux binary may require a glibc symbol version newer than **2.28**
     (`GLIBC_MAX`; `readelf -V`), and every Linux tarball is also run in a bare AlmaLinux 8
     container (glibc 2.28), unprivileged and without network;
   - Postgres: `initdb`, start, a query, `SHOW server_version`, `CREATE EXTENSION` for `pgcrypto`,
     `uuid-ossp` and `vector` (a query that uses an HNSW index and one that uses an IVFFlat index),
     the ICU collator version, an XPath query, a clean stop;
   - Valkey: start, `PING` (also through `redis-cli`), `SET`/`GET`, the reported version,
     SIGTERM and a clean exit.
1. **manifest** (one for the run): collects one build of each planned tarball (the other is
   byte-identical), fails if a file is missing or not planned, and writes `release-assets`: one
   directory per release with the tarballs, their `.sha256` files and `<tag>-manifest.json` (every
   asset's name, SHA-256, size and URL).
1. **release** (one for the run): see below. It never runs on pull requests.

Every action is pinned to a full commit SHA, the workflow's default token permissions are
none (`contents: read` for the jobs that check out, `contents: write` only in the release
job), checkouts do not keep credentials, and no secret reaches a build job. Every source
archive the recipes download is checked against a digest pinned in this repository (SHA-512 for
ICU, SHA-256 for the others) and, except zlib and pgvector, against the one upstream publishes.

One PostgreSQL major takes about 63 runner minutes (17 of them macOS), Valkey about 11 (measured
on the first release run), so about 5 h 15 min for the five majors and 5 h 25 min for everything.
The runners are free for a public repository. The jobs run side by side, so a run lasts as long
as its slowest build plus the smoke tests, or longer when the macOS jobs (two per target) wait
for runners.

## Releases

A release is cut by a manual run of the **build** workflow on `main` with the `release`
input on; every target of the run becomes a release of its own. The release job runs only if
every build, comparison and smoke test of that same run passed. It publishes nothing if one
of the tags already exists for something else. It makes a draft of every release and checks the name,
size and SHA-256 of all seven files GitHub stored. Only when all drafts are right does it publish
them (never marked "latest"), checking after each that the tag points at the built commit, that
GitHub reports the release as immutable, and that every asset downloads with the right SHA-256. The
`release` GitHub environment can require an approval before the job starts.

Tags and asset URLs, where `<ver>` is the upstream version, or the version and a revision
(`18.7-1`):

```
https://github.com/usharma123/stack-binaries/releases/download/postgres-<ver>/postgresql-<ver>-<platform>.tar.gz
https://github.com/usharma123/stack-binaries/releases/download/postgres-<ver>/postgresql-<ver>-<platform>.tar.gz.sha256
https://github.com/usharma123/stack-binaries/releases/download/valkey-<ver>/valkey-<ver>-<platform>.tar.gz
https://github.com/usharma123/stack-binaries/releases/download/valkey-<ver>/valkey-<ver>-<platform>.tar.gz.sha256
```

`<platform>` is `macos-arm64`, `linux-x64` or `linux-arm64`. Each `.sha256` file is one line,
`<64 hex>  <tarball file name>`. Each release also has `<tag>-manifest.json`. Each tarball
has exactly one top-level directory, named like the file without `.tar.gz`.

- **A published release is never changed.** The scripts never replace a published tag or asset: a
  changed recipe or a fixed library needs a new revision. GitHub enforces this only for releases
  published while the repository's setting "immutable releases" is on. It was off for
  `postgres-17.12` and `valkey-8.1.12`, so GitHub still allows changes to those two. The release job
  fails if GitHub does not report a new release as immutable. To switch the setting on, an owner runs
  `gh api --method PUT repos/usharma123/stack-binaries/immutable-releases`.
- **Tag names are reserved.** Stack lists versions from this repository's Git tags, so
  nothing other than a release may be tagged `postgres-*` or `valkey-*`.
- Nothing should rely on the repository's "latest release".

### Revisions

`PG_REVISION` in `postgres/<major>.env` and `VALKEY_REVISION` in `valkey/version.env` number the
builds of one upstream release: `postgres-18.7-1`, then `postgres-18.7-2` for the same PostgreSQL
with, say, a newer OpenSSL.

- **15, 16, 18 and 19 always have a revision**, from 1. Stack 0.3.1 and older do not see a tag with a
  revision, and resolve `latest`, or no version, to the highest tag without one. A tag
  `postgres-18.7` would move their users from 17 to 18, whose data directory is another format.
  `ci/plan.sh` refuses to build such a release.
- **17 and Valkey have none for a new upstream release** (`postgres-17.13`, `valkey-8.1.13`; leave
  the value empty), so that those Stacks get it too. A rebuild of a release that is already published
  gets one (`postgres-17.12-1`, `valkey-8.1.12-1`). Only a later Stack installs it.

### Publishing a security release

PostgreSQL publishes a new minor release of every supported major on the same day, on dates
announced a year ahead. To publish all of ours that day:

1. `git switch -c postgres-security`
2. `postgres/bump.sh 15.21 16.17 17.13 18.8 19.1` writes the five `postgres/<major>.env` files.
3. For an OpenSSL, ICU, libxml2 or libxslt fix, edit `postgres/versions.env` as well.
4. `git commit -am "Update PostgreSQL" && git push -u origin HEAD && gh pr create --fill`
5. Wait for the checks of the pull request: they build and test all changed majors.
6. `gh pr merge --merge`
7. `gh workflow run build.yml --ref main -f targets=unpublished -f release=true`
8. `gh run watch` until the release job is done, which has then downloaded and checked every asset.
   If it fails, see "A failed release job" below.
9. `git ls-remote --tags origin` lists the five new tags.
10. In a project, `stack compile --update` moves the lock and `stack up` installs the release.

For a library fix between PostgreSQL releases, replace step 2 by raising `PG_REVISION` in each
`postgres/<major>.env` (17 gets one then), and in step 10 expect only Stacks after 0.3.1 to see it.

### A failed release job

The job first makes a draft of every release and checks it, and only then publishes one after the
other. GitHub cannot publish several at once, so a job that stops in between leaves some published.

- **Run it again:** `gh run rerun <run id> --failed`. It leaves alone what is published, replaces the
  drafts the first attempt left, and publishes the rest from the same files. Step 7 does the same with
  new builds of what is not published yet.
- **"does not report ... as immutable":** the setting was off. Switch it on (see "Releases"), delete
  that one release and its tag (`gh release delete <tag> --cleanup-tag`), then run the job again.
- **"already exists and is not this run's release":** the tag was made by hand or from another commit.
  Find out by whom before anything else; raise the revision to publish.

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
time: the recipe's gate runs the installed tree with that root unavailable. Two fresh builds
of each recipe in different work directories gave byte-identical archives.

**Limit:** by hand this was shown on one macOS arm64 machine only. CI now checks it per
platform on every run (two builds in separate jobs), but only between two runners of the same
image in the same run; reproducibility across Xcode versions, runner images or months apart
is not claimed.

## Licence

This repository's own files (recipes, tools, workflow, documentation) are under the MIT
licence in `LICENSE`. It does **not** cover the software in the tarballs: PostgreSQL, Valkey
and the libraries built into them keep their own licences, whose notices ship in each
tarball under `share/licenses/` and are listed in `THIRD_PARTY.md`.

## Not yet done

- **Intel Mac** (macOS x64): not built or tested.
- **PostgreSQL 14 and older:** not built. PostgreSQL no longer supports them (14.25, of
  12 November 2026, was the last 14), and pgvector 1.0 needs 15.
- **musl** (Alpine): not built. It would need its own build container (for example Alpine),
  a musl variant of every check (`ldd` and the glibc version check do not apply), its own
  platform names and assets, and Stack choosing the asset by C library.
