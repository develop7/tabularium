# Agent notes (tabularium)

For machine spirits and maintainers: layout, commands, and doctrine.

**Coding standards**: the Tabularium MCP scroll `kb/coding-rules` must be applied for new code blocks when architecture or conventions are uncertain.

## Layout

- Workspace root: [Cargo.toml](Cargo.toml) — members `tabularium/`, `tabularium-server/`, `tabularium-cli/`.
- Library crate: [tabularium/](tabularium/) — Cargo features **`db`** (SQLite + Tantivy + `Database`), **`client`** (`rpc::Client` + `reqwest`; implies **`db`**), **`full`** = both. Default = **`client`** (same as full stack). Server depends on **`db` only**; CLI on **`client`**. See `just check-tabularium-db` / `just check-tabularium-core`.
- Server binary: [tabularium-server/](tabularium-server/) (`tabularium-server`), Axum REST `/api/doc/*` + `/api/search` + JSON-RPC `POST /rpc`.
- CLI binary: [tabularium-cli/](tabularium-cli/) (`tb`).
- Example config: [config.toml.example](config.toml.example) — copy to `config.toml` for a writable local path, or rely on `just run` (uses the example when `config.toml` is absent). API scrolls: [docs/json-rpc-methods.md](docs/json-rpc-methods.md), [docs/rest-api.md](docs/rest-api.md), [docs/curl-examples.md](docs/curl-examples.md).
- Optional Python checks: [requirements-dev.txt](requirements-dev.txt), [tests/](tests/) (`pytest tests/`) — set `TABULARIUM_TEST_URL` when a server is running; for CLI tests, set `TABULARIUM_TB_BIN` or install `tb` on `PATH`.
- **Selenium / Web UI (`@pytest.mark.webui`)**: do **not** run against `localhost` or `127.0.0.1`. Tests are skipped unless `TABULARIUM_TEST_URL` or `TABULARIUM_URL` points at host **`10.90.1.122`** (same port as the running server). Use the integration host for all Web UI browser tests; `just ci-test` binds the ephemeral server on `0.0.0.0:<port>` and sets the base URL to `http://10.90.1.122:<port>` automatically.
- Docs: [docs/](docs/). Meetings/tasks: tabularium MCP

## Behaviour notes (meeting consensus)

- **Index / DB drift**: if the process dies between a SQLite write and a Tantivy commit, the index can disagree with the DB. Stage 1 accepts this; a future `just`/admin rebuild hook is the intended remedy.
- **`accessed_at` / `touch`**: every successful logical read via `Database::get_document` calls `Storage::touch` after content is resolved (cache hit or miss). If `touch` fails, the error is propagated to the caller (no `Ok` with stale silence).
- **Read cache**: `moka` async cache holds document bodies only; `cache_size == 0` keeps the cache object but never stores entries. Mutations invalidate the affected document id after a successful storage write.
- **`reindex`**: `Database::reindex(None)` clears the Tantivy index and rebuilds from every `documents` row. `Database::reindex(Some(...))` re-upserts only rows in the targeted directory subtree via the internal directory row identifier; other indexed documents are left as-is. Public API uses directory/path vocabulary only.
- **Tracing**: the library uses `tracing` spans on `SqliteDatabase::init`, `Database` façade methods, `SqliteStorage` (`Storage`), and `SearchIndex` I/O. Install a subscriber in binaries/tests (e.g. `tracing_subscriber`) and set `RUST_LOG=tabularium=debug` (or `trace`) to see them; the library crate does not initialize global logging.

## Build & test

```bash
cargo fmt --all
just test
```

(`just test` is **release**; use `just test-dev` for debug builds.)

Clippy (Enginseer script on `PATH`): `just clippy` or invoke `clippy` directly.

Remote integration rite: **`just ci-test`** — rsync to `/opt/tabularium` on **root@10.90.1.122**, release build, ephemeral `tabularium-server` (listen `0.0.0.0:<port>`) + pytest with **`TABULARIUM_TEST_URL=http://10.90.1.122:<port>`** (required for Selenium), then **`just test`**. Override `CI_HOST`, `CI_PROJECT`, `CI_LISTEN`. See [scripts/ci-test.sh](scripts/ci-test.sh).

Local release-only (no SSH / no Python): `just test-ci`.

## Backup & restore (Tier 2 — shell + systemd timer)

Doctrine: the SQLite DB at `[server].database_path` is the source of truth; the Tantivy index at `[server].index_dir` is a **rebuildable derivative** (run `tb reindex /` to regenerate from `entries`). SQLite runs in rollback-journal mode (sqlx 0.8 default — `tabularium/src/db/sqlite.rs` `connect()` never sets `PRAGMA journal_mode`), so a stopped server leaves a single durable `.db` file with no `-wal`/`-shm` sidecars.

- **Backup** ([scripts/tb-backup.sh](scripts/tb-backup.sh)): stop `tabularium-server.service` → `PRAGMA integrity_check` + `foreign_key_check` via `sqlite3` → copy `tabularium.db` + `config.toml` + optional `[oidc].key` (local paths only) into `$TB_BACKUP_DIR/<UTC ts>/` → prune to `TB_BACKUP_RETENTION` (default 7) → restart. Does **not** back up the Tantivy dir. Driven by [systemd/tabularium-backup.timer](systemd/tabularium-backup.timer) at 04:00 daily (`Persistent=true` so a missed run fires after boot). Dev: `just backup`. Packaged: `systemctl enable --now tabularium-backup.timer` (deb postinst enables but does not start it — mask to opt out).
- **Restore** ([scripts/tb-restore.sh](scripts/tb-restore.sh)): integrity-check the **candidate** DB before touching the live one → stop server → save the current DB aside as `.pre-restore.<ts>.db` → copy `tabularium.db` + `config.toml` + `oidc.jwk` back → `rm -rf index_dir` → start server → `tb reindex /` (rebuilds the search index from the restored `entries`). Usage: `tb-restore.sh @latest` or `tb-restore.sh <dir>`. Dev: `just restore @latest`.
- Lockout recovery: `[server].authenticate = true` + lost PSKs → restore the backup's `access_keys`/`acls` rows with the DB; or set `authenticate = false`, restart, fix ACLs, re-enable (`config.toml.example:11-13`).
- **Not a backup**: `tb export`/`tb import` are lossy content-only walks over HTTP against a live server — they drop `id`, `created_at`, `accessed_at`, `revision`, `description`, and all `acls`/`access_keys` rows. Use them for cross-instance content migration, not disaster recovery.
- Online (zero-downtime) backups are **not** supported today; they would require a read-only gate + a `VACUUM INTO` RPC + Tantivy `wait_merges` on shutdown. The offline procedure above is the only consistent path.
