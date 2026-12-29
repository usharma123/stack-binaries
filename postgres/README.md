# Relocatable Postgres build

The recipe this repository runs to publish relocatable Postgres trees (Stack's plan: Stack
issue #69, experiment E4). macOS is implemented and tested on arm64; the Linux recipe
(`build-linux.sh`) runs in CI. Paths below are
relative to the repository root.

| File | What it is |
|---|---|
| `postgres/<major>.env` | The PostgreSQL release of a major (15 to 18), its digest, its revision (see the top-level README, "Revisions") and `SOURCE_DATE_EPOCH` |
| `postgres/versions.env` | The other pinned upstream sources with the digests upstream publishes, the ICU rule |
| `postgres/bump.sh` | Writes `<major>.env` for new PostgreSQL releases |
| `postgres/build-macos.sh` | The launcher: takes the recipe lock, then always `exec env -i <allowlist>` the build body |
| `postgres/build-macos-body.sh` | The build (refuses to run unless the launcher started it): download, verify, build deps and Postgres, make relocatable, check, pack twice, validate the archive, moved-tree gate, publish |
| `postgres/build-linux.sh`, `postgres/build-linux-body.sh` | The same for Linux (x86_64, aarch64; glibc): see "Linux x64 / arm64 (glibc)" below |
| `tools/reprotar.py` | Deterministic packer and archive validator (shared with the Valkey recipe) |
| `postgres/compat/seed.sql` | Fixture written with the **old** (conda) server: ICU, libc and default collations, text indexes, timestamps, jsonb, lz4 TOAST, extensions |
| `postgres/compat/crash.sql` | Work committed after a checkpoint, before a kill -9 (crash-recovery case) |
| `postgres/compat/verify.sql` | Assertions, each raising on failure, for the scenario psql passes as `scenario`. `clean`: exactly the 400 seeded rows, none touched. `crash`: exactly 450 rows, the 50 inserted rows present as written, the 40 updated rows (and only they) carrying the new value. In both, every fixture value is checked: each seeded row's names, email, timestamps, jsonb, hstore, ltree and lz4 blob against `seed.sql`'s formula and its password against its plaintext `pw<g>`, and each crash-inserted row against `crash.sql`'s literals. Stored and actual collation versions are equal (null-safe, every collation and database). Every lz4 value decodes to the seed formula. Extensions load and work. GIN, GiST, hash and B-tree results equal a sequential-scan baseline, with the index shown in the plan. `amcheck` B-tree parent checks (heapallindexed) and zero `verify_heapam` rows. Then `fact` lines to compare between builds. |
| `postgres/compat/open-cluster.sh` | `open-cluster.sh <clean\|crash> <tree> <data copy> <port> <out prefix> <expected facts>`, every argument required. Start a tree on a copy of a data directory the way Stack's preset does, run `verify.sql`, stop with SIGINT. Fails on a readiness timeout, a failed assertion, a non-zero server exit, an unclean shutdown, any WARNING/ERROR/FATAL/PANIC in the server log, or facts that differ from the expected file. An exit trap stops the server. |

## Usage

```sh
PG_MAJOR=18 JOBS=2 postgres/build-macos.sh <work dir> <output dir>
# -> <output dir>/postgresql-18.7-1-macos-arm64.tar.gz (+ .sha256)
```

- **One build of a major at a time.** `PG_MAJOR` chooses the major (default 17). The launcher's
  first act is an atomic `mkdir` of `/private/tmp/stack-binaries.postgres-<major>.lock`. The build
  holds it through build, gate, packing, publication and cleanup, and its exit trap (also on
  SIGINT/SIGTERM/SIGHUP) removes it last. Every trap action is guarded by a flag or name the run
  set when it created that thing (the build root, the gate directory, the run-unique output
  names), so a refused run touches nothing it did not make. A second invocation fails at once,
  naming the lock and the holder's pid. The launcher locates its body (with `CDPATH` unset and
  `cd`'s output discarded) and checks it exists before taking the lock.
  A lock left by a run that died, a leftover build root or a leftover
  `<build root>.unavailable` is an error with the `rm -rf` command printed; nothing is ever
  removed automatically.
- **Release builds only.** `<work dir>` must be absent or empty (its path may not contain
  whitespace), and the fixed build root `/private/tmp/stack-binaries/postgresql-<ver>-macos-<arch>`
  must not exist. Every dependency and Postgres itself are built in the same invocation. There
  is no reuse, skip or repack mode. The build root is removed on exit; `KEEP_BUILD_ROOT=1`
  keeps it for debugging only (the next build then refuses until it is removed).
- **Fixed environment.** `build-macos.sh` is only a launcher: it always replaces itself with
  `env -i HOME JOBS KEEP_BUILD_ROOT PG_MAJOR build-macos-body.sh <marker> ...`; there is no variable
  that skips this. The marker is a file in the lock directory holding the launcher's pid,
  which `exec` keeps. The body refuses to run without it, and refuses any exported variable
  outside the allowlist (bash's own `PWD` and `SHLVL` aside), so it cannot be started from a
  caller's environment. It validates `JOBS` (a positive integer) and `KEEP_BUILD_ROOT` (0 or
  1), unsets `SDKROOT`, `DEVELOPER_DIR`, `CONFIG_SITE`, `MAKEFLAGS`, `CFLAGS` and the rest
  again, and sets `PATH=/usr/bin:/bin:/usr/sbin:/sbin`,
  `CC=/usr/bin/clang`, `SDKROOT` (from `xcrun --sdk macosx`) and
  `MACOSX_DEPLOYMENT_TARGET=11.0`. Nothing from Homebrew, MacPorts or conda can be found.
- **Downloads** use `curl -q --proto '=https' --proto-redir '=https'` into a temporary name.
  Each file is checked against the pinned digest **and** the digest upstream publishes at build
  time, and only then renamed.
- **Fixed internal path.** PostgreSQL compiles its prefix into its binaries (`pg_config`,
  path anchors) and OpenSSL its `ENGINESDIR`/`MODULESDIR`. Building in a fixed root makes those
  strings the same on every machine. They are not used at run time: the tree locates itself
  from the executable's path. The build fails if the work or output directory appears
  anywhere in the tree.
- **Reproducible archive.** `tools/reprotar.py pack`: members sorted by name, owner/group 0
  with no names, every mtime `SOURCE_DATE_EPOCH` (from `<major>.env`: the newest file in the
  source tarball), modes 0755 (directories and executables) or 0644, links 0777. Then
  `gzip -n -9` (no name, no timestamp). The stage is packed twice and the two archives must
  be byte-identical.
- **Reproducible build.** Besides the archive, the binaries are reproducible: the fixed build
  root keeps compiled-in paths constant, and `SOURCE_DATE_EPOCH` is exported so OpenSSL's
  `built on:` string is the pinned date (it was the only file that differed between two
  builds before). Two fresh builds in different work directories on this machine gave the
  same archive: macOS arm64, 28,418,287 bytes, SHA-256
  `7ff9bc1972af712f5919bf8337401f3e7bb1ce74bb6710483ef8d390d53d662c`. That build predates this
  repository's layout; the top-level README explains why a fresh build here gives another
  digest.
- **Archive validation** (`reprotar.py validate`, on the archive, not the stage, with blunt
  rules and no path normalisation): a gzip header with no name or timestamp; one top
  directory; member names with no empty, `.` or `..` component and no leading `/`; every
  member's ancestors present as directory members; only directories, regular files and
  symbolic links (no hard links); every link target a plain sibling name (no `/`) of a member
  in the same directory, chains ending at a regular file; no setuid/setgid/sticky bits; the normalised modes, owner and mtime; sorted order;
  `BUILD-INFO.txt`, `bin/postgres`, `bin/initdb`, the vendored ICU and OpenSSL libraries and
  every licence notice present.
- **Moved-tree gate.** The archive is extracted under another name and made read-only, and
  the build root is renamed away so the original path is unavailable. Then `initdb` runs,
  the server starts, and `pgcrypto` (vendored OpenSSL) and `uuid-ossp` load with a known
  digest. A named time zone (`America/New_York`) must convert correctly, and the ICU collator
  version must equal `ICU_COLLATOR_VERSION`. The server must exit 0 on SIGINT with a clean
  log.
- **Publishing — outputs are never overwritten.** Before building anything, the run fails if
  `<name>.tar.gz` or `<name>.tar.gz.sha256` already exists in `<output dir>`, printing the
  path to remove by hand. At the end, the archive and its checksum are first written under
  names unique to the run (`.<name>.tar.gz.<pid>.<random>`, created with noclobber and
  tracked by the exit trap before creation), the
  SHA-256 computed in a checked assignment (64 hex characters), and then each is linked to
  its final name with Python's `os.link`, which refuses an existing name of any kind
  (file, directory or link) atomically, **checksum first,
  archive last**, while the lock is held. So an archive's presence implies its checksum is
  already there. An interrupted run leaves at most a checksum without an archive, which the
  next run reports as an existing output to clear by hand.

## ICU rule

PostgreSQL trees of every major stay on **ICU major 78** for their whole life (project decision,
2026-12-08). Clusters created by the conda build recorded ICU collation version 153.136
(ICU 78.3) for every ICU collation. A different ICU major changes collator versions, which
gives version-mismatch warnings and can leave indexes on ICU-collated text in the wrong order
until a `REINDEX` and `ALTER COLLATION ... REFRESH VERSION`. `versions.env` records
`ICU_REQUIRED_MAJOR=78` and `ICU_COLLATOR_VERSION=153.136`. The build refuses another ICU
major, and the gate refuses another collator version. Minor ICU updates within 78 are allowed
when the gate passes.

## What ships

- The contrib extensions PostgreSQL builds; for 17 the same 45 as the conda build.
- [pgvector](https://github.com/pgvector/pgvector) (`vector`), compiled against the tree it ships
  in, without options for the build machine's own processor. No PostGIS.
- Only the current minor of each major is published. The `stack.lock` v3-to-v4 migration
  re-locks, so older minors need no tarballs.
- Licence notices in `share/licenses/`: `postgresql/COPYRIGHT`, `icu/LICENSE`,
  `openssl/LICENSE.txt`, `lz4/LICENSE` (the library's BSD-2-Clause), `zstd/LICENSE` and
  `zstd/COPYING` (BSD-3-Clause or GPLv2), `pgvector/LICENSE`.

## Configure choices (what matters for on-disk compatibility)

Read from the current distribution (conda-forge `postgresql 17.12`, installed by mise for
Stack 0.1.28) with `pg_config` and `pg_controldata`:

| Property | conda 17.12 | this build | On-disk relevance |
|---|---|---|---|
| Block size / WAL block / WAL segment | 8192 / 8192 / 16 MiB | same (defaults) | hard: a mismatch refuses to start |
| Date/time storage, float8 by value, max align, identifiers | 64-bit int, by value, 8, 64 | same | hard |
| pg_control version / catalog version | 1700 / 202406281 | same | hard (same minor) |
| Data checksums | off (initdb default in 17) | n/a (cluster property) | none |
| ICU | 78.3, collation version 153.136 | 78.3 vendored, 153.136 | ICU collations and indexes on them: a different collator version gives mismatch warnings and possibly wrong index order |
| Default locale provider / collation | libc, `C.UTF-8` (Stack sets `LC_ALL=C.UTF-8`) | the host's libc | `datcollversion` is empty on macOS; on Linux it is the host's glibc in both cases |
| lz4 | yes (1.11.1) | yes, static (1.11.1) | hard for columns with `COMPRESSION lz4` |
| zstd | yes (1.5.7) | yes, static (1.5.7) | WAL compression and backups only |
| OpenSSL | 3.6.5 | 3.6.5, vendored dylibs | pgcrypto and sslinfo; not stored format |
| uuid | e2fs | e2fs (macOS libSystem) | uuid-ossp |
| libxml2 / libxslt | conda 2.15.4 / 1.1.45 | macOS system libraries | xml type functions, xml2 extension |
| readline | conda readline + libedit | macOS libedit | psql only |
| GSSAPI, LDAP, NLS | yes | **dropped** (accepted) | authentication and message translation only; Stack uses trust on loopback |
| tzdata | `--with-system-tzdata=<conda prefix>/share/zoneinfo` (absolute path) | bundled `share/timezone` | names must resolve; the bundled data has every IANA name |
| Contrib extensions | 45 control files, no third-party ones (no pgvector, PostGIS) | the same 45, and `vector` | `CREATE EXTENSION` in existing databases |

## Dependency strategy

* **Vendored dylibs, `@rpath`**: ICU (`libicuuc`, `libicui18n`, `libicudata` .78) and OpenSSL
  (`libssl.3`, `libcrypto.3`). ICU is shared to keep one copy of its ~32 MB of data (postgres
  and initdb both link it). OpenSSL is shared because libpq's build refuses a libpq that
  references `atexit`/`pthread_exit`, which static `libcrypto` brings in (`init.c`,
  `thread_posix.c`). That was attempt 1's failure.
* **Static**: lz4 and zstd.
* **macOS system libraries** (`/usr/lib`, present on every Mac): libSystem (including uuid),
  zlib, libedit, libxml2, libxslt, libc++.
* **Dropped**: GSSAPI, LDAP, NLS, PL/Perl, PL/Python, PL/Tcl.

Every Mach-O gets `@rpath` references and an `LC_RPATH` of `@loader_path/../lib` (bin) or
`@loader_path` (lib), is stripped of its debug map and local symbols (`strip -S -x`), and is
re-signed ad hoc. The check step fails the build when:

- `file`, `otool -L`, `otool -l`, `otool -D` or the realpath step (Python's
  `os.path.realpath`, as `/bin/realpath` only exists from macOS 13) fails on any file (failures are fatal, never
  read as "no libraries"), or a listing comes back empty;
- any reference is outside `/usr/lib`, `/System/Library`, `@rpath` or `@loader_path`;
- an `@rpath/<name>` or `@loader_path/<name>` reference does not resolve, through that
  file's own `LC_RPATH`s, to an existing file inside the tree, every symlink on the way (the
  last component's included) resolved;
- an `LC_RPATH` is not relative to the file, a dylib's install name is not
  `@rpath/<its name>`, or a signature is invalid.

Postgres finds `share/` and `lib/` relative to its own executable. The fixed build root
remains as strings (compiled-in `PGBINDIR` anchors, `pg_config --configure`, OpenSSL's
`ENGINESDIR`/`MODULESDIR`), but none is needed at run time; the moved-tree gate proves that
with the root unavailable. The prefix contains `postgresql`,
so the layout is flat (`lib/`, `share/`) like conda's, which `pgtemplate::install_snapshot`
accepts.

## Linux x64 / arm64 (glibc)

`build-linux.sh` / `build-linux-body.sh` follow the macOS recipe step for step (lock,
`env -i`, fixed build root `/tmp/stack-binaries/<name>`, pinned and published digests,
archive validation, moved-tree gate, never-overwrite publication). CI runs them in AlmaLinux 8
(`ci/linux-build.sh`). What differs:

* **Oldest glibc.** Built on AlmaLinux 8 (glibc 2.28) with its system GCC 8.5, so the binaries
  need glibc 2.28 or newer (RHEL/Alma/Rocky 8+, Debian 10+, Ubuntu 20.04+). CI checks that no
  binary requires a glibc symbol version above 2.28 and runs the tree in AlmaLinux 8.
  `pgtemplate` fingerprints the system C library; the tree ships no libc of its own.
* **Only glibc from the system.** Every other library is in the tree or linked statically,
  since a minimal image may lack any of them and their SONAMEs differ between distributions:
  * vendored `.so` files in `lib/`, each under its SONAME: ICU (`libicu{data,uc,i18n}.so.78`),
    OpenSSL (`libssl.so.3`, `libcrypto.so.3`), libxml2 (`libxml2.so.16`), libxslt
    (`libxslt.so.1`);
  * static: lz4, zstd, zlib, libuuid (util-linux's, for uuid-ossp), and libstdc++/libgcc
    inside the ICU libraries (`-static-libstdc++ -static-libgcc`, symbols hidden with
    `--exclude-libs,ALL`);
  * the build host has no zlib, libuuid, libxml2 or readline development files, so nothing
    can link a system copy by accident.
* **No readline or libedit:** psql has no line editing or history on Linux. A system copy
  would break relocation (RHEL 8 has `libreadline.so.7`, current distributions `.so.8`), and
  vendoring libedit would mean also vendoring ncurses and its terminfo search paths.
* **Relocation:** every ELF file gets a `DT_RUNPATH` relative to `$ORIGIN` (`patchelf
  --set-rpath`, after `strip --strip-debug`): `$ORIGIN` in `lib/`, `$ORIGIN/../lib` in `bin/`,
  deeper for pgxs's test programs. No `DT_RPATH`, no signing step. The check fails on any
  NEEDED entry that is neither glibc's nor resolvable inside the tree, any runpath not relative
  to `$ORIGIN`, or a vendored library whose SONAME is not its file name. Postgres is linked
  with `--as-needed`, so programs record only the libraries they use.
* **libc collations:** `datcollversion` is the host's glibc version, as it is with conda
  (conda does not ship glibc either), so a Stack build changes nothing there. `C.UTF-8`
  records no version.
* **Non-root:** the build refuses to run as root, since initdb and postgres refuse it.
* The libpq exit check applies in the same way: OpenSSL stays shared.

## Compatibility check (how it was run)

`compat/seed.sql` is run by the old (conda 17.12) server on a fresh cluster; a copy then gets
`compat/crash.sql` and a kill -9. The old server's own run of `open-cluster.sh` on copies of
each records the expected facts (it passes every assertion). The new tree must then pass
`open-cluster.sh clean ...` and `open-cluster.sh crash ...` on fresh copies with facts
identical to the old server's.
