#!/usr/bin/env bash
# Tabularium offline restore — Tier 2 companion to tb-backup.sh.
#
# Restores from a backup dir produced by tb-backup.sh:
#   <ts>/tabularium.db          -> [server].database_path
#   <ts>/config.toml            -> /etc/tabularium/config.toml  (optional)
#   <ts>/config.toml.default    -> /etc/tabularium/config.toml.default (optional)
#   <ts>/oidc.jwk               -> [oidc].key path               (optional, local paths only)
#
# The Tantivy index dir is WIPED and rebuilt from the restored DB via `tb reindex /`,
# which is the project's drift-recovery rite (AGENTS.md:20-23; search_index.rs:67).
# SearchIndex::open recreates the dir if absent (search_index.rs:97-101).
#
# Integrity-check is run on the candidate DB BEFORE the live DB is touched, so a
# corrupt backup cannot destroy the current state.
#
# Runs as root (the operator invokes manually; not timer-driven).
#
# Usage: tb-restore.sh <backup-dir> [--no-config] [--no-reindex]
#        tb-restore.sh @latest      # picks the newest dir under TB_BACKUP_DIR
#
# Env:
#   TABULARIUM_CONFIG  — live config path (default /etc/tabularium/config.toml)
#   TB_BACKUP_DIR      — backup root (default /var/tabularium/backup)
#   TB_SQLITE3         — sqlite3 CLI (auto-detect)
#   TB_SERVER_UNIT     — systemd unit (default tabularium-server.service)
#   TB_BIN             — tb CLI binary (default /usr/bin/tb)
#   TB_API_KEY         — passed through to `tb reindex` if server authenticate=true
set -euo pipefail

CONFIG_PATH="${TABULARIUM_CONFIG:-/etc/tabularium/config.toml}"
BACKUP_DIR="${TB_BACKUP_DIR:-/var/tabularium/backup}"
SERVER_UNIT="${TB_SERVER_UNIT:-tabularium-server.service}"
TB_BIN="${TB_BIN:-/usr/bin/tb}"
DRY_RUN="${TB_RESTORE_DRY_RUN:-${TB_DRY_RUN:-}}"

RESTORE_CONFIG=1
RUN_REINDEX=1
SRC=""

die() { echo "tb-restore: $*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-config)  RESTORE_CONFIG=0; shift ;;
        --no-reindex) RUN_REINDEX=0; shift ;;
        --dry-run)    DRY_RUN=1; shift ;;
        @latest)
            # Newest backup dir, lexically sorted (ISO-8601 UTC ts sorts newest-first).
            # `|| true` neutralizes SIGPIPE from `head -z -n1` closing early under pipefail.
            SRC="$(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\0' 2>/dev/null \
                    | sort -rz 2>/dev/null | head -z -n1 2>/dev/null | tr -d '\0' || true)"
            [[ -n "$SRC" ]] || die "no backups under $BACKUP_DIR"
            SRC="$BACKUP_DIR/$SRC"
            shift
            ;;
        -h|--help)
            sed -n '2,16p' "$0"; exit 0 ;;
        -*) die "unknown flag: $1" ;;
        *)
            [[ -z "$SRC" ]] || die "only one backup-dir argument allowed"
            SRC="$1"; shift
            ;;
    esac
done
[[ -n "$SRC" ]] || die "usage: $0 <backup-dir|@latest> [--no-config] [--no-reindex]"

# Resolve @latest relative to BACKUP_DIR if the user wrote a bare name.
if [[ "$SRC" != /* ]]; then
    case "$SRC" in
        @latest) ;; # already resolved above
        *) SRC="$BACKUP_DIR/$SRC" ;;
    esac
fi
SRC="${SRC%/}"  # normalize trailing slash
[[ -d "$SRC" ]] || die "backup dir not found: $SRC"
[[ -f "$SRC/tabularium.db" ]] || die "no tabularium.db in $SRC"

SQLITE3="${TB_SQLITE3:-}"
if [[ -z "$SQLITE3" ]]; then
    command -v sqlite3 >/dev/null 2>&1 || die "sqlite3 CLI not found; set TB_SQLITE3"
    SQLITE3="$(command -v sqlite3)"
fi

# --- Parse live config to know where the DB and index live --------------------
[[ -f "$CONFIG_PATH" ]] || die "live config not found: $CONFIG_PATH"
toml_value() {
    awk '
        /^\[/ { in_server = ($0 == "[server]") }
        in_server && $1 == "'"$1"'" {
            sub(/^[^=]*=[ \t]*/, ""); gsub(/^"|"$/, ""); print; exit
        }
    ' "$CONFIG_PATH"
}
DB_PATH="$(toml_value database_path)"
INDEX_DIR="$(toml_value index_dir)"
[[ -n "$DB_PATH" ]]   || die "could not parse database_path from $CONFIG_PATH"
[[ -n "$INDEX_DIR" ]] || die "could not parse index_dir from $CONFIG_PATH"

# --- Pre-flight: integrity-check the CANDIDATE before touching the live DB ----
integrity_check() {
    local db="$1" out
    out="$("$SQLITE3" "$db" "PRAGMA integrity_check; PRAGMA foreign_key_check;" 2>&1)" || {
        echo "$out" >&2; return 1
    }
    [[ "$(echo "$out" | head -1)" == "ok" ]] || { echo "$out" >&2; return 1; }
}

echo "tb-restore: source: $SRC"
echo "tb-restore: target db:   $DB_PATH"
echo "tb-restore: target index: $INDEX_DIR (will be wiped and rebuilt)"
if [[ -n "$DRY_RUN" ]]; then
    echo "tb-restore: DRY RUN — no changes will be made"
    [[ -f "$SRC/config.toml" ]]   && echo "  would restore config.toml -> $CONFIG_PATH"
    [[ -f "$SRC/oidc.jwk" ]]      && echo "  would restore oidc.jwk"
    echo "  would run: $TB_BIN reindex /"
    exit 0
fi

if integrity_check "$SRC/tabularium.db"; then
    echo "tb-restore: candidate integrity_check ok"
else
    die "candidate $SRC/tabularium.db failed integrity check — aborting before any change"
fi

# --- Stop the server ----------------------------------------------------------
stop_server() {
    if systemctl is-active --quiet "$SERVER_UNIT" 2>/dev/null; then
        echo "tb-restore: stopping $SERVER_UNIT"
        systemctl stop "$SERVER_UNIT"
    else
        echo "tb-restore: $SERVER_UNIT not active"
    fi
}
start_server() {
    echo "tb-restore: starting $SERVER_UNIT"
    systemctl start "$SERVER_UNIT" || true
}

stop_server
trap 'start_server' EXIT

# --- Snapshot the current live DB aside (best-effort) so a botched restore ----
# is recoverable. Skip if the live DB is missing (fresh-host first restore).
if [[ -f "$DB_PATH" ]]; then
    PRE="$(dirname "$DB_PATH")/.pre-restore.$(date -u +%Y%m%dT%H%M%SZ).db"
    echo "tb-restore: saving current DB to $PRE (best-effort)"
    cp -a "$DB_PATH" "$PRE"
fi

# --- Restore DB, config, OIDC -------------------------------------------------
# chown to tabularium:tabularium on packaged hosts; skip silently on dev hosts.
chown_tb() {
    local path="$1"
    if id tabularium >/dev/null 2>&1; then
        chown tabularium:tabularium "$path" 2>/dev/null || true
    fi
}

install -d -m700 "$(dirname "$DB_PATH")"
if id tabularium >/dev/null 2>&1; then chown tabularium:tabularium "$(dirname "$DB_PATH")" 2>/dev/null || true; fi

# Unlink the live DB before copying the backup over it: the backup may be a hardlink
# to the live file (tb-backup.sh uses `cp -a --link` when same-filesystem), in which
# case `cp` would refuse same-inode copy. The pre-restore snapshot already preserved
# the live DB above, so removing here is safe.
rm -f "$DB_PATH"
cp -a "$SRC/tabularium.db" "$DB_PATH"
chown_tb "$DB_PATH"; chmod 600 "$DB_PATH"

if (( RESTORE_CONFIG )); then
    if [[ -f "$SRC/config.toml" ]]; then
        cp -a "$SRC/config.toml" "$CONFIG_PATH"
        chown_tb "$CONFIG_PATH"; chmod 600 "$CONFIG_PATH"
    fi
    if [[ -f "$SRC/config.toml.default" ]]; then
        cp -a "$SRC/config.toml.default" "${CONFIG_PATH}.default"
        chown_tb "${CONFIG_PATH}.default"; chmod 600 "${CONFIG_PATH}.default"
    fi
fi

if [[ -f "$SRC/oidc.jwk" ]]; then
    # Resolve [oidc].key from the restored config (or live config if --no-config).
    JWK_DEST="$(awk '/^\[oidc\]/{f=1;next} /^\[/{f=0} f && $1=="key"{sub(/^[^=]*=[ \t]*/,""); gsub(/^"|"$/,""); print; exit}' "$CONFIG_PATH")"
    if [[ "$JWK_DEST" == /* ]]; then
        install -d -m700 "$(dirname "$JWK_DEST")"
        if id tabularium >/dev/null 2>&1; then chown tabularium:tabularium "$(dirname "$JWK_DEST")" 2>/dev/null || true; fi
        cp -a "$SRC/oidc.jwk" "$JWK_DEST"
        chown_tb "$JWK_DEST"; chmod 600 "$JWK_DEST"
        echo "tb-restore: restored oidc.jwk -> $JWK_DEST"
    else
        echo "tb-restore: [oidc].key is not a local path ('$JWK_DEST'); skipping JWK restore" >&2
    fi
fi

# --- Wipe the Tantivy index dir; SearchIndex::open recreates it on start ------
# (search_index.rs:97-101; stale-schema hint at :67 instructs exactly this.)
if [[ -d "$INDEX_DIR" ]]; then
    echo "tb-restore: wiping $INDEX_DIR (will be rebuilt by 'tb reindex /')"
    rm -rf "$INDEX_DIR"
fi

start_server
trap - EXIT  # server is back up; reindex talks to it over RPC

# --- Rebuild the search index from the restored DB ----------------------------
if (( RUN_REINDEX )); then
    if [[ -x "$TB_BIN" ]]; then
        echo "tb-restore: rebuilding search index via $TB_BIN reindex /"
        # TB_API_KEY passes through automatically if the server has authenticate=true.
        "$TB_BIN" reindex /
    else
        echo "tb-restore: $TB_BIN not found — start the server and run 'tb reindex /' manually" >&2
    fi
fi

echo "tb-restore: done. (pre-restore snapshot, if any: ${PRE:-<none>})"