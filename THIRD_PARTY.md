# Third-party components in the release tarballs

The MIT licence in `LICENSE` covers this repository's own files (recipes, tools, CI) only. The
tarballs contain software by others under the licences below. Every tarball carries the
upstream licence and notice files under `share/licenses/<component>/`, and the CI workflow
fails if any file listed in `ci/expected-licenses.txt` is missing or empty in a built tarball. Notices
that upstream has only as comments in source files are collected by `tools/notices.py` during the
build into `share/licenses/<component>/NOTICES`, each below the names of its files.

Versions and source URLs are the ones the recipes pin (`postgres/<major>.env`, `postgres/versions.env`,
`valkey/version.env`).

## PostgreSQL tarballs (`postgresql-<ver>-<platform>.tar.gz`)

| Component | Version | Licence | Source | In the tarball | Notice files (`share/licenses/...`) |
| --- | --- | --- | --- | --- | --- |
| PostgreSQL (server, client tools, contrib extensions, bundled time zone data) | 15.20, 16.16, 17.12, 18.7 or 19.0 | PostgreSQL Licence; the tz data is public domain | https://ftp.postgresql.org/pub/source/ | all platforms | `postgresql/COPYRIGHT`, `postgresql/NOTICES` (such as `snprintf.c`, the regular expression engine, `pgcrypto`) |
| Snowball stemmers (in PostgreSQL's sources, which name the licence but do not contain it) | as vendored in PostgreSQL | BSD-3-Clause | https://github.com/snowballstem/snowball/blob/d19326ac6c1b9a417fc872f7c2f845265a5e9ece/COPYING (19: `2d2e312df56f2ede014a4ffb3e91e6dea43c24be`) | all platforms | `snowball/COPYING` |
| ICU (ICU4C) | 78.3 | Unicode-3.0, plus the third-party data notices in the same file | https://github.com/unicode-org/icu/releases/download/release-78.3/icu4c-78.3-sources.tgz | all platforms, shared libraries | `icu/LICENSE`, `icu/NOTICES` |
| OpenSSL | 3.6.5 | Apache-2.0 | https://github.com/openssl/openssl/releases/download/openssl-3.6.5/openssl-3.6.5.tar.gz | all platforms, shared libraries | `openssl/LICENSE.txt`, `openssl/NOTICES` |
| LZ4 (library) | 1.11.1 | BSD-2-Clause | https://github.com/lz4/lz4/releases/download/v1.11.1/lz4-1.11.1.tar.gz | all platforms, static | `lz4/LICENSE` |
| Zstandard | 1.5.7 | BSD-3-Clause or GPL-2.0, at the recipient's choice (distributed here under BSD-3-Clause) | https://github.com/facebook/zstd/releases/download/v1.5.7/zstd-1.5.7.tar.gz | all platforms, static | `zstd/LICENSE`, `zstd/COPYING`, `zstd/NOTICES` |
| pgvector | 1.0.0 | PostgreSQL Licence | https://github.com/pgvector/pgvector/archive/refs/tags/v1.0.0.tar.gz | all platforms, extension module | `pgvector/LICENSE` |
| libxml2 | 2.15.4 | MIT | https://download.gnome.org/sources/libxml2/2.15/libxml2-2.15.4.tar.xz | Linux, shared library | `libxml2/Copyright`, `libxml2/NOTICES` |
| libxslt | 1.1.45 | MIT | https://download.gnome.org/sources/libxslt/1.1/libxslt-1.1.45.tar.xz | Linux, shared library | `libxslt/Copyright`, `libxslt/NOTICES` |
| zlib | 1.4 | Zlib | https://github.com/madler/zlib/releases/download/v1.4/zlib-1.4.tar.gz | Linux, static | `zlib/LICENSE` |
| libuuid (from util-linux) | 2.42.4 | BSD-3-Clause | https://mirrors.edge.kernel.org/pub/linux/utils/util-linux/v2.42/util-linux-2.42.4.tar.xz | Linux, static (uuid-ossp) | `libuuid/COPYING`, `libuuid/COPYING.BSD-3-Clause`, `libuuid/NOTICES` |
| GCC runtime (libstdc++, libgcc) | AlmaLinux 8's GCC 8.5 (`libstdc++-static`) | GPL-3.0-or-later with the GCC Runtime Library Exception 3.1 | AlmaLinux 8 packages | Linux, linked statically into the ICU libraries | none; the exception requires none (see below) |

Not in the tarballs: on macOS, Postgres uses the operating system's zlib, libedit, libxml2,
libxslt, libc++ and libSystem from `/usr/lib`; on Linux, glibc. No readline is linked
anywhere.

## Valkey tarballs (`valkey-<ver>-<platform>.tar.gz`)

All of these are compiled into the Valkey binaries; nothing is a separate library.

| Component | Version | Licence | Source | In the tarball | Notice files (`share/licenses/valkey/...`) |
| --- | --- | --- | --- | --- | --- |
| Valkey | 8.1.12 | BSD-3-Clause | https://github.com/valkey-io/valkey/archive/refs/tags/8.1.12.tar.gz | all platforms | `COPYING`, `NOTICES` (files with their own notice in `src/` and `deps/`) |
| hiredis | as vendored in Valkey 8.1.12 (`deps/hiredis`) | BSD-3-Clause | same archive | all platforms | `hiredis-COPYING` |
| Lua | 5.1, as vendored (`deps/lua`) | MIT | same archive | all platforms | `lua-COPYRIGHT` |
| lua-cjson, lua-cmsgpack, lua-struct, lua-bit | as vendored (`deps/lua/src`) | MIT | same archive | all platforms | `NOTICES` |
| hdr_histogram | as vendored (`deps/hdr_histogram`) | BSD-2-Clause, or CC0 (public domain) | same archive | all platforms | `hdr_histogram-COPYING.txt`, `hdr_histogram-LICENSE.txt` |
| fpconv | as vendored (`deps/fpconv`) | BSL-1.0 | same archive | all platforms | `fpconv-LICENSE.txt` |
| linenoise | as vendored (`deps/linenoise`) | BSD-2-Clause | same archive | all platforms | `linenoise-LICENSE` (the licence comment from `linenoise.c`) |
| jemalloc | as vendored (`deps/jemalloc`) | BSD-2-Clause | same archive | Linux only (macOS uses the system allocator) | `jemalloc-COPYING` |

`deps/fast_float` is in the Valkey source but not compiled (`USE_FAST_FLOAT` defaults to `no`).

## Licence conditions beyond shipping the notice

- **GCC Runtime Library Exception (Linux Postgres).** libstdc++ and libgcc are GPL-3.0 with
  this exception, which allows distributing the combined code under any terms when it was
  compiled by GCC without proprietary plugins. That holds here. The exception asks for no
  notice; none is shipped.
- **Zstandard** is dual-licensed; it is used under BSD-3-Clause, so GPL-2.0 obligations
  (such as offering source) do not apply. `COPYING` (GPL-2.0) is shipped because upstream
  ships both.
- **OpenSSL (Apache-2.0)** requires the licence text, retention of notices, a NOTICE file if
  upstream has one (OpenSSL 3.6.5 has none), and a statement of changes for modified files
  (none are modified).
- **More than needed.** `NOTICES` covers all of a component's sources, also files that are not
  compiled on the platform.

## Archives published without these notices

`postgres-17.12` and `valkey-8.1.12` were published before the build collected the notices of source
files. Their archives contain only the other files named above. They lack:

- **`postgres-17.12`:** every `NOTICES` file and `snowball/COPYING`. Among the missing ones are the BSD
  notices of `src/port/snprintf.c`, `src/common/sha2.c`, `src/backend/regex/` and `contrib/pgcrypto/`,
  of OpenSSL's `crypto/LPdir_unix.c`, and on Linux those of libxml2's `dict.c` and `list.c`.
- **`valkey-8.1.12`:** `NOTICES`, with the MIT notices of lua-cjson, lua-cmsgpack, lua-struct and
  lua-bit and the BSD notices of files in `src/` such as `lzf_c.c` and `crc64.c`.

`postgres-17.12-1` and `valkey-8.1.12-1` are built from the same upstream sources and carry them.
