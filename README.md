# stack-binaries

Build recipes and, later, release tarballs for the service binaries that Stack's presets
install:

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
| `postgres/` | PostgreSQL recipe for macOS: `build-macos.sh` (launcher), `build-macos-body.sh` (the build), `versions.env` (pinned sources, ICU rule), `compat/` (data-directory compatibility checks), `README.md` |
| `valkey/` | Valkey recipe: `build.sh` (launcher), `build-body.sh` (the build), `compat/`, `README.md`, `VERSION-MAPPING.md` (how existing `redis` version requests map to Valkey 8) |
| `tools/reprotar.py` | Shared deterministic packer and archive validator |

Each recipe's own README has the details: dependency choices, every check the build makes,
and the compatibility results.

## Building (macOS arm64)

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
  (`/private/tmp/stack-binaries.<recipe>.lock`) and a second invocation fails at once. A lock
  or build root left by a run that died is reported with the command to remove it; nothing is
  removed automatically.
- The launcher always re-executes the build body under `env -i` with a short allowlist
  (`HOME`, `JOBS`, and for Postgres `KEEP_BUILD_ROOT`). The body refuses to run any other way.
- Before publishing, each build validates the archive itself and runs a moved-tree gate:
  the archive is extracted elsewhere, made read-only, and the build tree hidden, then the
  server is started from it (Postgres: `initdb`, extensions, a named time zone, the ICU
  collator version; Valkey: `redis-server`/`redis-cli` by those names).

## Publication rule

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

**Limit:** this was shown on one macOS arm64 machine only. Reproducibility across machines,
Xcode versions or macOS versions has not been tested.

Build results from the reviewed recipes (macOS arm64). These are **build results, not
published releases**; nothing has been released from this repository yet.

| Tarball | Bytes | SHA-256 |
| --- | --- | --- |
| `postgresql-17.12-macos-arm64.tar.gz` | 28,418,287 | `7ff9bc1972af712f5919bf8337401f3e7bb1ce74bb6710483ef8d390d53d662c` |
| `valkey-8.1.12-macos-arm64.tar.gz` | 1,148,018 | `c6854681d54baf5f69588234daae3d324061c53c4a4935db82232dc768e60edb` |

The Postgres archive contains `BUILD-INFO.txt`, whose first line names the recipe script by
its path. In this repository that path is `postgres/build-macos.sh`, so a build from this
repository will give a different Postgres archive than the one above. Repacking the reviewed
tree with only that line changed gives 28,418,288 bytes, SHA-256
`303ffdb2998f982e61344164ee0c3b2466feadacdeabf4e6f8c2d6317e190f50`. That digest is a
prediction and has not been built. The Valkey archive names no path and is unaffected.

## Not yet done

- **Linux x64 / arm64:** no Linux build has run. The Linux-specific checks (`readelf` NEEDED
  and RPATH/RUNPATH, `/tmp` lock path, GNU `stat`) are written but have never been
  exercised, and Postgres has no Linux recipe yet (see `postgres/README.md`).
- **Intel Mac** (macOS x64): not built or tested.
- **Other PostgreSQL majors:** only 17 has a recipe.
- **CI and release publishing:** no CI workflow, no release process; tarballs are not
  published anywhere yet.
- **Licence:** no licence has been chosen for this repository yet, so there is no LICENSE
  file. The shipped trees carry the upstream licence notices of PostgreSQL, Valkey and every
  vendored dependency under `share/licenses/`.
