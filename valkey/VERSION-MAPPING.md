# `redis` preset version mapping after the Valkey cutover

Draft for the coordinator; no Stack code is changed. Paths (`src/...`) are in Stack's
repository at `5d35a152`.

## Rule (coordinator decision)

The `redis` preset accepts exactly four version requests, and all four select **Valkey 8.1.x**
(the newest 8.1 release the catalog publishes, 8.1.12 today):

| `version` in `stack.toml` | Resolves to | Compile says |
| --- | --- | --- |
| omitted | Valkey 8.1.x | the one-time notice below |
| `"latest"` | Valkey 8.1.x | the one-time notice below |
| `"7"` | Valkey 8.1.x | the one-time notice below |
| `"8"` | Valkey 8.1.x | the one-time notice below |
| anything else, including every dotted version (`"7.4.7"`, `"8.0.2"`, `"8.1.12"`, `"8.12.1"`, `"7.2"`) | refused, error `version_unavailable` | the hint below |

A dotted version is refused **whether or not a Valkey release has that number**. `8.0.2`
and `8.1.12` exist as Valkey releases and are refused all the same. The same number can name
both a Redis and a Valkey release (`8.0.2`), so no dotted request is ever silently reread
as the other project's.

**One-time notice** (all four accepted requests, printed once per project by `stack compile`,
recorded so it is not repeated):

> `<svc>`: the redis preset runs Valkey 8.1.x (BSD-3-Clause), a Redis-compatible server. Redis
> itself is no longer provided. Valkey 8 speaks the Redis 7.2 protocol and commands; Redis
> 7.4+/8-only features (hash-field expiry, vector sets) are absent.

**Refusal hint** (`<req>` is the request):

> `<svc>`: `version = "<req>"` is not available. The redis preset runs Valkey 8.1.x, and
> accepts only `"7"`, `"8"`, `"latest"` or no version (all select Valkey 8.1.x). Use one of
> those, or omit `version`.

## Lock and data

- A `stack.lock` v3 `redis` pin is never reused: v3 pins name conda Redis builds. The v3-to-v4
  migration re-locks, so the service gets the Valkey 8.1.x artifact and `compile` reports
  `moved_from` as for any change. `compile --locked` on a v3 lock fails with `lock_outdated`,
  as for any v3 lock.
- `stack.lock` v4 records the request as written (`requested = "7"`, `"8"`, `"latest"` or
  omitted) and `resolved = "8.1.12"`, so the lock shows that `"7"` means Valkey 8.1.x.
- **New data marker for Valkey data: `redis:valkey-8`**, from `Valkey server v=8.x` in
  `--version`. Every existing Redis data directory (`redis:7`, `redis:8`) is refused *before*
  the server starts, with the migration hint below, instead of failing at start. Today a
  `redis:8` directory made by Redis 8.x passes the `redis:8` check and the server then exits
  (`Can't handle RDB format version 17`), as reproduced through `stack up`. Downgrading Stack
  to 0.1.28 with Valkey data hits 0.1.28's own `incompatible redis data` refusal, which is
  safe.
- **Migration hint** (on that refusal):

  > `<svc>`'s data in `<dir>` was written by Redis (`<stored>`). The redis preset now runs
  > Valkey 8, which cannot read Redis 7.4+ data files. Your data has not been changed. If it
  > is disposable (a cache, test data), reset it: `stack down --purge` and `stack up`.
  > To keep it, convert it with the Stack release you used before upgrading:
  > `stack migrate-redis <svc>` in Stack 0.1.29, then upgrade again. Hash-field TTLs
  > and vector sets cannot be converted.

  The conversion (measured in this draft): old server, `--aof-use-rdb-preamble no`,
  `BGREWRITEAOF`, `SHUTDOWN`, then rewrite the marker to `redis:valkey-8`. It needs the old
  server, which only a pre-cutover Stack can still run, hence the proposed 0.1.29 bridge
  release (issue #69, decision 8). That part of the proposal is unchanged by the version rule.

## Facts behind the rule

| | Redis 7.4.7 (mise today) | Redis 8.12.1 (mise today) | Valkey 8.1.12 |
| --- | --- | --- | --- |
| RDB written (`dump.rdb`, AOF base) | `REDIS0012` | `REDIS0017` | `REDIS0011` |
| Opens the others' data | Valkey's: yes | Valkey's: yes | neither (`Can't handle RDB format version 12/17`) |
| `--version` → Stack marker today | `redis:7` | `redis:8` | `redis:8` (**collides with Redis 8**) |
| `INFO server` `redis_version` | 7.4.7 | 8.12.1 | 7.2.4 (fixed), plus `valkey_version:8.1.12` |

- Today a service asks with `preset = "redis"` and an optional `version` (omitted means
  `latest`, `docs/DESIGN.md:68-71`). mise resolves it through `conda:redis-server`
  (`src/provider/mise.rs:29`); Redis pins need three components (`src/provider/mise.rs:347-359`).
  On this machine `"7"` → 7.4.7 and `"8"` → 8.12.1.
- Before a data directory is used, the server's `--version` must equal the pinned release
  (`src/supervisor.rs:2842-2856`). A fresh directory records `.mise-daemon-version` =
  `redis:<major>`, and existing data whose marker differs is refused, not touched
  (`src/supervisor.rs:2864-2880`).

## What changes elsewhere

- `docs/user/install.md:47-57` (`version = "7"`, `--service redis@7`): keeps working and
  now selects Valkey 8.1.x; the text has to say so.
- `tests/e2e/6-configuration-generation.sh:11-21` checks `redis_version:7.*` for `"7"` and
  expects a 7 → 8 move. Both requests now select the same Valkey release, so the test has to
  be rewritten, not just re-pinned.
- `tests/e2e/ci-oci.sh:52`, `tests/data_lifecycle.rs:508` (`"8"`) and
  `tests/e2e/9-occupied-port.sh:110` (`"7"`) keep their requests.
- `bench/README.md:43` (Redis 7.4.7) and any manifest with an exact Redis version must drop
  the dotted version.
- `src/init.rs:476-484` (Compose `redis`/`valkey` images → the redis preset) must write no
  version, or `"7"`/`"8"` from the image tag's major, never the tag itself.

## Unverified

- Whether project code depends on `redis_version` (Valkey always reports 7.2.4) or on
  `redis_mode` (renamed `server_mode`). `extended-redis-compatibility yes` restores
  `redis_mode` and "Redis" in some replies; Stack's fixed preset arguments cannot set it today.
- Client libraries in Stack's own fixtures (`bench/fixtures/ledger`: redis-py 5.3.1) were not run
  against Valkey.
