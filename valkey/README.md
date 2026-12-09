# Valkey 8 for the `redis` preset (draft recipe)

After the mise cutover (Stack issue #69), the `redis` preset runs **Valkey 8** (BSD-3-Clause), built here
from the official source release. `stack-binaries` will publish it; nothing is published yet. The tree keeps the
`redis-server` / `redis-cli` names as relative symlinks, so Stack's preset (`redis-server` on
PATH, `src/supervisor.rs:2680`) and project tasks that call `redis-cli` keep working.

| File | What it is |
| --- | --- |
| `build.sh` | The launcher: takes the recipe lock, then always `exec env -i <allowlist>` the build body. |
| `build-body.sh` | Builds one platform's tarball on that platform (refuses to run unless the launcher started it): fetch, verify, build, install, check, pack, validate the archive, gate, publish. |
| `../tools/reprotar.py` | Deterministic packer and archive validator (shared with the Postgres recipe). |
| `compat/seed.sh`, `compat/verify.sh` | Write and read back one key of each common type, used in the compatibility runs. |
| `VERSION-MAPPING.md` | What existing `version = ...` requests should resolve to, the data-marker change and the migration hint. |

## Source

| | |
| --- | --- |
| Version | Valkey **8.1.12** (latest 8.x, released 2026-11-18; a security release, CVE-2026-130822) |
| URL | `https://github.com/valkey-io/valkey/archive/refs/tags/8.1.12.tar.gz` |
| SHA-256 | `675bd143a4c42022f7ce10fb012a7a61e0a70b139ff166e3e63fca2bdf05027b` (as published in `valkey-io/valkey-hashes`, matched on download) |

## Build

```sh
./build.sh <work-dir> <out-dir>        # JOBS=2 by default; make runs under nice -n 10
```

**One build at a time.** The launcher's first act is an atomic `mkdir` of
`/private/tmp/stack-binaries.valkey.lock` (`/tmp/...` on Linux). The build holds it through
build, gate, packing, publication and cleanup, and its exit trap (also on
SIGINT/SIGTERM/SIGHUP) removes it last. A second invocation fails at once, naming the lock and
the holder's pid. A lock left by a run that died is an error with the `rm -rf` command printed;
it is never removed automatically. Every trap action is guarded by a flag or name the run set
when it created that thing (the gate directory, the run-unique output names), so a refused
run touches nothing it did not make. The launcher locates its body (with `CDPATH` unset and
`cd`'s output discarded) and checks it exists before taking the lock.

Every run is a release build from nothing. `<work-dir>` must be absent or empty and its path
must not contain whitespace. There is no reuse or repack mode. `build.sh` is only a launcher:
it always replaces itself with `env -i HOME JOBS build-body.sh <marker> ...`; no variable skips
this. The marker is a file in the lock directory holding the launcher's pid, which `exec`
keeps. The body refuses to run without it and refuses any exported variable outside the
allowlist (bash's own `PWD` and `SHLVL` aside), so it cannot run in a caller's environment.
It validates `JOBS` (a positive integer) and sets an explicit `PATH`, compiler (`/usr/bin/clang`;
`/usr/bin/gcc` on Linux), SDK (`SDKROOT` from `xcrun --sdk macosx`) and deployment target. It
downloads with `curl -q --proto '=https' --proto-redir '=https'` to a temporary name, checks
the pinned SHA-256 and the one valkey-hashes publishes, and only then renames it.

Output: `<out-dir>/valkey-8.1.12-<platform>.tar.gz` and `.sha256`, written only after the
archive has been validated and has passed the gate. **Outputs are never overwritten.** Before
building anything, the run fails if either final name already exists in `<out-dir>`, printing
the path to remove by hand. At the end, both files are first written under names unique to
the run (`.<name>.tar.gz.<pid>.<random>`, created with noclobber and tracked by the exit
trap before creation), then each is linked to its
final name with Python's `os.link`, which refuses an existing name of any kind (file,
directory or link) atomically, **checksum first, archive
last**, while the lock is held. So an archive's presence implies its checksum is already
there. An interrupted run leaves at most a checksum without an archive, which the next run
reports as an existing output to clear by hand. The tarball has one top-level directory
(unpack with `strip = 1`):

```
valkey-8.1.12-macos-arm64/
  BUILDINFO                       source URL + SHA-256, make flags, deployment target, --version
  bin/valkey-server               the only large binary (2.5 MB, macOS arm64)
  bin/valkey-cli, bin/valkey-benchmark
  bin/valkey-check-aof -> valkey-server     (upstream's own links)
  bin/valkey-check-rdb -> valkey-server
  bin/valkey-sentinel  -> valkey-server
  bin/redis-server -> valkey-server         (upstream USE_REDIS_SYMLINKS=yes)
  bin/redis-cli    -> valkey-cli
  bin/redis-benchmark, redis-check-aof, redis-check-rdb, redis-sentinel -> valkey-*
  share/licenses/valkey/COPYING   Valkey (BSD-3-Clause)
  share/licenses/valkey/{hiredis,lua,linenoise,hdr_histogram,fpconv}-*   vendored deps compiled in
```

macOS arm64 result: **1,148,018 bytes**, SHA-256
`c6854681d54baf5f69588234daae3d324061c53c4a4935db82232dc768e60edb` (draft, not published).
Two builds in two different work directories gave this same archive, byte for byte.

### Reproducible archive

- Packed by `reprotar.py pack`: members sorted by name, owner/group 0 with no names, every
  mtime `SOURCE_DATE_EPOCH` (the release time, 1795037778), modes 0755 (directories and
  executables) or 0644, links 0777. Then `gzip -n -9` (no name, no timestamp). Each build
  packs twice and requires identical bytes.
- No build path reaches the binaries. `-ffile-prefix-map=<src>=.` rewrites `__FILE__` and
  debug paths. On macOS the linker's debug map (object paths and their mtimes) also feeds
  `LC_UUID`, so it is written relative (`-Wl,-oso_prefix,<src>/`) and dated zero
  (`ZERO_AR_DATE=1`) before `strip -S -x` removes it. Without this, two builds differed only
  in `LC_UUID` and the code signature. The build also fails if the work or output path
  appears anywhere in the tree.

### Choices

- **TLS off (`BUILD_TLS=no`).** Stack's preset binds `127.0.0.1` with fixed arguments
  (`--bind 127.0.0.1 --port <p> --dir <d> --appendonly yes`, `src/supervisor.rs:2783`) and has no
  way to pass TLS settings, so the server never needs it. Turning it on means shipping OpenSSL:
  either statically linking a vendored OpenSSL 3 build (about +4-5 MB per platform, a second
  upstream to track for security releases) or depending on a system `libssl`, which macOS does
  not provide and which breaks relocation. **Cost:** today's conda `redis-cli` (7.4.7, 8.12.1)
  is linked against conda's OpenSSL and accepts `--tls`; after the cutover `stack exec redis-cli
  --tls -u rediss://...` against an *external* TLS server stops working (valkey-cli prints no
  `--tls` options). Stack itself never uses TLS for the preset.
- **Allocator: upstream's per-OS default, spelled out.** `MALLOC=libc` on macOS (upstream's
  default there, and what today's conda builds use: `malloc=libc` in `--version`);
  `MALLOC=jemalloc` on Linux, from `deps/jemalloc`, linked statically (`libjemalloc.a`), so no
  run-time dependency. jemalloc on Linux is upstream's default and the configuration Valkey is
  tested and tuned with (active defrag needs it). Its licence is added to the tree on Linux.
- **`USE_SYSTEMD=no`**, so no `libsystemd` at run time; Stack supervises the process.
- **`MACOSX_DEPLOYMENT_TARGET=13.0`** (`minos 13.0`, checked with `vtool`), so binaries built
  on the newest SDK load on older macOS.
- **No host details in the binary.** `src/mkreleasehdr.sh` stamps `git show-ref` of any
  enclosing repository and `uname -n`-`date`. The first attempt, built inside a Stack checkout,
  printed `sha=5d35a152:0` (Stack's commit). The recipe sets `GIT_CEILING_DIRECTORIES=<work>`
  and `SOURCE_DATE_EPOCH` (the release time), giving
  `Valkey server v=8.1.12 sha=00000000:1 malloc=libc bits=64 build=964d9b45277c379e`. The
  `:1` dirty flag comes from `git diff` falling back to `--no-index` outside a repository; conda's
  Redis builds carry the same `sha=00000000:1`, and Stack reads only `v=` (`parse_version`,
  `src/supervisor.rs:2825`).
- **Ad-hoc signature** (`codesign -s -`) on macOS, so arm64 does not kill it.

### Checks the build makes

- Source SHA-256 matches the pinned one and the one valkey-hashes publishes.
- Every symlink is a bare sibling name (never empty, `.`, `..` or anything with a `/`), and
  following such names from the link's own directory ends at a regular file within four hops
  (upstream chains `redis-check-rdb` -> `valkey-check-rdb` -> `valkey-server`). That is what
  Stack's extractor accepts (`src/runtime/archive.rs` in Stack).
- The real executables (regular files with any execute bit, the packer's own predicate) are
  exactly `valkey-server`, `valkey-cli` and `valkey-benchmark`, and every one is inspected. A
  failing `otool`/`readelf` stops the build, as does an empty listing. Listings are matched
  with here-strings, never `printf | grep -q`: under `pipefail`, `grep -q` stopping at the
  first match can kill `printf` with SIGPIPE (141), and an `if` would then skip the rejection. macOS: only `/usr/lib` or `/System/Library` libraries, no `LC_RPATH`, a valid
  signature. Linux: only glibc's own libraries in NEEDED, and no RPATH or RUNPATH.
- `valkey-server`, `redis-server`, `redis-cli` and `valkey-benchmark` report the pinned version
  (the server with the clean stamp).
- The **archive** (not the stage) is validated by `reprotar.py validate`, with blunt rules
  and no path normalisation: a gzip header with no name or timestamp; one top directory;
  member names with no empty, `.` or `..` component and no leading `/`; every member's
  ancestors present as directory members; only directories, regular files and symbolic links
  (no hard links); every link target a plain sibling name (no `/`) of a member in the same
  directory, chains ending at a regular file; no setuid/setgid/sticky bits; the normalised modes, owner and mtime; sorted order;
  `BUILDINFO`, the three executables and every licence file present.
- **Gate:** the archive is extracted elsewhere under another name and made read-only, and
  the build's stage is moved away. `redis-server` is then started by that name with Stack's
  preset arguments (`--bind 127.0.0.1 --port <p> --dir <d> --appendonly yes`). `redis-cli` must
  answer `PING` with `PONG`, round-trip a UTF-8 value and see `valkey_version:8.1.12` in
  `INFO server`. The server must exit 0 on SIGTERM (Stack's stop signal) after "ready to exit".
- The digest is computed in a checked assignment (it must be 64 hex characters) before the
  `.sha256` file is written.

## Relocation evidence (macOS arm64, this draft)

- Unpacked tarball → `exp/install1/`, ran `redis-server --version`, `redis-cli --version`.
- Moved to `exp/ro/vk-tree/` (other parent, other name) and made read-only: `chmod -R a-w` (dirs
  `dr-xr-xr-x`, `valkey-server` `-r-xr-xr-x`; `touch bin/x` → `Permission denied`). From there,
  Stack started it as the `redis` preset (through a path bundle whose `bin/redis-server` and
  `bin/redis-cli` exec the tree's symlinks: bundles may not contain symlinks themselves). It
  reported `verified instance`, seed/verify passed 13/13, and `INFO server`'s `executable:` was
  `.../exp/ro/vk-tree/bin/redis-server`. Nothing is written beside the binaries.

## The shims

Upstream's `make install` with `USE_REDIS_SYMLINKS=yes` (the default) runs `ln -sf valkey-server
$BIN/redis-server` and the same for cli, benchmark, check-rdb, check-aof and sentinel
(`src/Makefile:361-373, 630-640`), so all links are relative sibling names. Behaviour by name:

- `redis-server` runs the server as `valkey-server`. `--version` prints `Valkey server v=8.1.12 ...`,
  so Stack's version parser gets `8.1.12` and its marker becomes `redis:8` (see VERSION-MAPPING.md
  for why that marker must change).
- `redis-check-rdb` / `redis-check-aof` are recognised by name (`src/server.c:7013-7018`).
- `redis-cli --version` prints `valkey-cli 8.1.12`. No Stack code reads it.
- `INFO server` keeps `redis_version:7.2.4` (fixed in `src/version.h:17`) and adds
  `server_name:valkey`, `valkey_version:8.1.12`. `redis_mode:` is renamed `server_mode:`
  unless `extended-redis-compatibility yes`. `HELLO 3` answers `server valkey`, `version 8.1.12`.

## Linux x64 / arm64 (glibc)

The same `build.sh` builds Linux tarballs; CI runs it in AlmaLinux 8 (`ci/linux-build.sh`),
unchanged, and has not run it yet. Notes:


- Build on the oldest glibc to support (for example AlmaLinux 8 / manylinux_2_28, glibc 2.28).
  glibc symbol versions make a newer build refuse to load on older systems. That matches the
  plan's rule of linking against system libc (no RPATH, nothing else to relocate).
- `MALLOC=jemalloc` (static, vendored). jemalloc's page size is fixed when it is built: an arm64 build
  made on a 4 KiB-page host fails on 64 KiB-page kernels (some RHEL/Ampere setups). The
  linux-arm64 build therefore passes `JEMALLOC_CONFIGURE_OPTS=--with-lg-page=16`, which also
  runs on 4 and 16 KiB pages. CI tests it on a 4 KiB-page runner only.
- aarch64 gets `-funwind-tables` from upstream's Makefile automatically.
- The `readelf` check in `build-body.sh` replaces `otool`; no codesigning step.
- `install` (not `cp -pf`) is used by `make install` on Linux; links are created identically.
- Unverified: whether Valkey's test suite (`./runtest`) should run in CI before publishing. It
  takes minutes and needs `tclsh`, so it is not part of this draft.

## Compatibility summary

- **Valkey 8 cannot open data from any Redis that mise installs today.** Redis 7.4.7 writes RDB
  version 12 and Redis 8.12.1 writes 17. Valkey 8.1 reads up to 11, and refuses `REDIS` files
  of 12-79 even with `rdb-version-check relaxed` (`src/rdb.c:3086-3091`). Even an empty data
  directory fails, because Redis's AOF base file has the new header:
  `# Can't handle RDB format version 12` /
  `# Error reading the RDB base file appendonly.aof.1.base.rdb, AOF loading aborted`.
- **Migration works through a command-format AOF.** With the old server, start on the data with
  `--aof-use-rdb-preamble no`, `BGREWRITEAOF`, `SHUTDOWN`. Valkey then loads every key (string,
  hash, big hash, list, set, zset, stream + consumer group, TTL, counter, HyperLogLog), after a
  clean stop and after kill -9 of the old server. Data that uses Redis 7.4+/8-only features does not
  migrate: hash-field TTL (`HPEXPIREAT`) is refused, and Redis 8's built-in `vectorset` module has no
  Valkey counterpart.
- **Downgrade works at the data level:** Valkey writes RDB 11 (`REDIS0011`), which Redis
  7.4.7 and 8.12.1 both loaded (11 keys). Stack's marker check is what refuses it.
