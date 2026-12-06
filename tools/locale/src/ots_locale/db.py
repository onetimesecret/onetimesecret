# tools/locale/src/ots_locale/db.py

"""SQLite connection management and schema lifecycle.

Ported from the legacy ``locales/scripts/store.py`` (connection + schema
pieces only). Query/export/import logic lives with the ``db`` command group,
not here. Path constants come from :mod:`ots_locale.config`.

Concurrency is the tool's job, not the caller's. ``tasks.db`` is a single
file shared by every parallel locale agent, so :func:`get_connection` sets
two pragmas on every connect:

- ``journal_mode=WAL`` — readers never block the writer and vice versa, which
  is what makes one-writer-per-locale fan-out safe. WAL is persisted on the
  file, but we set it each connect so a freshly created or copied DB is always
  in WAL without an out-of-band step.
- ``busy_timeout`` (= the connect ``timeout``, in ms) — on lock contention
  SQLite blocks and retries internally for this long instead of raising
  ``database is locked`` immediately. Callers and agents therefore do not need
  their own "wait and retry on locked" loop.
"""

from __future__ import annotations

import sqlite3
from contextlib import contextmanager
from typing import Iterator

from .config import DB_DIR, DB_FILE, SCHEMA_FILE

# How long (seconds) a connection waits on a held lock before giving up.
# Drives both the sqlite3 connect timeout and the busy_timeout pragma.
BUSY_TIMEOUT_SECONDS = 30


@contextmanager
def get_connection() -> Iterator[sqlite3.Connection]:
    """Context manager for database connections.

    Enables WAL and a busy timeout on every connection so concurrent locale
    agents tolerate lock contention without caller-side retry logic.
    Abstracts connection handling for future migration to libsql.
    """
    conn = sqlite3.connect(DB_FILE, timeout=BUSY_TIMEOUT_SECONDS)
    conn.row_factory = sqlite3.Row
    # Pragma setup and the yield share one try/finally so the connection is
    # ALWAYS closed — including when a setup pragma re-raises (e.g. a lock
    # timeout on the WAL switch below). Closing only after a successful setup
    # would leak the handle/lock in exactly the contended batch that triggered
    # the failure.
    try:
        # Set outside any transaction (connection is in autocommit here). Order
        # matters: install busy_timeout BEFORE the journal_mode=WAL switch, since
        # switching to WAL itself takes a write lock — with the timeout armed it
        # waits for a concurrent writer instead of raising "database is locked"
        # during connection setup. (The connect timeout above already arms a busy
        # handler, so this is belt-and-suspenders, but it keeps intent explicit
        # and survives any change to that default.)
        conn.execute(f"PRAGMA busy_timeout={BUSY_TIMEOUT_SECONDS * 1000}")
        try:
            conn.execute("PRAGMA journal_mode=WAL")
        except sqlite3.OperationalError as exc:
            # Switching journal mode is a write, which SQLite refuses on a
            # read-only DB (a copied snapshot, or a checkout where the file is
            # not writable) with "attempt to write a readonly database".
            # Read-only inspection commands (db query/export, tasks --stats)
            # must still work, so degrade gracefully in THAT case only: reads run
            # in the file's existing journal mode. Any other OperationalError —
            # notably a lock timeout, which the busy_timeout set above is meant
            # to absorb — is a real concurrency failure that WAL exists to
            # prevent; re-raise it rather than silently leaving parallel agents
            # in rollback-journal mode where they hit "database is locked".
            if "readonly" not in str(exc).lower():
                raise
        yield conn
    finally:
        conn.close()


# Schema versions - add new entries when schema changes
SCHEMA_VERSIONS = [
    ("001", "initial_tables"),
    ("002", "translation_tasks"),
    ("003", "glossary"),
    ("004", "session_log"),
    ("005", "source_status"),
    ("006", "rename_columns"),
    ("007", "translation_issues"),
    ("008", "task_source_hashes"),
    ("009", "task_exported_at"),
]


def _ensure_task_columns(conn: sqlite3.Connection) -> list[str]:
    """Additively backfill columns added to translation_tasks after its creation.

    ``migrate_schema`` re-runs ``schema.sql``, whose ``CREATE TABLE IF NOT
    EXISTS`` is a no-op once the table exists — so it can NOT add a new column
    to an existing table. SQLite has no ``ADD COLUMN IF NOT EXISTS`` either, so
    each additive column is applied by checking ``PRAGMA table_info`` and
    ``ALTER TABLE`` only when absent. Every column here must be nullable so the
    ALTER never rewrites existing rows.

    Returns the list of columns actually added (for the migrate summary).
    """
    added: list[str] = []
    cursor = conn.cursor()
    cursor.execute("PRAGMA table_info(translation_tasks)")
    existing = {row[1] for row in cursor.fetchall()}

    # 008_task_source_hashes: per-leaf en content_hash snapshot (see schema.sql).
    if "source_hashes_json" not in existing:
        cursor.execute(
            "ALTER TABLE translation_tasks ADD COLUMN source_hashes_json TEXT"
        )
        added.append("source_hashes_json")

    # 009_task_exported_at: export receipt guarding the create/reopen clobber.
    #
    # Deliberately NOT backfilled. Every pre-existing completed row lands on
    # NULL — "not known to be exported" — even though most of them almost
    # certainly were. That direction is the safe one: a false NULL costs one
    # refusal that `tasks export` (idempotent: it rewrites identical content and
    # stamps the receipt) or `--reopen` clears, while a false stamp would
    # silently drop the protection for exactly the unexported work this column
    # exists to save.
    if "exported_at" not in existing:
        cursor.execute(
            "ALTER TABLE translation_tasks ADD COLUMN exported_at TEXT"
        )
        added.append("exported_at")

    return added


def init_database(force: bool = False) -> None:
    """Initialize database from schema.sql.

    Creates a fresh database with all tables defined in schema.sql.

    Args:
        force: If True, delete existing database and recreate.
    """
    if not SCHEMA_FILE.exists():
        raise FileNotFoundError(f"Schema file not found: {SCHEMA_FILE}")

    if DB_FILE.exists():
        if force:
            DB_FILE.unlink()
            print(f"Removed existing database: {DB_FILE}")
        else:
            print(f"Database already exists: {DB_FILE}")
            print("Use --force to recreate.")
            return

    # Ensure db directory exists
    DB_DIR.mkdir(parents=True, exist_ok=True)

    schema_sql = SCHEMA_FILE.read_text(encoding="utf-8")

    with get_connection() as conn:
        cursor = conn.cursor()
        try:
            cursor.executescript(schema_sql)
            conn.commit()
        except sqlite3.Error as e:
            raise RuntimeError(f"SQL error during schema creation: {e}") from e

    print(f"Created database: {DB_FILE}")


def migrate_schema() -> None:
    """Apply schema updates to existing database.

    Runs schema.sql which uses CREATE TABLE IF NOT EXISTS,
    so it safely adds new tables without affecting existing ones.
    Tracks applied migrations in schema_migrations table.
    """
    if not SCHEMA_FILE.exists():
        raise FileNotFoundError(f"Schema file not found: {SCHEMA_FILE}")

    if not DB_FILE.exists():
        print(f"Database does not exist: {DB_FILE}")
        print("Use 'python store.py init' to create it first.")
        return

    schema = SCHEMA_FILE.read_text(encoding="utf-8")

    with get_connection() as conn:
        # Apply schema (idempotent due to IF NOT EXISTS)
        conn.executescript(schema)

        # Additive ALTERs that CREATE TABLE IF NOT EXISTS can't apply to an
        # already-existing table (e.g. a developer's pre-column tasks.db).
        added_columns = _ensure_task_columns(conn)

        # Check which versions are already recorded
        cursor = conn.cursor()
        cursor.execute("SELECT version FROM schema_migrations")
        applied = {row[0] for row in cursor.fetchall()}

        # Record any missing versions
        new_versions = []
        for version, name in SCHEMA_VERSIONS:
            if version not in applied:
                cursor.execute(
                    "INSERT INTO schema_migrations (version, name) VALUES (?, ?)",
                    (version, name),
                )
                new_versions.append(f"{version}_{name}")

        conn.commit()

    print(f"Schema applied to: {DB_FILE}")
    if added_columns:
        print(f"Columns added: {', '.join(added_columns)}")
    if new_versions:
        print(f"New migrations recorded: {', '.join(new_versions)}")
    else:
        print("Schema is up to date.")
