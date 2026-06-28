#!/usr/bin/env bash
# Tabularium offline backup — Tier 2 (systemd-timer driven).
#
# Doctrine (see AGENTS.md "Backup & restore"): the SQLite DB at [server].database_path
# is the source of truth; the Tantivy index at [server].index_dir is a rebuildable
# derivative. SQLite runs in rollback-journal mode (sqlx 0.8 default; no PRAGMA
# journal_mode is emitted — see tabularium/src/db/sqlite.rs connect()), so a stopped
# server leaves a single durable .db file with no -wal/-shm sidecars to chase.
#
# Procedure:
#   1. Resolve config (TABULARIUM_CONFIG or --config or /etc/tabularium/config.toml).
#   2. Stop tabularium-server (drains in-flight HTTP; last auto-commit is durable).
#   3. Integrity-check the DB (PRAGMA integrity_check + foreign_key_check) via sqlite3.
#   4. Copy tabularium.db + config.toml + optional oidc.jwk into BACKUP_DIR/<UTC ts>/.
#   5. Prune to the N most recent backup dirs (default 7).
#   6. Restart tabularium-server.
#
# The Tantivy index dir is intentionally NOT backed up: it is fully rebuildable from
# the DB via `tb reindex /` (see tb-restore.sh).
#
# Runs as root from tabularium-backup.timer so it can `systemctl` and read /etc/tabularium.
# Backup files are chowned to tabularium:tabularium so the server user could read them.
#
# Env:
#   TABULARIUM_CONFIG  — config path (same precedence as tabularium-server)
#   TB_BACKUP_DIR       — destination root (default /var/tabularium/backup)
#   TB_BACKUP_RETENTION— keep this many most-recent timestamped dirs (default 7; 0 = no prune)
#   TB_SQLITE3          — sqlite3 CLI binary (default auto-detect; required for integrity check)
#   TB_SERVER_UNIT      — systemd unit name (default tabularium-server.service)
#   TB_DRY_RUN          — if set non-empty, print the plan and exit 0 without touching anything
set -euo pipefail

CONFIG_PATH="${TABULARIUM_CONFIG:-/etc/tabularium/config.toml}"
BACKUP_DIR="${TB_BACKUP_DIR:-/var/tabularium/backup}"
RETENTION="${TB_BACKUP_RETENTION:-7}"
SERVER_UNIT="${TB_SERVER_UNIT:-tabularium-server.service}"
DRY_RUN="${TB_BACKUP_DRY_RUN:-${TB_DRY_RUN:-}}"

die() { echo "tb-backup: $*" >&2; exit 1; }

# --- 1. Config + sqlite3 discovery -------------------------------------------
[[ -f "$CONFIG_PATH" ]] || die "config not found: $CONFIG_PATH"

SQLITE3="${TB_SQLITE3:-}"
if [[ -z "$SQLITE3" ]]; then
    if command -v sqlite3 >/dev/null 2>&1; then
        SQLITE3="$(command -v sqlite3)"
    else
        die "sqlite3 CLI not found (apt-get install sqlite3); set TB_SQLITE3 to override"
    fi
fi

# Extract a TOML value from [server]: `database_path = "/path"` or `index_dir = "/path"`.
# Avoids a Python/toml dependency; tabularium-server uses #[serde(deny_unknown_fields)]
# so the layout is stable (config.rs:85-100).
toml_value() {
    local key="$1"
    # Match `key = "value"` under the [server] section. awk keeps only the [server]
    # block, then grep -E pulls the value between double quotes.
    awk '
        /^\[/ { in_server = ($0 == "[server]") }
        in_server && $1 == "'"$key"'" {
            sub(/^[^=]*=[ \t]*/, "")
            gsub(/^"|"$/, "")
            print; exit
        }
    ' "$CONFIG_PATH"
}

DB_PATH="$(toml_value database_path)"
INDEX_DIR="$(toml_value index_dir)"
[[ -n "$DB_PATH" ]]   || die "could not parse database_path from $CONFIG_PATH"
[[ -n "$INDEX_DIR" ]] || die "could not parse index_dir from $CONFIG_PATH"
# In dry run, a missing DB is informational, not fatal — the operator may be previewing
# the plan on a host where the server has never run.
if [[ -z "$DRY_RUN" ]]; then
    [[ -f "$DB_PATH" ]] || die "database file not found: $DB_PATH (is the server initialized?)"
elif [[ ! -f "$DB_PATH" ]]; then
    echo "tb-backup: note: $DB_PATH does not exist (dry run continues)"
fi

# OIDC JWK is optional ([oidc].key, config.rs:42-60). Only back it up if it's a local path.
OIDC_JWK=""
if awk '/^\[oidc\]/{f=1;next} /^\[/{f=0} f && $1=="key"{sub(/^[^=]*=[ \t]*/,""); gsub(/^"|"$/,""); print; exit}' "$CONFIG_PATH" | grep -qE '^/'; then
    OIDC_JWK="$(awk '/^\[oidc\]/{f=1;next} /^\[/{f=0} f && $1=="key"{sub(/^[^=]*=[ \t]*/,""); gsub(/^"|"$/,""); print; exit}' "$CONFIG_PATH")"
fi

# --- 2. Stop the server -------------------------------------------------------
stop_server() {
    if systemctl is-active --quiet "$SERVER_UNIT" 2>/dev/null; then
        echo "tb-backup: stopping $SERVER_UNIT"
        [[ -z "$DRY_RUN" ]] && systemctl stop "$SERVER_UNIT"
    else
        echo "tb-backup: $SERVER_UNIT not active — proceeding with cold copy"
    fi
}

start_server() {
    echo "tb-backup: starting $SERVER_UNIT"
    [[ -z "$DRY_RUN" ]] && systemctl start "$SERVER_UNIT" || true
}

# --- 3. Integrity check -------------------------------------------------------
# Rollback-journal mode: with the server stopped there is no -journal sidecar,
# so the .db file is a complete committed snapshot. We still verify it.
integrity_check() {
    local db="$1"
    local out
    out="$("$SQLITE3" "$db" "PRAGMA integrity_check; PRAGMA foreign_key_check;" 2>&1)" || {
        echo "tb-backup: integrity_check FAILED on $db:" >&2
        echo "$out" >&2
        return 1
    }
    # integrity_check returns a row "ok" on success; foreign_key_check returns no rows.
    if [[ "$(echo "$out" | head -1)" != "ok" ]]; then
        echo "tb-backup: integrity_check reported errors on $db:" >&2
        echo "$out" >&2
        return 1
    fi
    echo "tb-backup: integrity_check ok"
}

TS="$(date -u +%Y%m%dT%H%M%SZ)"
DEST="$BACKUP_DIR/$TS"

if [[ -n "$DRY_RUN" ]]; then
    echo "tb-backup: DRY RUN — no changes will be made"
    echo "  config:        $CONFIG_PATH"
    echo "  db:            $DB_PATH"
    echo "  index_dir:     $INDEX_DIR (not backed up — rebuildable via 'tb reindex /')"
    echo "  oidc jwk:      ${OIDC_JWK:-<none>}"
    echo "  backup dest:   $DEST"
    echo "  retention:     ${RETENTION} most recent dirs (0 = no prune)"
    echo "  sqlite3:       $SQLITE3"
    echo "  server unit:   $SERVER_UNIT"
    exit 0
fi

stop_server
trap 'start_server' EXIT  # always restart on the way out, even on failure

# --- 4. Copy artifacts --------------------------------------------------------
# chown to tabularium:tabularium on packaged hosts; skip silently on dev hosts
# where the user doesn't exist (the operator is running as their own uid).
chown_tb() {
    local path="$1"
    if id tabularium >/dev/null 2>&1; then
        chown tabularium:tabularium "$path" 2>/dev/null || true
    fi
}

install -d -m700 "$DEST"
if id tabularium >/dev/null 2>&1; then chown -R tabularium:tabularium "$DEST" 2>/dev/null || true; fi

# DB: always a real copy (NOT --link). SQLite writes pages in place even in
# rollback-journal mode, so a hardlinked backup would be silently mutated by
# the next live write — corrupting the backup. A full copy is the only safe form.
cp -a "$DB_PATH" "$DEST/tabularium.db"
chown_tb "$DEST/tabularium.db"; chmod 600 "$DEST/tabularium.db"

# Config + default.
cp -a "$CONFIG_PATH" "$DEST/config.toml"; chown_tb "$DEST/config.toml"; chmod 600 "$DEST/config.toml"
[[ -f "${CONFIG_PATH}.default" ]] && { cp -a "${CONFIG_PATH}.default" "$DEST/config.toml.default"; chown_tb "$DEST/config.toml.default"; chmod 600 "$DEST/config.toml.default"; } || true

# Optional OIDC material (local paths only — a URL is not backed up).
if [[ -n "$OIDC_JWK" && -f "$OIDC_JWK" ]]; then
    cp -a "$OIDC_JWK" "$DEST/oidc.jwk"; chown_tb "$DEST/oidc.jwk"; chmod 600 "$DEST/oidc.jwk"
fi

# --- 5. Integrity-check the copy --------------------------------------------
if integrity_check "$DEST/tabularium.db"; then :; else
    echo "tb-backup: backup copy failed integrity check — removing $DEST and aborting" >&2
    rm -rf "$DEST"
    exit 1
fi

# --- 6. Prune ----------------------------------------------------------------
if (( RETENTION > 0 )); then
    # List dirs sorted newest-first by name (ISO-8601 UTC ts sorts lexically).
    # find -print0 + sort -z handles any filename; tail -z +N keeps the (N+1)th onward.
    # `|| true` neutralizes SIGPIPE if tail closes early under pipefail.
    find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\0' 2>/dev/null \
        | sort -rz 2>/dev/null | tail -z -n +$((RETENTION + 1)) 2>/dev/null \
        | { while IFS= read -r -d '' name; do
            [[ -n "$name" ]] || continue
            echo "tb-backup: pruning $BACKUP_DIR/$name"
            rm -rf "${BACKUP_DIR:?}/${name:?}"
          done; true; } || true
fi

echo "tb-backup: backup written to $DEST"