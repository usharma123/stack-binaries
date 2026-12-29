# Third-party components in the release tarballs

The MIT licence in `LICENSE` covers this repository's own files (recipes, tools, CI) only. The
tarballs contain software by others under the licences below. Every tarball carries the
upstream licence and notice files under `share/licenses/<component>/`, and the CI workflow
fails if any file listed in `ci/expected-licenses.txt` is missing or empty in a built tarball.

Versions and source URLs are the ones the recipes pin (`postgres/<major>.env`, `postgres/versions.env`,
`valkey/build-body.sh`); each download is checked against a pinned SHA-256 at build time.

## PostgreSQL tarballs (`postgresql-<ver>-<platform>.tar.gz`)

| Component | Version | Licence | Source | In the tarball | Notice files (`share/licenses/...`) |
| --- | --- | --- | --- | --- | --- |
| PostgreSQL (server, client tools, contrib extensions, bundled time zone data) | 15.20, 16.16, 17.12 or 18.7 | PostgreSQL Licence; the tz data is public domain | https://ftp.postgresql.org/pub/source/ | all platforms | `postgresql/COPYRIGHT` |
| ICU (ICU4C) | 78.3 | Unicode-3.0, plus the third-party data notices in the same file | https://github.com/unicode-org/icu/releases/download/release-78.3/icu4c-78.3-sources.tgz | all platforms, shared libraries | `icu/LICENSE` |
| OpenSSL | 3.6.5 | Apache-2.0 | https://github.com/openssl/openssl/releases/download/openssl-3.6.5/openssl-3.6.5.tar.gz | all platforms, shared libraries | `openssl/LICENSE.txt` |
| LZ4 (library) | 1.11.1 | BSD-2-Clause | https://github.com/lz4/lz4/releases/download/v1.11.1/lz4-1.11.1.tar.gz | all platforms, static | `lz4/LICENSE` |
| Zstandard | 1.5.7 | BSD-3-Clause or GPL-2.0, at the recipient's choice (distributed here under BSD-3-Clause) | https://github.com/facebook/zstd/releases/download/v1.5.7/zstd-1.5.7.tar.gz | all platforms, static | `zstd/LICENSE`, `zstd/COPYING` |
| pgvector | 1.0.0 | PostgreSQL Licence | https://github.com/pgvector/pgvector/archive/refs/tags/v1.0.0.tar.gz | all platforms, extension module | `pgvector/LICENSE` |
| libxml2 | 2.15.4 | MIT | https://download.gnome.org/sources/libxml2/2.15/libxml2-2.15.4.tar.xz | Linux, shared library | `libxml2/Copyright` |
| libxslt | 1.1.45 | MIT | https://download.gnome.org/sources/libxslt/1.1/libxslt-1.1.45.tar.xz | Linux, shared library | `libxslt/Copyright` |
| zlib | 1.4 | Zlib | https://github.com/madler/zlib/releases/download/v1.4/zlib-1.4.tar.gz | Linux, static | `zlib/LICENSE` |
| libuuid (from util-linux) | 2.42.4 | BSD-3-Clause | https://mirrors.edge.kernel.org/pub/linux/utils/util-linux/v2.42/util-linux-2.42.4.tar.xz | Linux, static (uuid-ossp) | `libuuid/COPYING`, `libuuid/COPYING.BSD-3-Clause` |
| GCC runtime (libstdc++, libgcc) | AlmaLinux 8's GCC 8.5 (`libstdc++-static`) | GPL-3.0-or-later with the GCC Runtime Library Exception 3.1 | AlmaLinux 8 packages | Linux, linked statically into the ICU libraries | none; the exception requires none (see below) |

Not in the tarballs: on macOS, Postgres uses the operating system's zlib, libedit, libxml2,
libxslt, libc++ and libSystem from `/usr/lib`; on Linux, glibc. No readline is linked
anywhere.

## Valkey tarballs (`valkey-<ver>-<platform>.tar.gz`)

All of these are compiled into the Valkey binaries; nothing is a separate library.

| Component | Version | Licence | Source | In the tarball | Notice files (`share/licenses/valkey/...`) |
| --- | --- | --- | --- | --- | --- |
| Valkey | 8.1.12 | BSD-3-Clause | https://github.com/valkey-io/valkey/archive/refs/tags/8.1.12.tar.gz | all platforms | `COPYING` |
| hiredis | as vendored in Valkey 8.1.12 (`deps/hiredis`) | BSD-3-Clause | same archive | all platforms | `hiredis-COPYING` |
| Lua | 5.1, as vendored (`deps/lua`) | MIT | same archive | all platforms | `lua-COPYRIGHT` |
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
- **Not covered:** notices that exist only as comments in source files. These are not in the
  tarballs: Lua's bundled extensions in Valkey's `deps/lua/src` (lua-cjson, lua-cmsgpack,
  lua-struct, lua-bit: MIT), files in Valkey's `src/` that carry their own BSD or public domain
  headers (lzf, crc64, mt19937-64 and others), and files in PostgreSQL's source with their own
  BSD notices. Each project's own binary distributions ship only its top-level licence file too.
