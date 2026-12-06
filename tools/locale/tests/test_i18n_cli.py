# tools/locale/tests/test_i18n_cli.py

"""Characterization smoke suite for the locale CLI.

The suite drives the *real* CLI (``python -m ots_locale``, what ``bin/locale``
starts) as a subprocess against a throwaway tmp tree, isolated through the
``I18N_*`` environment overrides in :mod:`ots_locale.config`. It asserts behavioural
*invariants* -- determinism, no-loss round-trips, checksum verification --
rather than frozen golden bytes, so it stays green as locale content evolves
while still catching regressions in the tooling itself.

These are the properties the one-time differential verification proved (old
loose scripts vs the new package) frozen as executable, committed checks. The
old scripts are gone, so a true differential is no longer possible; these
invariants are the durable equivalent.

Runs on the standard library inside the package's environment (``pytest``
is an optional convenience: ``uv run --extra test``):

    uv run --locked --project tools/locale python -m unittest discover -s tools/locale/tests
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

# tools/locale/tests/<this file>
#   parents[0] = tests   parents[1] = tools/locale   parents[3] = repo root
ROOT = Path(__file__).resolve().parents[3]
LOCALES_DIR = ROOT / "locales"
# The package entry point. The suite runs in the package's environment
# (uv run --project tools/locale), where ots_locale is installed.
CLI = [sys.executable, "-m", "ots_locale"]
REAL_EN = LOCALES_DIR / "content" / "en"
REAL_SCHEMA = LOCALES_DIR / "db" / "schema.sql"


def _en_slice(n: int = 4) -> list[Path]:
    """The ``n`` smallest real ``en`` files.

    Real files are guaranteed-valid inputs (no brittle hand-authored
    fixtures); the smallest keep each subprocess fast.
    """
    files = sorted(REAL_EN.glob("*.json"), key=lambda p: p.stat().st_size)
    return files[:n]


def _texts(locale_dir: Path) -> dict[str, str]:
    """Flatten ``{key: text}`` across every JSON file in a content locale dir."""
    out: dict[str, str] = {}
    for f in sorted(locale_dir.glob("*.json")):
        for key, val in json.loads(f.read_text("utf-8")).items():
            if isinstance(val, dict):
                out[key] = val.get("text", "")
    return out


def _dir_bytes(d: Path) -> dict[str, bytes]:
    """Snapshot ``{filename: raw bytes}`` for every JSON file in a dir."""
    return {p.name: p.read_bytes() for p in sorted(d.glob("*.json"))}


class I18nCliTestCase(unittest.TestCase):
    """Base case: a fresh env-isolated tmp tree + CLI runner per test."""

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="i18n-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)

        self.content = self.tmp / "content"
        self.generated = self.tmp / "generated"
        self.db_dir = self.tmp / "db"
        (self.content / "en").mkdir(parents=True)
        self.db_dir.mkdir(parents=True)

        # init/migrate read SCHEMA_FILE == DB_DIR/schema.sql; seed the real one.
        shutil.copy(REAL_SCHEMA, self.db_dir / "schema.sql")
        for f in _en_slice():
            shutil.copy(f, self.content / "en" / f.name)

        # Drop every ambient I18N_* override before re-adding our own: an
        # exported I18N_DB_FILE in the developer's shell outranks
        # I18N_DB_DIR (config.py cascades DB_DIR -> DB_FILE only as a
        # default) and would point the whole suite at the real tasks.db.
        self.env = {
            k: v for k, v in os.environ.items() if not k.startswith("I18N_")
        }
        self.env.update(
            {
                "I18N_CONTENT_DIR": str(self.content),
                "I18N_GENERATED_DIR": str(self.generated),
                "I18N_DB_DIR": str(self.db_dir),
            }
        )

    def run_cli(
        self, *args: str, cwd: Path | None = None, env: dict | None = None
    ) -> subprocess.CompletedProcess:
        return subprocess.run(
            [*CLI, *args],
            cwd=str(cwd) if cwd else None,
            env=env or self.env,
            capture_output=True,
            text=True,
        )

    def assertOk(
        self, proc: subprocess.CompletedProcess, msg: str = ""
    ) -> None:
        self.assertEqual(
            proc.returncode,
            0,
            f"{msg or 'command'} exited {proc.returncode}\n"
            f"--- stdout ---\n{proc.stdout}\n--- stderr ---\n{proc.stderr}",
        )


class EnvSeamTest(I18nCliTestCase):
    """The production seam the rest of the suite depends on."""

    def test_overrides_redirect_every_surface(self) -> None:
        code = (
            "import json, ots_locale.config as c\n"
            "print(json.dumps({"
            "'content': str(c.CONTENT_DIR), 'en': str(c.EN_DIR),"
            "'gen': str(c.GENERATED_DIR), 'dbdir': str(c.DB_DIR),"
            "'dbfile': str(c.DB_FILE), 'schema': str(c.SCHEMA_FILE)}))"
        )
        proc = subprocess.run(
            [sys.executable, "-c", code],
            env=self.env,
            capture_output=True,
            text=True,
        )
        self.assertOk(proc, "import config")
        cfg = json.loads(proc.stdout)
        self.assertEqual(cfg["content"], str(self.content))
        # EN_DIR and the default DB_FILE must cascade from the overridden dirs.
        self.assertEqual(cfg["en"], str(self.content / "en"))
        self.assertEqual(cfg["gen"], str(self.generated))
        self.assertEqual(cfg["dbdir"], str(self.db_dir))
        self.assertEqual(cfg["dbfile"], str(self.db_dir / "tasks.db"))
        self.assertEqual(cfg["schema"], str(self.db_dir / "schema.sql"))


class ContentCompileTest(I18nCliTestCase):
    def _compile(self, out: Path) -> subprocess.CompletedProcess:
        # compile is merged-only now: one nested JSON file per locale.
        return self.run_cli(
            "content", "compile", "--all", "--output-dir", str(out)
        )

    def test_compile_is_deterministic(self) -> None:
        a, b = self.tmp / "outA", self.tmp / "outB"
        self.assertOk(self._compile(a), "compile A")
        self.assertOk(self._compile(b), "compile B")
        names = sorted(p.name for p in a.glob("*.json"))
        self.assertIn("en.json", names)
        for name in names:
            self.assertEqual(
                (a / name).read_bytes(),
                (b / name).read_bytes(),
                f"{name} differs between two compiles (nondeterministic output)",
            )

    def test_compile_output_is_valid_nonempty_json(self) -> None:
        out = self.tmp / "out"
        self.assertOk(self._compile(out))
        data = json.loads((out / "en.json").read_text("utf-8"))
        self.assertTrue(data, "merged en.json compiled empty")


class ContentDecompileTest(I18nCliTestCase):
    """compile writes generated/locales; decompile recovers edits to content.

    Both ends use GENERATED_DIR (the I18N_GENERATED_DIR override ==
    ``self.generated``), so no ``--output-dir`` is needed -- compile lands
    exactly where decompile reads.
    """

    def test_source_roundtrip_is_lossless(self) -> None:
        before = _texts(self.content / "en")
        self.assertOk(self.run_cli("content", "compile", "en"), "compile en")
        self.assertTrue(
            (self.generated / "en.json").exists(),
            "compile en did not write the merged generated file",
        )
        self.assertOk(
            self.run_cli("content", "decompile", "en"), "decompile en"
        )
        self.assertEqual(
            before,
            _texts(self.content / "en"),
            "compile->decompile round-trip changed en content text",
        )

    def test_fallback_routes_via_source_layout(self) -> None:
        # The redesign delta: a key the target locale has not split into its own
        # files yet must route through the SOURCE locale's layout. en owns
        # web.A.x in auth.json; eo has no auth.json; an edited generated/eo.json
        # must land in a freshly created content/eo/auth.json.
        (self.content / "en" / "auth.json").write_text(
            '{"web.A.x": {"text": "Hello"}}', "utf-8"
        )
        self.generated.mkdir(parents=True, exist_ok=True)
        (self.generated / "eo.json").write_text(
            '{"web": {"A": {"x": "Saluton"}}}', "utf-8"
        )
        self.assertOk(
            self.run_cli("content", "decompile", "eo"), "decompile eo"
        )
        target = self.content / "eo" / "auth.json"
        self.assertTrue(
            target.exists(),
            "source-layout fallback did not create content/eo/auth.json",
        )
        data = json.loads(target.read_text("utf-8"))
        self.assertEqual(data["web.A.x"]["text"], "Saluton")


class ContentHashesTest(I18nCliTestCase):
    def test_hashes_adds_then_is_idempotent(self) -> None:
        # Append a bare new key (the documented form) lacking a content_hash.
        target = sorted((self.content / "en").glob("*.json"))[0]
        doc = json.loads(target.read_text("utf-8"))
        doc["web.TEST.idempotence"] = {"text": "Just testing hashes"}
        target.write_text(
            json.dumps(doc, ensure_ascii=False, indent=2), "utf-8"
        )

        self.assertOk(
            self.run_cli("content", "hashes", "--apply"), "hashes (first)"
        )
        first = _dir_bytes(self.content / "en")
        # The new key must have been populated with a content_hash.
        self.assertIn(
            "content_hash",
            json.loads(target.read_text("utf-8"))["web.TEST.idempotence"],
            "hashes did not populate content_hash for the new key",
        )

        self.assertOk(
            self.run_cli("content", "hashes", "--apply"), "hashes (second)"
        )
        self.assertEqual(
            first,
            _dir_bytes(self.content / "en"),
            "second hashes run was not a no-op (non-idempotent)",
        )


class ContentRemoveKeyTest(I18nCliTestCase):
    """Deleting whole keys, and deriving that set from the source locale."""

    def setUp(self) -> None:
        super().setUp()
        # A translated locale mirroring en, plus the residue of a source-side
        # rename: a stale key, and a live sibling whose name contains it.
        self.target = sorted((self.content / "en").glob("*.json"))[0]
        en = json.loads(self.target.read_text("utf-8"))
        en["web.TEST.status_enabled"] = {"text": "Enabled"}
        self.target.write_text(
            json.dumps(en, ensure_ascii=False, indent=2) + "\n", "utf-8"
        )

        self.de = self.content / "de"
        self.de.mkdir(parents=True)
        self.de_file = self.de / self.target.name
        translated = dict(en)
        translated["web.TEST.enabled"] = {"text": "Aktiviert"}
        self.de_file.write_text(
            json.dumps(translated, ensure_ascii=False, indent=2) + "\n", "utf-8"
        )

    def _de_keys(self) -> set[str]:
        return set(json.loads(self.de_file.read_text("utf-8")))

    def test_requires_a_key_selector(self) -> None:
        proc = self.run_cli("content", "remove-key", str(self.de_file))
        self.assertNotEqual(
            proc.returncode, 0, "remove-key with no selector should fail"
        )

    def test_dry_run_is_the_default(self) -> None:
        before = self.de_file.read_bytes()
        self.assertOk(
            self.run_cli(
                "content",
                "remove-key",
                "--key",
                "web.TEST.enabled",
                str(self.de_file),
            ),
            "remove-key dry run",
        )
        self.assertEqual(
            before, self.de_file.read_bytes(), "dry run wrote to the file"
        )

    def test_named_key_removal_is_exact(self) -> None:
        self.assertOk(
            self.run_cli(
                "content",
                "remove-key",
                "--apply",
                "--key",
                "web.TEST.enabled",
                str(self.de_file),
            ),
            "remove-key --apply",
        )
        keys = self._de_keys()
        self.assertNotIn("web.TEST.enabled", keys)
        self.assertIn(
            "web.TEST.status_enabled",
            keys,
            "substring-matching key was collaterally deleted",
        )

    def test_orphans_derives_the_set_from_the_source_locale(self) -> None:
        self.assertOk(
            self.run_cli(
                "content", "remove-key", "--orphans", "--apply", str(self.de_file)
            ),
            "remove-key --orphans",
        )
        self.assertEqual(
            self._de_keys(),
            set(json.loads(self.target.read_text("utf-8"))),
            "--orphans did not converge the locale onto the source key set",
        )

    def test_orphans_skips_non_object_source_documents(self) -> None:
        # A source file that parses but is not a mapping: load_json_file only
        # falls back to {} on a decode error, so this arrives as a list and a
        # truthiness-only guard would call every translated key an orphan.
        self.target.write_text(
            json.dumps(["web.TEST.enabled"], indent=2) + "\n", "utf-8"
        )
        before = self._de_keys()
        self.assertOk(
            self.run_cli(
                "content", "remove-key", "--orphans", "--apply", str(self.de_file)
            ),
            "remove-key --orphans against a non-object source",
        )
        self.assertEqual(
            before,
            self._de_keys(),
            "a non-object source file emptied the locale file",
        )

    def test_non_object_target_documents_are_left_alone(self) -> None:
        stray = self.de / "array-shaped.json"
        stray.write_text(json.dumps(["web.TEST.enabled"], indent=2) + "\n", "utf-8")
        before = stray.read_bytes()
        self.assertOk(
            self.run_cli(
                "content",
                "remove-key",
                "--apply",
                "--key",
                "web.TEST.enabled",
                str(stray),
            ),
            "remove-key against a non-object target",
        )
        self.assertEqual(
            before, stray.read_bytes(), "a non-object target file was rewritten"
        )

    def test_orphans_skips_files_with_no_source_counterpart(self) -> None:
        stray = self.de / "no-such-source-file.json"
        stray.write_text(
            json.dumps({"web.TEST.only_here": {"text": "x"}}, indent=2) + "\n",
            "utf-8",
        )
        self.assertOk(
            self.run_cli(
                "content", "remove-key", "--orphans", "--apply", str(stray)
            ),
            "remove-key --orphans on a sourceless file",
        )
        self.assertEqual(
            set(json.loads(stray.read_text("utf-8"))),
            {"web.TEST.only_here"},
            "a missing source file emptied the locale file",
        )


class DbRoundTripTest(I18nCliTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.assertOk(self.run_cli("db", "init"), "db init")

    def _glossary_count(self) -> int:
        proc = self.run_cli(
            "db", "query", "--json", "SELECT COUNT(*) AS c FROM glossary"
        )
        self.assertOk(proc, "count")
        return json.loads(proc.stdout)[0]["c"]

    def test_export_import_roundtrip(self) -> None:
        # gap #3: checksum-verified export -> wipe -> restore.
        self.assertOk(
            self.run_cli(
                "db",
                "query",
                "INSERT INTO glossary (locale, term, translation) "
                "VALUES ('eo', 'secret', 'sekreto')",
            ),
            "insert",
        )
        self.assertOk(self.run_cli("db", "export", "glossary"), "export")
        self.assertTrue((self.db_dir / "glossary.sql").exists())
        self.assertTrue((self.db_dir / "checksums.sha256").exists())

        self.assertOk(
            self.run_cli("db", "query", "DELETE FROM glossary"), "wipe"
        )
        self.assertEqual(self._glossary_count(), 0)

        self.assertOk(self.run_cli("db", "import"), "import")
        self.assertEqual(self._glossary_count(), 1)
        restored = self.run_cli(
            "db",
            "query",
            "--json",
            "SELECT translation FROM glossary WHERE term = 'secret'",
        )
        self.assertIn("sekreto", restored.stdout)

    def test_session_add_list_export_roundtrip(self) -> None:
        # session_log has no automatic writer: add -> list -> export -> count.
        notes = "29-locale drain\nrecoveries: bg, nl\naudit clean"
        self.assertOk(
            self.run_cli(
                "db", "session", "add",
                "--tasks", "6090",
                "--notes", notes,
            ),
            "session add",
        )

        listed = self.run_cli("db", "session", "list")
        self.assertOk(listed, "session list")
        # Embedded newlines must not break the table into extra rows.
        self.assertIn("(1 rows)", listed.stdout)
        self.assertIn("6090", listed.stdout)

        self.assertOk(
            self.run_cli("db", "export", "session_log"), "export session_log"
        )
        self.assertTrue((self.db_dir / "session_log.sql").exists())

        count = self.run_cli(
            "db", "query", "--json",
            "SELECT COUNT(*) AS c FROM session_log",
        )
        self.assertOk(count, "count")
        self.assertEqual(json.loads(count.stdout)[0]["c"], 1)

    def test_session_add_rejects_bad_date(self) -> None:
        proc = self.run_cli(
            "db", "session", "add", "--date", "not-a-date", "--tasks", "1"
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("invalid iso", (proc.stdout + proc.stderr).lower())

    def test_import_rejects_checksum_mismatch(self) -> None:
        self.assertOk(
            self.run_cli(
                "db",
                "query",
                "INSERT INTO glossary (locale, term, translation) "
                "VALUES ('eo', 'term', 'value')",
            ),
            "insert",
        )
        self.assertOk(self.run_cli("db", "export", "glossary"), "export")

        # Tamper with the SQL after its checksum was recorded.
        sql = self.db_dir / "glossary.sql"
        sql.write_text(sql.read_text("utf-8") + "\n-- tampered\n", "utf-8")

        self.assertOk(
            self.run_cli("db", "query", "DELETE FROM glossary"), "wipe"
        )
        proc = self.run_cli("db", "import")
        # Verify path must warn and skip; the row must stay gone.
        self.assertIn("mismatch", (proc.stdout + proc.stderr).lower())
        self.assertEqual(self._glossary_count(), 0)


class TasksFlowTest(I18nCliTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.assertOk(self.run_cli("db", "init"), "db init")

    def test_create_next_update_export_roundtrip(self) -> None:
        self.assertOk(self.run_cli("tasks", "create", "eo", "--apply"), "create")
        nxt = self.run_cli("tasks", "next", "eo", "--json")
        self.assertOk(nxt, "next")
        task = json.loads(nxt.stdout)
        # task["keys"] is keyed by leaf name; the export lands under the full
        # dotted key (level_path + "." + leaf).
        leaf = next(iter(task["keys"]))
        full_key = f"{task['level_path']}.{leaf}"
        self.assertOk(
            self.run_cli(
                "tasks",
                "update",
                str(task["id"]),
                json.dumps({leaf: "TRADUKO"}),
            ),
            "update",
        )
        self.assertOk(self.run_cli("tasks", "export", "eo"), "export")
        landed = _texts(self.content / "eo")
        self.assertEqual(
            landed.get(full_key),
            "TRADUKO",
            "exported translation did not reach content/eo at the expected key",
        )

    def test_create_missing_only_enqueues_only_untranslated(self) -> None:
        # Mirror en into eo as if fully translated, then knock out ONE key so
        # exactly one untranslated key remains for --missing-only to find.
        import sqlite3

        eo = self.content / "eo"
        eo.mkdir(parents=True)
        victim: tuple[Path, str] | None = None
        for f in sorted((self.content / "en").glob("*.json")):
            data = json.loads(f.read_text("utf-8"))
            shutil.copy(f, eo / f.name)
            translatable = [
                k
                for k, v in data.items()
                if isinstance(v, dict)
                and not v.get("skip")
                and v.get("text", "") != ""
                and not k.startswith("_")
            ]
            if victim is None and len(translatable) >= 2:
                victim = (eo / f.name, translatable[0])
        self.assertIsNotNone(victim, "need an en file with >=2 translatable keys")
        path, missing_key = victim
        d = json.loads(path.read_text("utf-8"))
        del d[missing_key]
        path.write_text(json.dumps(d), encoding="utf-8")

        self.assertOk(
            self.run_cli("tasks", "create", "eo", "--missing-only", "--apply"),
            "create --missing-only",
        )
        conn = sqlite3.connect(self.db_dir / "tasks.db")
        rows = conn.execute(
            "SELECT level_path, keys_json FROM translation_tasks "
            "WHERE locale='eo'"
        ).fetchall()
        conn.close()
        enqueued = [
            f"{level_path}.{leaf}"
            for level_path, keys_json in rows
            for leaf in json.loads(keys_json)
        ]
        self.assertEqual(
            enqueued,
            [missing_key],
            f"missing-only enqueued {enqueued}, expected only {missing_key}",
        )

    def test_create_is_catch_up_only_and_all_is_rejected(self) -> None:
        # create has exactly one mode (catch-up) and one write gate (--apply):
        # a fully-translated locale enqueues NOTHING, a preview never reaches
        # the DB even when there IS work, and the retired target-blind --all is
        # refused outright rather than silently ignored.
        import sqlite3

        eo = self.content / "eo"
        eo.mkdir(parents=True)
        victim: tuple[Path, str] | None = None
        for f in sorted((self.content / "en").glob("*.json")):
            data = json.loads(f.read_text("utf-8"))
            shutil.copy(f, eo / f.name)
            translatable = [
                k
                for k, v in data.items()
                if isinstance(v, dict)
                and not v.get("skip")
                and v.get("text", "") != ""
                and not k.startswith("_")
            ]
            if victim is None and translatable:
                victim = (eo / f.name, translatable[0])
        self.assertIsNotNone(victim, "need an en file with a translatable key")

        def enqueued() -> int:
            conn = sqlite3.connect(self.db_dir / "tasks.db")
            rows = conn.execute(
                "SELECT keys_json FROM translation_tasks WHERE locale='eo'"
            ).fetchall()
            conn.close()
            return sum(len(json.loads(k)) for (k,) in rows)

        # Applied create: fully-translated locale, nothing to do.
        self.assertOk(self.run_cli("tasks", "create", "eo", "--apply"), "create")
        self.assertEqual(
            enqueued(), 0, "create re-enqueued already-translated keys"
        )

        # Now there is real work — but without --apply it stays a preview.
        path, missing_key = victim
        d = json.loads(path.read_text("utf-8"))
        del d[missing_key]
        path.write_text(json.dumps(d), encoding="utf-8")

        self.assertOk(self.run_cli("tasks", "create", "eo"), "preview")
        self.assertEqual(enqueued(), 0, "create without --apply wrote to the DB")

        self.assertOk(
            self.run_cli("tasks", "create", "eo", "--apply"), "create --apply"
        )
        self.assertGreater(enqueued(), 0, "--apply enqueued nothing")

        # --all is gone: argparse must reject it, so a caller that still passes
        # it fails loudly instead of quietly getting a catch-up run.
        for flag in ("--all", "--all --apply"):
            rejected = self.run_cli("tasks", "create", "eo", *flag.split())
            self.assertNotEqual(
                rejected.returncode, 0, f"{flag} must be rejected"
            )

        # --missing-only still parses (old scripts/slash commands pass it), but
        # contradicting the current default is an error, not a preference.
        self.assertOk(
            self.run_cli("tasks", "create", "eo", "--missing-only", "--apply"),
            "create --missing-only (accepted, now the default)",
        )
        contradiction = self.run_cli(
            "tasks", "create", "eo", "--apply", "--dry-run"
        )
        self.assertNotEqual(
            contradiction.returncode, 0, "--apply --dry-run must not succeed"
        )

    def test_export_skips_empty_translation_preserving_skip(self) -> None:
        # An empty/whitespace completed translation must not blank existing
        # content or strip an intentional skip flag on export.
        import sqlite3

        eo = self.content / "eo"
        eo.mkdir(parents=True)
        en_files = sorted((self.content / "en").glob("*.json"))
        data = json.loads(en_files[0].read_text("utf-8"))
        full_key = next(
            k
            for k, v in data.items()
            if isinstance(v, dict)
            and not v.get("skip")
            and v.get("text", "") != ""
            and not k.startswith("_")
        )
        level_path, _, leaf = full_key.rpartition(".")
        # Seed eo with this key intentionally skipped + a value to preserve.
        (eo / en_files[0].name).write_text(
            json.dumps({full_key: {"text": "KEEP", "skip": True}}),
            encoding="utf-8",
        )
        self.assertOk(self.run_cli("tasks", "create", "eo", "--apply"), "create")
        db = sqlite3.connect(self.db_dir / "tasks.db")
        (task_id,) = db.execute(
            "SELECT id FROM translation_tasks "
            "WHERE locale='eo' AND file=? AND level_path=?",
            (en_files[0].name, level_path),
        ).fetchone()
        db.close()
        self.assertOk(
            self.run_cli(
                "tasks", "update", str(task_id), json.dumps({leaf: "   "})
            ),
            "update blank",
        )
        self.assertOk(self.run_cli("tasks", "export", "eo"), "export")
        after = json.loads((eo / en_files[0].name).read_text("utf-8"))
        self.assertEqual(
            after[full_key].get("text"),
            "KEEP",
            "empty translation blanked an existing value",
        )
        self.assertTrue(
            after[full_key].get("skip"),
            "empty translation stripped an intentional skip flag",
        )

    def test_next_human_header_uses_locale_not_hardcoded(self) -> None:
        # Regression: format_task_human once hardcoded 'Esperanto' as the third
        # column header for every locale.
        self.assertOk(self.run_cli("tasks", "create", "eo", "--apply"), "create")
        proc = self.run_cli("tasks", "next", "eo")
        self.assertOk(proc, "next")
        self.assertIn("eo", proc.stdout)
        self.assertNotIn("Esperanto", proc.stdout)


class StaleKeysWatermarkTest(I18nCliTestCase):
    """Staleness detection + source_hash watermark stamping (schema 008).

    Uses a hand-built controlled tree (literal content_hash / source_hash
    values) instead of the real en slice, so the missing / stale / current
    classification is exact and independent of live locale content.
    """

    def setUp(self) -> None:
        super().setUp()
        # Replace the copied real en slice with a controlled 3-key file.
        en = self.content / "en"
        for f in en.glob("*.json"):
            f.unlink()
        en_doc = {
            "web.C.tagline": {"text": "Tagline", "content_hash": "aaaa1111"},
            "web.C.power": {"text": "Powered", "content_hash": "bbbb2222"},
            "web.C.ok": {"text": "Okay", "content_hash": "cccc3333"},
        }
        (en / "00.json").write_text(json.dumps(en_doc), "utf-8")

        de = self.content / "de"
        de.mkdir(parents=True)
        de_doc = {
            # translated but the watermark no longer matches en -> STALE
            "web.C.tagline": {"text": "Alt", "source_hash": "deadbeef"},
            # missing entirely -> MISSING
            # translated and watermark matches en -> CURRENT (must not requeue)
            "web.C.ok": {"text": "OK", "source_hash": "cccc3333"},
        }
        (de / "00.json").write_text(json.dumps(de_doc), "utf-8")

        self.assertOk(self.run_cli("db", "init"), "db init")

    def _enqueued(self) -> set[str]:
        import sqlite3

        conn = sqlite3.connect(self.db_dir / "tasks.db")
        rows = conn.execute(
            "SELECT level_path, keys_json FROM translation_tasks WHERE locale='de'"
        ).fetchall()
        conn.close()
        return {
            f"{lp}.{leaf}" for lp, kj in rows for leaf in json.loads(kj)
        }

    def test_missing_only_enqueues_missing_and_stale_not_current(self) -> None:
        self.assertOk(
            self.run_cli("tasks", "create", "de", "--missing-only", "--apply"),
            "create --missing-only",
        )
        self.assertEqual(
            self._enqueued(),
            {"web.C.tagline", "web.C.power"},
            "catch-up should enqueue the stale + missing keys but not the "
            "current one",
        )

    def test_snapshot_is_stored_per_leaf(self) -> None:
        import sqlite3

        self.assertOk(
            self.run_cli("tasks", "create", "de", "--missing-only", "--apply"),
            "create",
        )
        conn = sqlite3.connect(self.db_dir / "tasks.db")
        (snap,) = conn.execute(
            "SELECT source_hashes_json FROM translation_tasks WHERE locale='de'"
        ).fetchone()
        conn.close()
        snapshot = json.loads(snap)
        # The snapshot carries the CURRENT en content_hash for each enqueued leaf.
        self.assertEqual(snapshot.get("tagline"), "aaaa1111")
        self.assertEqual(snapshot.get("power"), "bbbb2222")

    def test_export_stamps_and_advances_source_hash(self) -> None:
        self.assertOk(
            self.run_cli("tasks", "create", "de", "--missing-only", "--apply"),
            "create",
        )
        nxt = json.loads(self.run_cli("tasks", "next", "de", "--json").stdout)
        trans = {leaf: f"X-{leaf}" for leaf in nxt["keys"]}
        self.assertOk(
            self.run_cli(
                "tasks", "update", str(nxt["id"]), json.dumps(trans)
            ),
            "update",
        )
        self.assertOk(self.run_cli("tasks", "export", "de"), "export")
        de = json.loads((self.content / "de" / "00.json").read_text("utf-8"))
        # Stale key's watermark advanced from deadbeef to the current en hash,
        # clearing staleness; the new key got a truthful watermark immediately.
        self.assertEqual(de["web.C.tagline"]["source_hash"], "aaaa1111")
        self.assertEqual(de["web.C.power"]["source_hash"], "bbbb2222")

    def test_stats_coverage_reports_stale(self) -> None:
        proc = self.run_cli("tasks", "next", "de", "--stats")
        self.assertOk(proc, "stats")
        self.assertIn("Coverage", proc.stdout)
        # tagline stale, power missing, ok current.
        self.assertRegex(proc.stdout, r"stale.*:\s*1")
        self.assertRegex(proc.stdout, r"missing.*:\s*1")
        self.assertRegex(proc.stdout, r"current:\s*1")

    def _complete_the_level(self) -> dict:
        """create -> claim -> translate, leaving one completed unexported row."""
        self.assertOk(
            self.run_cli("tasks", "create", "de", "--missing-only", "--apply"),
            "create",
        )
        nxt = json.loads(self.run_cli("tasks", "next", "de", "--json").stdout)
        trans = {leaf: f"T-{leaf}" for leaf in nxt["keys"]}
        self.assertOk(
            self.run_cli("tasks", "update", str(nxt["id"]), json.dumps(trans)),
            "complete",
        )
        return nxt

    def _drift_en_tagline(self, new_hash: str) -> None:
        """Move en's tagline content_hash so the level is re-emitted as stale."""
        en = self.content / "en" / "00.json"
        doc = json.loads(en.read_text("utf-8"))
        doc["web.C.tagline"]["content_hash"] = new_hash
        en.write_text(json.dumps(doc), "utf-8")

    def _row(self, *columns: str) -> tuple:
        import sqlite3

        conn = sqlite3.connect(self.db_dir / "tasks.db")
        row = conn.execute(
            f"SELECT {', '.join(columns)} FROM translation_tasks "
            "WHERE locale='de'"
        ).fetchone()
        conn.close()
        return row

    def test_recreate_refuses_to_discard_unexported_work(self) -> None:
        # The gate: completed + never exported means this DB row is the only
        # copy, so create --apply must refuse the WHOLE run and leave it intact.
        self._complete_the_level()
        self._drift_en_tagline("newhash1")

        proc = self.run_cli(
            "tasks", "create", "de", "--missing-only", "--apply"
        )
        self.assertEqual(
            proc.returncode, 3, f"expected refusal exit 3\n{proc.stderr}"
        )
        # Names the level at risk, so the operator can judge what's at stake.
        self.assertIn("00.json:web.C", proc.stderr)
        self.assertIn("never exported", proc.stderr)

        status, translations = self._row("status", "translations_json")
        self.assertEqual(
            status, "completed", "refused run must not touch the row"
        )
        self.assertEqual(
            json.loads(translations)["tagline"],
            "T-tagline",
            "refused run discarded the translations it refused to discard",
        )

    def test_reopen_flag_discards_unexported_work_deliberately(self) -> None:
        self._complete_the_level()
        self._drift_en_tagline("newhash1")

        self.assertOk(
            self.run_cli(
                "tasks", "create", "de", "--apply", "--reopen"
            ),
            "create --reopen",
        )
        status, translations = self._row("status", "translations_json")
        self.assertEqual(status, "pending")
        self.assertIsNone(translations)

    def test_export_then_recreate_needs_no_flag(self) -> None:
        # The routine catch-up path must stay quiet: once the text is on disk,
        # reopening costs nothing, so no gate, no flag, no prompt.
        self._complete_the_level()
        self.assertOk(self.run_cli("tasks", "export", "de"), "export")
        self._drift_en_tagline("newhash1")
        self.assertOk(
            self.run_cli(
                "tasks", "create", "de", "--missing-only", "--apply"
            ),
            "create after export must not be gated",
        )

    def test_export_stamps_the_receipt(self) -> None:
        self._complete_the_level()
        self.assertIsNone(
            self._row("exported_at")[0],
            "a completed-but-unexported row must have no receipt",
        )
        self.assertOk(self.run_cli("tasks", "export", "de"), "export")
        self.assertIsNotNone(
            self._row("exported_at")[0],
            "export must stamp exported_at on the rows it wrote",
        )

    def test_revising_an_exported_level_reprotects_it(self) -> None:
        # Export, then edit the translation in place without re-exporting. The
        # receipt is now a lie (content/ holds the OLD text), so it must be
        # cleared and the next create must be gated again.
        nxt = self._complete_the_level()
        self.assertOk(self.run_cli("tasks", "export", "de"), "export")
        self.assertOk(
            self.run_cli(
                "tasks",
                "update",
                str(nxt["id"]),
                json.dumps({leaf: f"REV-{leaf}" for leaf in nxt["keys"]}),
            ),
            "revise",
        )
        self.assertIsNone(
            self._row("exported_at")[0],
            "rewriting translations must invalidate the export receipt",
        )
        self._drift_en_tagline("newhash1")
        proc = self.run_cli(
            "tasks", "create", "de", "--missing-only", "--apply"
        )
        self.assertEqual(
            proc.returncode, 3, "revised-but-unexported work was not protected"
        )

    def test_dry_run_previews_the_refusal(self) -> None:
        self._complete_the_level()
        self._drift_en_tagline("newhash1")
        proc = self.run_cli("tasks", "create", "de")
        self.assertOk(proc, "preview")
        self.assertIn("WOULD BE REFUSED", proc.stdout)
        self.assertIn("00.json:web.C", proc.stdout)

    def test_reopen_without_apply_is_rejected(self) -> None:
        proc = self.run_cli("tasks", "create", "de", "--reopen")
        self.assertEqual(proc.returncode, 1)
        self.assertIn("--apply", proc.stderr)

    def test_completed_row_without_translations_does_not_wedge_create(
        self,
    ) -> None:
        # A completed row with a NULL payload has nothing to lose, and export
        # never picks it up to stamp a receipt — so gating on it would block
        # create forever. It must upsert freely.
        import sqlite3

        self._complete_the_level()
        conn = sqlite3.connect(self.db_dir / "tasks.db")
        conn.execute(
            "UPDATE translation_tasks SET translations_json = NULL "
            "WHERE locale='de'"
        )
        conn.commit()
        conn.close()

        self._drift_en_tagline("newhash1")
        self.assertOk(
            self.run_cli(
                "tasks", "create", "de", "--missing-only", "--apply"
            ),
            "payload-less completed row must not gate create",
        )

    def test_recreate_after_completion_reopens_the_level(self) -> None:
        # Complete a translation against en hash H1, EXPORT it, let en drift to
        # H2, then re-create. Because the text is safely on disk, the completed
        # row must be REOPENED without ceremony — status back to pending,
        # translations cleared, snapshot advanced to H2 — not left completed
        # with a refreshed key set it can't satisfy (stranded: `tasks next`
        # never re-serves completed rows).
        import sqlite3

        self._complete_the_level()
        self.assertOk(self.run_cli("tasks", "export", "de"), "export")
        self._drift_en_tagline("newhash1")

        # Re-create hits the completed level row via ON CONFLICT.
        self.assertOk(
            self.run_cli("tasks", "create", "de", "--missing-only", "--apply"),
            "re-create",
        )
        conn = sqlite3.connect(self.db_dir / "tasks.db")
        (status, translations, snap, exported_at) = conn.execute(
            "SELECT status, translations_json, source_hashes_json, exported_at "
            "FROM translation_tasks WHERE locale='de'"
        ).fetchone()
        conn.close()
        self.assertEqual(status, "pending", "completed row was not reopened")
        self.assertIsNone(
            translations, "reopened row kept its discarded translations"
        )
        self.assertIsNone(
            exported_at,
            "reopening must drop the export receipt, else the NEXT create "
            "would read it as proof the re-translation is on disk",
        )
        self.assertEqual(
            json.loads(snap).get("tagline"),
            "newhash1",
            "reopened row's snapshot must track the en hash it will be "
            "re-translated against",
        )

        # Nothing is completed anymore: export finds no rows (nonzero exit)
        # and must not advance the watermark past the exported text.
        proc = self.run_cli("tasks", "export", "de")
        self.assertIn("No completed tasks", proc.stdout)
        de = json.loads((self.content / "de" / "00.json").read_text("utf-8"))
        self.assertEqual(
            de["web.C.tagline"]["source_hash"],
            "aaaa1111",
            "export moved the watermark for text it did not write",
        )

    def test_stats_json_stays_flat_for_consumers(self) -> None:
        # export-and-commit.sh does sum(d.values()); coverage must NOT leak a
        # nested value into --json.
        proc = self.run_cli("tasks", "next", "de", "--stats", "--json")
        self.assertOk(proc, "stats json")
        data = json.loads(proc.stdout)
        self.assertTrue(
            all(isinstance(v, int) for v in data.values()),
            f"--stats --json must stay a flat status->int map, got {data}",
        )


class MigrateAddsColumnTest(I18nCliTestCase):
    """`db migrate` must ADD source_hashes_json to a pre-column translation_tasks.

    CREATE TABLE IF NOT EXISTS can't alter an existing table, so migrate must run
    the guarded ALTER.
    """

    def test_migrate_backfills_source_hashes_column(self) -> None:
        import sqlite3

        legacy = self.db_dir / "legacy.db"
        conn = sqlite3.connect(legacy)
        conn.executescript(
            "CREATE TABLE schema_migrations (version TEXT PRIMARY KEY, "
            "name TEXT, applied_at TEXT);\n"
            "CREATE TABLE translation_tasks (id INTEGER PRIMARY KEY, file TEXT, "
            "level_path TEXT, locale TEXT, status TEXT DEFAULT 'pending', "
            "keys_json TEXT, translations_json TEXT, notes TEXT, "
            "created_at TEXT, updated_at TEXT, "
            "UNIQUE(file, level_path, locale));"
        )
        conn.commit()
        conn.close()

        env = {**self.env, "I18N_DB_FILE": str(legacy)}
        self.assertOk(
            self.run_cli("db", "migrate", env=env), "migrate legacy db"
        )
        cols = {
            r[1]
            for r in sqlite3.connect(legacy).execute(
                "PRAGMA table_info(translation_tasks)"
            )
        }
        self.assertIn("source_hashes_json", cols)

    def test_migrate_backfills_exported_at_column(self) -> None:
        import sqlite3

        legacy = self._legacy_db()
        env = {**self.env, "I18N_DB_FILE": str(legacy)}
        self.assertOk(self.run_cli("db", "migrate", env=env), "migrate")
        cols = {
            r[1]
            for r in sqlite3.connect(legacy).execute(
                "PRAGMA table_info(translation_tasks)"
            )
        }
        self.assertIn("exported_at", cols)

    def test_migrate_leaves_existing_rows_unstamped(self) -> None:
        # exported_at must NOT be backfilled. A pre-009 completed row's export
        # state is unknowable, and guessing "exported" would silently disable
        # the gate for the one case it exists to protect.
        import sqlite3

        legacy = self._legacy_db()
        conn = sqlite3.connect(legacy)
        conn.execute(
            "INSERT INTO translation_tasks (file, level_path, locale, status, "
            "keys_json, translations_json) VALUES "
            "('00.json', 'web.C', 'de', 'completed', '{}', '{\"a\": \"b\"}')"
        )
        conn.commit()
        conn.close()

        env = {**self.env, "I18N_DB_FILE": str(legacy)}
        self.assertOk(self.run_cli("db", "migrate", env=env), "migrate")
        (stamp,) = (
            sqlite3.connect(legacy)
            .execute("SELECT exported_at FROM translation_tasks")
            .fetchone()
        )
        self.assertIsNone(stamp)

    def test_create_on_pre009_db_fails_loud(self) -> None:
        # A DB with source_hashes_json but no exported_at would run the create
        # path with the gate OFFLINE — silently restoring the clobber. Refuse.
        import sqlite3

        legacy = self._legacy_db()
        conn = sqlite3.connect(legacy)
        conn.execute(
            "ALTER TABLE translation_tasks ADD COLUMN source_hashes_json TEXT"
        )
        conn.commit()
        conn.close()

        env = {**self.env, "I18N_DB_FILE": str(legacy)}
        proc = self.run_cli("tasks", "create", "eo", "--apply", env=env)
        self.assertNotEqual(proc.returncode, 0)
        out = (proc.stdout + proc.stderr).lower()
        self.assertIn("exported_at", out)
        self.assertIn("migrate", out)

    def _legacy_db(self) -> Path:
        import sqlite3

        legacy = self.db_dir / "legacy.db"
        conn = sqlite3.connect(legacy)
        conn.executescript(
            "CREATE TABLE schema_migrations (version TEXT PRIMARY KEY, "
            "name TEXT, applied_at TEXT);\n"
            "CREATE TABLE translation_tasks (id INTEGER PRIMARY KEY, file TEXT, "
            "level_path TEXT, locale TEXT, status TEXT DEFAULT 'pending', "
            "keys_json TEXT, translations_json TEXT, notes TEXT, "
            "created_at TEXT, updated_at TEXT, "
            "UNIQUE(file, level_path, locale));"
        )
        conn.commit()
        conn.close()
        return legacy

    def test_create_on_precolumn_db_fails_loud(self) -> None:
        # tasks create against an un-migrated pre-column DB must FAIL (non-zero +
        # a 'db migrate' hint), not swallow the per-row "no such column" and
        # exit 0 with an empty queue.
        import sqlite3

        legacy = self.db_dir / "legacy.db"
        conn = sqlite3.connect(legacy)
        conn.executescript(
            "CREATE TABLE schema_migrations (version TEXT PRIMARY KEY, "
            "name TEXT, applied_at TEXT);\n"
            "CREATE TABLE translation_tasks (id INTEGER PRIMARY KEY, file TEXT, "
            "level_path TEXT, locale TEXT, status TEXT DEFAULT 'pending', "
            "keys_json TEXT, translations_json TEXT, notes TEXT, "
            "created_at TEXT, updated_at TEXT, "
            "UNIQUE(file, level_path, locale));"
        )
        conn.commit()
        conn.close()

        env = {**self.env, "I18N_DB_FILE": str(legacy)}
        proc = self.run_cli("tasks", "create", "eo", "--apply", env=env)
        self.assertNotEqual(
            proc.returncode, 0, "create on a pre-column DB must not exit 0"
        )
        self.assertIn("migrate", (proc.stdout + proc.stderr).lower())


class ValidateGlossaryTest(I18nCliTestCase):
    """`validate glossary` flags translations missing a bound rendering."""

    def _write_resolved(self, locale: str, glossary: dict) -> Path:
        resolved_dir = self.tmp / "resolved"
        resolved_dir.mkdir(parents=True, exist_ok=True)
        (resolved_dir / f"{locale}.json").write_text(
            json.dumps({"glossary": glossary}), "utf-8"
        )
        return resolved_dir

    def test_flags_missing_bound_rendering(self) -> None:
        (self.content / "en" / "g.json").write_text(
            '{"web.x.share": {"text": "Share a secret link"}}', "utf-8"
        )
        de = self.content / "de"
        de.mkdir(parents=True)
        # Translation drops the bound rendering for "secret" (Geheimnis).
        (de / "g.json").write_text(
            '{"web.x.share": {"text": "Teile eine Verbindung"}}', "utf-8"
        )
        resolved = self._write_resolved(
            "de",
            {"secret": {"en": "secret", "senses": {"n": {"target": "Geheimnis"}}}},
        )
        env = {**self.env, "I18N_RESOLVED_DIR": str(resolved)}

        proc = self.run_cli("validate", "glossary", "de", env=env)
        self.assertOk(proc, "validate glossary (advisory exit 0)")
        self.assertIn("Geheimnis", proc.stdout)
        self.assertIn("web.x.share", proc.stdout)

        strict = self.run_cli(
            "validate", "glossary", "de", "--strict", env=env
        )
        self.assertEqual(
            strict.returncode, 1, "--strict must gate on a divergence"
        )

    def test_present_rendering_is_not_flagged(self) -> None:
        (self.content / "en" / "g.json").write_text(
            '{"web.x.share": {"text": "Share a secret"}}', "utf-8"
        )
        de = self.content / "de"
        de.mkdir(parents=True)
        (de / "g.json").write_text(
            '{"web.x.share": {"text": "Teile ein Geheimnis"}}', "utf-8"
        )
        resolved = self._write_resolved(
            "de",
            {"secret": {"en": "secret", "senses": {"n": {"target": "Geheimnis"}}}},
        )
        env = {**self.env, "I18N_RESOLVED_DIR": str(resolved)}
        proc = self.run_cli("validate", "glossary", "de", "--strict", env=env)
        self.assertOk(proc, "no divergence -> exit 0 even under --strict")
        self.assertIn("TOTAL: 0", proc.stdout)

    def test_ungoverned_locale_skips_cleanly(self) -> None:
        env = {**self.env, "I18N_RESOLVED_DIR": str(self.tmp / "empty")}
        proc = self.run_cli("validate", "glossary", "de", env=env)
        self.assertOk(proc, "missing resolved -> skip, not error")

    def test_strict_fails_when_nothing_checked(self) -> None:
        # A --strict gate that verified zero locales (no resolved governance)
        # must not read green — it caught nothing.
        env = {**self.env, "I18N_RESOLVED_DIR": str(self.tmp / "empty")}
        proc = self.run_cli("validate", "glossary", "de", "--strict", env=env)
        self.assertEqual(
            proc.returncode,
            1,
            "--strict must fail when no locale could be checked",
        )

    def test_shared_en_term_merges_renderings(self) -> None:
        # Two glossary entries sharing en='secret' must both bind; a translation
        # using EITHER rendering is accepted (no spurious divergence).
        (self.content / "en" / "g.json").write_text(
            '{"web.x.a": {"text": "a secret"}, "web.x.b": {"text": "the secret"}}',
            "utf-8",
        )
        de = self.content / "de"
        de.mkdir(parents=True)
        (de / "g.json").write_text(
            '{"web.x.a": {"text": "ein Geheimnis"}, '
            '"web.x.b": {"text": "das Verborgene"}}',
            "utf-8",
        )
        resolved = self._write_resolved(
            "de",
            {
                "secret_n": {"en": "secret", "senses": {"n": {"target": "Geheimnis"}}},
                "secret_a": {"en": "secret", "senses": {"a": {"target": "Verborgene"}}},
            },
        )
        env = {**self.env, "I18N_RESOLVED_DIR": str(resolved)}
        proc = self.run_cli("validate", "glossary", "de", env=env)
        self.assertOk(proc, "glossary")
        # Both keys satisfy one of the two merged renderings -> zero divergences.
        self.assertIn("TOTAL: 0", proc.stdout)


class ValidateVariablesTest(I18nCliTestCase):
    def test_variables_json_runs(self) -> None:
        proc = self.run_cli("validate", "variables", "--json")
        self.assertOk(proc, "validate variables")
        data = json.loads(proc.stdout)
        self.assertIn("summary", data)

    def test_en_only_authoring_metadata_is_not_compared(self) -> None:
        # `context`/`note` are en-only authoring metadata; `tasks export` never
        # writes them to a locale. Comparing them made any en context that
        # mentions a placeholder an unfixable mismatch in every locale.
        (self.content / "en" / "v.json").write_text(
            '{"web.x.a": {"text": "Connect {provider}", '
            '"context": "{provider} is the provider display name", '
            '"note": "see {provider}", "content_hash": "abc123"}}',
            "utf-8",
        )
        de = self.content / "de"
        de.mkdir(parents=True)
        (de / "v.json").write_text(
            '{"web.x.a": {"text": "{provider} verbinden", '
            '"source_hash": "abc123"}}',
            "utf-8",
        )
        proc = self.run_cli("validate", "variables", "--locale", "de", "--json")
        self.assertOk(
            proc, "a faithful translation must report zero mismatches"
        )
        self.assertEqual(json.loads(proc.stdout)["summary"], {})

    def test_dropped_variable_in_text_is_still_reported(self) -> None:
        # Guard the exemption above from swallowing the real defect it
        # neighbours.
        (self.content / "en" / "v.json").write_text(
            '{"web.x.a": {"text": "Connect {provider}"}}', "utf-8"
        )
        de = self.content / "de"
        de.mkdir(parents=True)
        (de / "v.json").write_text(
            '{"web.x.a": {"text": "Verbinden"}}', "utf-8"
        )
        proc = self.run_cli("validate", "variables", "--locale", "de", "--json")
        self.assertEqual(proc.returncode, 1, proc.stdout)
        data = json.loads(proc.stdout)
        self.assertEqual(data["blocking"], 1)
        self.assertEqual(data["summary"]["de"]["variables"], 1)
        issue = data["details"]["de"]["v.json"][0]
        self.assertEqual(issue["key"], "web.x.a")
        self.assertEqual(issue["category"], "variables")
        self.assertEqual(issue["missing"], ["{provider}"])

    def test_skip_marked_entry_is_not_a_mismatch(self) -> None:
        # A locale that deliberately keeps the English string ("skip") has not
        # dropped the placeholder — it kept it. The text-only view collapses
        # skip / absent / empty into one "not there", which reported this as an
        # [EMPTY] translation missing every variable the source carries.
        (self.content / "en" / "v.json").write_text(
            '{"web.x.a": {"text": "Connect {provider}"}}', "utf-8"
        )
        de = self.content / "de"
        de.mkdir(parents=True)
        (de / "v.json").write_text(
            '{"web.x.a": {"text": "Connect {provider}", "skip": true}}', "utf-8"
        )
        proc = self.run_cli("validate", "variables", "--locale", "de", "--json")
        self.assertOk(proc, "a skip-marked entry is not a variable defect")
        self.assertEqual(json.loads(proc.stdout)["summary"], {})

    def test_untranslated_key_is_reported_but_not_blocking(self) -> None:
        # An en key with placeholders that the locale has not translated yet is
        # coverage, gated by `tasks next`. It is reported (so a reviewer sees
        # it) but must not gate the post-export check, or a byte-perfect export
        # reads dirty forever.
        (self.content / "en" / "v.json").write_text(
            '{"web.x.a": {"text": "Connect {provider}"}}', "utf-8"
        )
        de = self.content / "de"
        de.mkdir(parents=True)
        (de / "v.json").write_text('{"web.x.b": {"text": "Andere"}}', "utf-8")
        proc = self.run_cli("validate", "variables", "--locale", "de", "--json")
        self.assertOk(proc, "untranslated coverage must not gate")
        data = json.loads(proc.stdout)
        self.assertEqual(data["blocking"], 0)
        self.assertEqual(data["summary"]["de"]["untranslated"], 1)
        self.assertEqual(data["summary"]["de"]["variables"], 0)
        issue = data["details"]["de"]["v.json"][0]
        self.assertEqual(issue["category"], "untranslated")

    def test_empty_text_counts_as_untranslated_not_a_mismatch(self) -> None:
        # `text: ""` is the same coverage state as an absent key — the entry
        # exists only because an earlier pass wrote the shell.
        (self.content / "en" / "v.json").write_text(
            '{"web.x.a": {"text": "Connect {provider}"}}', "utf-8"
        )
        de = self.content / "de"
        de.mkdir(parents=True)
        (de / "v.json").write_text('{"web.x.a": {"text": ""}}', "utf-8")
        proc = self.run_cli("validate", "variables", "--locale", "de", "--json")
        self.assertOk(proc, "empty text is coverage, not a placeholder defect")
        self.assertEqual(
            json.loads(proc.stdout)["summary"]["de"]["untranslated"], 1
        )


class ValidatePrEntryModelTest(I18nCliTestCase):
    """``validate pr`` reads entries, not flattened fields.

    The flattener it replaced made ``<key>.source_hash`` look like a key the
    locale had invented, so every translated file produced an "Extra keys not
    in English" structure warning. It was only a warning, so ``passed`` stayed
    true and nobody noticed — the worst state for a gate to be in, and the same
    root cause as #4080.
    """

    def test_metadata_fields_are_not_extra_keys(self) -> None:
        (self.content / "en" / "v.json").write_text(
            '{"web.x.a": {"text": "Connect {provider}", '
            '"context": "{provider} is the provider name", '
            '"content_hash": "abc123"}}',
            "utf-8",
        )
        de = self.content / "de"
        de.mkdir(parents=True)
        (de / "v.json").write_text(
            '{"web.x.a": {"text": "{provider} verbinden", '
            '"source_hash": "abc123"}}',
            "utf-8",
        )
        proc = self.run_cli(
            "validate", "pr", "--files", "de/v.json", "--format", "json"
        )
        self.assertOk(proc, "validate pr")
        issues = json.loads(proc.stdout)["issues"]
        self.assertEqual(
            [i for i in issues if i["category"] == "structure"],
            [],
            "authoring metadata must not read as locale-invented keys",
        )

    def test_unrecognized_entry_field_is_surfaced(self) -> None:
        # The enforcement point for io.METADATA_FIELDS: a field nobody declared
        # must not pass silently, or the next one added becomes translatable in
        # whichever reader is field-blind.
        (self.content / "en" / "v.json").write_text(
            '{"web.x.a": {"text": "Connect"}}', "utf-8"
        )
        de = self.content / "de"
        de.mkdir(parents=True)
        (de / "v.json").write_text(
            '{"web.x.a": {"text": "Verbinden", "reviewed_by": "someone"}}',
            "utf-8",
        )
        proc = self.run_cli(
            "validate", "pr", "--files", "de/v.json", "--format", "json"
        )
        messages = [i["message"] for i in json.loads(proc.stdout)["issues"]]
        self.assertTrue(
            any("reviewed_by" in m for m in messages),
            f"expected an unrecognized-field warning, got {messages}",
        )


class ValidatePrGitDiffTest(I18nCliTestCase):
    """gap #1: default (non ``--files``) git-diff discovery + validation."""

    def _git(self, *args: str, cwd: Path) -> subprocess.CompletedProcess:
        proc = subprocess.run(
            ["git", *args],
            cwd=str(cwd),
            capture_output=True,
            text=True,
            # Insulate from the developer's global config / pre-commit hooks.
            env={**os.environ, "GIT_CONFIG_GLOBAL": os.devnull},
        )
        self.assertEqual(
            proc.returncode, 0, f"git {' '.join(args)} failed: {proc.stderr}"
        )
        return proc

    def test_pr_validates_git_changed_files(self) -> None:
        repo = self.tmp / "repo"
        cdir = repo / "locales" / "content"
        (cdir / "eo").mkdir(parents=True)
        (cdir / "en").mkdir(parents=True)
        (cdir / "en" / "auth.json").write_text(
            '{"web.A.x": {"text": "Hello {name}"}}', "utf-8"
        )
        (cdir / "eo" / "auth.json").write_text(
            '{"web.A.x": {"text": "Saluton {name}"}}', "utf-8"
        )

        self._git("init", "-q", cwd=repo)
        self._git("config", "core.hooksPath", os.devnull, cwd=repo)
        self._git("config", "user.email", "t@example.com", cwd=repo)
        self._git("config", "user.name", "t", cwd=repo)
        self._git("add", "-A", cwd=repo)
        self._git("commit", "-qm", "base", cwd=repo)
        base = self._git("rev-parse", "HEAD", cwd=repo).stdout.strip()
        # Fake the remote-tracking ref get_changed_locale_files diffs against
        # (origin/<base>...HEAD), so no real remote is needed.
        self._git("update-ref", "refs/remotes/origin/develop", base, cwd=repo)

        (cdir / "eo" / "auth.json").write_text(
            '{"web.A.x": {"text": "Saluton denove {name}"}}', "utf-8"
        )
        (cdir / "en" / "auth.json").write_text(
            '{"web.A.x": {"text": "Hello again {name}"}}', "utf-8"
        )
        self._git("add", "-A", cwd=repo)
        self._git("commit", "-qm", "change", cwd=repo)

        env = {**self.env, "I18N_CONTENT_DIR": str(cdir)}
        proc = self.run_cli(
            "validate",
            "pr",
            "--base",
            "develop",
            "--format",
            "json",
            cwd=repo,
            env=env,
        )
        self.assertOk(proc, "validate pr")
        summary = json.loads(proc.stdout)["summary"]
        # git discovery routed exactly the changed eo file; en (source) filtered.
        self.assertEqual(summary["files_checked"], 1)
        self.assertEqual(summary["locales"], ["eo"])


class TasksUpdateStrictTest(I18nCliTestCase):
    """`tasks update --validate` stays advisory; `--strict` turns it into a gate.

    The advisory contract is documented in AGENT_TRANSLATION_PROTOCOL.md and
    existing callers depend on it, so the no-``--strict`` path is pinned here
    as a regression guard, not just as a foil for the gate.
    """

    def setUp(self) -> None:
        super().setUp()
        # Controlled two-leaf level so one task owns exactly {submit, cancel}.
        en = self.content / "en"
        for f in en.glob("*.json"):
            f.unlink()
        (en / "00.json").write_text(
            json.dumps(
                {
                    "web.U.submit": {
                        "text": "Submit",
                        "content_hash": "aaaa1111",
                    },
                    "web.U.cancel": {
                        "text": "Cancel",
                        "content_hash": "bbbb2222",
                    },
                }
            ),
            "utf-8",
        )
        self.assertOk(self.run_cli("db", "init"), "db init")
        self.assertOk(self.run_cli("tasks", "create", "de", "--apply"), "create")
        self.task_id = self._only_task_id()

    def _only_task_id(self) -> int:
        import sqlite3

        conn = sqlite3.connect(self.db_dir / "tasks.db")
        rows = conn.execute(
            "SELECT id FROM translation_tasks WHERE locale='de'"
        ).fetchall()
        conn.close()
        self.assertEqual(len(rows), 1, f"expected one de task, got {rows}")
        return rows[0][0]

    def _stored(self) -> dict | None:
        import sqlite3

        conn = sqlite3.connect(self.db_dir / "tasks.db")
        (raw,) = conn.execute(
            "SELECT translations_json FROM translation_tasks WHERE id=?",
            (self.task_id,),
        ).fetchone()
        conn.close()
        return json.loads(raw) if raw else None

    def _seed_clean(self) -> dict:
        """A known-good stored payload, so a refused write is observable."""
        good = {"submit": "Senden", "cancel": "Abbrechen"}
        self.assertOk(
            self.run_cli(
                "tasks", "update", str(self.task_id), json.dumps(good)
            ),
            "seed",
        )
        self.assertEqual(self._stored(), good)
        return good

    # --- advisory (no --strict) --------------------------------------------

    def test_validate_without_strict_warns_saves_and_exits_zero(self) -> None:
        # THE regression guard: documented advisory behaviour. A key-set
        # mismatch under plain --validate must warn on stderr and STILL write.
        proc = self.run_cli(
            "tasks",
            "update",
            str(self.task_id),
            json.dumps({"submit": "Senden"}),
            "--validate",
        )
        self.assertOk(proc, "--validate advisory")
        self.assertIn("Missing translations for: cancel", proc.stderr)
        self.assertEqual(
            self._stored(),
            {"submit": "Senden"},
            "--validate without --strict must still save (advisory contract)",
        )

    def test_validate_without_strict_warns_on_extra_keys_and_saves(self) -> None:
        payload = {"submit": "Senden", "cancel": "Abbrechen", "bogus": "X"}
        proc = self.run_cli(
            "tasks",
            "update",
            str(self.task_id),
            json.dumps(payload),
            "--validate",
        )
        self.assertOk(proc, "--validate advisory (extra)")
        self.assertIn("Extra keys not in source: bogus", proc.stderr)
        self.assertEqual(self._stored(), payload)

    # --- gate (--strict) ----------------------------------------------------

    def test_strict_refuses_write_on_missing_keys(self) -> None:
        good = self._seed_clean()
        proc = self.run_cli(
            "tasks",
            "update",
            str(self.task_id),
            json.dumps({"submit": "POISON"}),
            "--validate",
            "--strict",
        )
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn("Missing translations for: cancel", proc.stderr)
        self.assertEqual(
            self._stored(), good, "--strict wrote despite refusing"
        )

    def test_strict_refuses_write_on_extra_keys(self) -> None:
        good = self._seed_clean()
        proc = self.run_cli(
            "tasks",
            "update",
            str(self.task_id),
            json.dumps({"submit": "A", "cancel": "B", "bogus": "C"}),
            "--validate",
            "--strict",
        )
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn("Extra keys not in source: bogus", proc.stderr)
        self.assertEqual(self._stored(), good)

    def test_strict_implies_validate(self) -> None:
        # --strict alone (no --validate) must still validate and gate.
        good = self._seed_clean()
        proc = self.run_cli(
            "tasks",
            "update",
            str(self.task_id),
            json.dumps({"submit": "POISON"}),
            "--strict",
        )
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn("Missing translations for: cancel", proc.stderr)
        self.assertEqual(self._stored(), good)

    def test_strict_saves_a_clean_payload(self) -> None:
        payload = {"submit": "Senden", "cancel": "Abbrechen"}
        proc = self.run_cli(
            "tasks",
            "update",
            str(self.task_id),
            json.dumps(payload),
            "--strict",
        )
        self.assertOk(proc, "--strict clean payload")
        self.assertEqual(self._stored(), payload)

    def test_strict_without_translations_does_not_gate(self) -> None:
        # A status-only update carries no key set to compare; --strict must not
        # invent a mismatch out of it.
        proc = self.run_cli(
            "tasks",
            "update",
            str(self.task_id),
            "--status",
            "in_progress",
            "--strict",
        )
        self.assertOk(proc, "--strict status-only update")


class TasksAuditTest(I18nCliTestCase):
    """`tasks audit <locale>` — the pre-export gate over completed DB rows.

    Rows are inserted directly: the audit reads ``translation_tasks`` and
    nothing else, so hand-built rows give exact control over each check
    (and let a completed-but-empty row exist at all, which the CLI write path
    cannot produce).
    """

    def setUp(self) -> None:
        super().setUp()
        self.assertOk(self.run_cli("db", "init"), "db init")
        self._seq = 0

    def _insert(
        self,
        keys: dict,
        translations: dict | None,
        locale: str = "de",
        status: str = "completed",
    ) -> int:
        import sqlite3

        self._seq += 1
        conn = sqlite3.connect(self.db_dir / "tasks.db")
        cur = conn.execute(
            "INSERT INTO translation_tasks "
            "(file, level_path, locale, status, keys_json, translations_json) "
            "VALUES (?, ?, ?, ?, ?, ?)",
            (
                "00.json",
                f"web.A{self._seq}",
                locale,
                status,
                json.dumps(keys),
                None if translations is None else json.dumps(translations),
            ),
        )
        task_id = cur.lastrowid
        conn.commit()
        conn.close()
        return task_id

    def _audit(self, *args: str, locale: str = "de"):
        return self.run_cli("tasks", "audit", locale, *args)

    def _findings(self, locale: str = "de") -> list[dict]:
        proc = self._audit("--json", locale=locale)
        self.assertOk(proc, "audit --json")
        return json.loads(proc.stdout)["findings"]

    def _checks(self, locale: str = "de") -> list[str]:
        return [f["check"] for f in self._findings(locale)]

    # --- clean --------------------------------------------------------------

    def test_clean_locale_has_no_findings_under_either_mode(self) -> None:
        self._insert(
            {"hello": "Hello {name}", "bye": "Goodbye"},
            {"hello": "Hallo {name}", "bye": "Tschüss"},
        )
        proc = self._audit()
        self.assertOk(proc, "audit advisory")
        self.assertIn(
            "TOTAL: 0 finding(s) (0 error, 0 advisory) across 1 completed row(s)",
            proc.stdout,
        )
        self.assertOk(self._audit("--strict"), "audit --strict on a clean locale")

    def test_zero_completed_rows_fails_strict(self) -> None:
        # Same rule as `validate glossary --strict`: a gate that verified
        # nothing must not read green. Without this, a content/<locale>/ that
        # has never been through `tasks create` reports pending 0, audits
        # "clean", and previews as ready-to-export.
        self._insert({"hello": "Hello"}, None, status="pending")
        proc = self._audit("--strict")
        self.assertEqual(
            proc.returncode, 1, "nothing verified must not pass the gate"
        )
        self.assertIn("across 0 completed row(s)", proc.stdout)
        self.assertIn("Nothing was verified", proc.stdout)
        self.assertOk(self._audit(), "advisory mode still exits 0")

    def test_stranded_in_progress_row_is_an_error_finding(self) -> None:
        # `tasks next --stats` counts in_progress separately from pending, so a
        # stranded claim reads as drained; the per-key checks only see completed
        # rows, so it reads as clean too. Without this check the locale exports
        # silently truncated at exit 0.
        self._insert({"done": "Done"}, {"done": "Fertig"})
        stranded = self._insert(
            {"c": "Cee", "d": "Dee"}, None, status="in_progress"
        )
        findings = self._findings()
        self.assertEqual([f["check"] for f in findings], ["status"])
        self.assertEqual(findings[0]["task_id"], stranded)
        self.assertEqual(findings[0]["severity"], "error")
        self.assertIn("2 key(s) will not be exported", findings[0]["detail"])
        self.assertEqual(
            self._audit("--strict").returncode,
            1,
            "a stranded row must block the export",
        )

    # --- key_set ------------------------------------------------------------

    def test_key_set_flags_missing_and_extra_keys(self) -> None:
        self._insert(
            {"submit": "Submit", "cancel": "Cancel"},
            {"submit": "Senden", "bogus": "X"},
        )
        findings = self._findings()
        self.assertEqual([f["check"] for f in findings], ["key_set", "key_set"])
        by_leaf = {f["leaf"]: f for f in findings}
        self.assertIn("missing", by_leaf["cancel"]["detail"])
        self.assertIn("extra", by_leaf["bogus"]["detail"])
        # The dotted key an operator can grep for, not just the leaf.
        self.assertEqual(by_leaf["cancel"]["key"], "web.A1.cancel")

    def test_completed_row_with_no_translations_is_a_finding(self) -> None:
        # The export query hides these behind `translations_json IS NOT NULL`;
        # the audit is the only place a drained-but-empty row surfaces.
        self._insert({"submit": "Submit"}, None)
        findings = self._findings()
        self.assertEqual([f["check"] for f in findings], ["key_set"])
        self.assertIn("no translations", findings[0]["detail"])

    def test_blank_translation_is_a_finding(self) -> None:
        # export_locale skips any value failing `.strip()`, so a whitespace
        # "translation" passes a naive key-set diff and then silently never
        # reaches content/<locale>. Both sides must agree on what "translated"
        # means, or the audit reports green for a key that stays English.
        self._insert(
            {"submit": "Submit", "cancel": "Cancel", "sep": "  "},
            {"submit": "   ", "cancel": "Abbrechen", "sep": "  "},
        )
        findings = self._findings()
        self.assertEqual(
            [(f["check"], f["leaf"]) for f in findings],
            [("key_set", "submit")],
            "only the blank translation of a non-blank source is a finding",
        )
        self.assertIn("blank", findings[0]["detail"])
        self.assertEqual(
            self._audit("--strict").returncode, 1, "a blank must gate"
        )

    # --- tokens -------------------------------------------------------------

    def test_tokens_flags_dropped_added_and_count_changes(self) -> None:
        self._insert(
            {
                # dropped {var}
                "vue_drop": "Hello {name}",
                # renamed -> one dropped + one added, across %{var}
                "erb_rename": "Hi %{name}",
                # added printf token
                "printf_add": "Total",
                # dropped markup tag pair
                "tag_drop": "<b>Bold</b> text",
                # count change: two {n} in source, one in the translation
                "count_drop": "{n} of {n}",
            },
            {
                "vue_drop": "Hallo",
                "erb_rename": "Hallo %{nombre}",
                "printf_add": "Gesamt %s",
                "tag_drop": "Fetter Text",
                "count_drop": "{n} insgesamt",
            },
        )
        findings = self._findings()
        self.assertEqual(
            sorted({f["check"] for f in findings}),
            ["tokens"],
            f"expected only token findings, got {findings}",
        )
        detail = {f["leaf"]: f["detail"] for f in findings}
        self.assertEqual(sorted(detail), sorted(
            ["vue_drop", "erb_rename", "printf_add", "tag_drop", "count_drop"]
        ))
        self.assertIn("missing {name}", detail["vue_drop"])
        self.assertIn("missing %{name}", detail["erb_rename"])
        self.assertIn("extra %{nombre}", detail["erb_rename"])
        self.assertIn("extra %s", detail["printf_add"])
        # Tokens are listed sorted, so the closing tag leads: "</b>, <b>".
        self.assertIn("missing </b>, <b>", detail["tag_drop"])
        # Multiset, not set: {n} survives, but only once.
        self.assertIn("missing {n}", detail["count_drop"])

    def test_tokens_tolerates_reordering_and_tag_attributes(self) -> None:
        self._insert(
            {
                "reorder": "{a} then {b}",
                "attrs": 'Read <a href="/en/docs">the docs</a>',
                "mustache": "{{count}} items",
            },
            {
                "reorder": "{b} dann {a}",
                "attrs": 'Lies <a href="/de/docs">die Doku</a>',
                "mustache": "{{count}} Artikel",
            },
        )
        self.assertEqual(self._findings(), [])

    def test_tokens_tolerates_a_different_plural_form_count(self) -> None:
        # The number of Vue-i18n plural forms is a property of the TARGET
        # language: en 2, ja 1, ru 3. Counting tokens over the whole string
        # makes every correct ja translation look like a dropped {count} and
        # every correct ru one like an extra — which, wired into export-all.sh
        # as a hard gate, permanently blocks both locales.
        source = {
            "fewer": "{count} team | {count} teams",
            "more": "{count} team | {count} teams",
            # en singular, translation went plural (a real case in ru).
            "grew": "Enabled with {count} recipient(s)",
        }
        self._insert(
            source,
            {
                "fewer": "{count}チーム",
                "more": "{count} команда | {count} команды | {count} команд",
                "grew": "С {count} получателем | С {count} получателями",
            },
            locale="ru",
        )
        self.assertEqual(self._findings(locale="ru"), [])
        self.assertOk(
            self._audit("--strict", locale="ru"),
            "plural-form counts must not gate an export",
        )

    def test_tokens_still_catches_a_drop_inside_one_plural_form(self) -> None:
        self._insert(
            {"n": "{count} team | {count} teams"},
            {"n": "{count} Team | Teams"},
        )
        findings = self._findings()
        self.assertEqual([f["check"] for f in findings], ["tokens"])
        self.assertIn("form 2: missing {count}", findings[0]["detail"])

    # --- en_leak ------------------------------------------------------------

    def test_en_leak_flags_an_untranslated_string(self) -> None:
        self._insert(
            {"warn": "Delete this secret forever"},
            {"warn": "Delete this secret forever"},
        )
        findings = self._findings()
        self.assertEqual([f["check"] for f in findings], ["en_leak"])
        self.assertEqual(findings[0]["leaf"], "warn")

    def test_en_leak_is_advisory_and_never_gates(self) -> None:
        # An identical string is the CORRECT translation for a large class of
        # short UI labels — measured against the shipped tree this check fires
        # on 132 correct de strings. As a gate the only way to export de would
        # be to enter a wrong translation, so it reports and stays out of the
        # exit code.
        self._insert(
            {"status": "Status", "ttl": "TTL", "vendor": "Amazon SES"},
            {"status": "Status", "ttl": "TTL", "vendor": "Amazon SES"},
        )
        findings = self._findings()
        self.assertEqual({f["check"] for f in findings}, {"en_leak"})
        self.assertEqual({f["severity"] for f in findings}, {"advisory"})
        proc = self._audit("--strict")
        self.assertOk(proc, "en_leak alone must not block an export")
        self.assertIn("(0 error, 3 advisory)", proc.stdout)

    def test_en_leak_does_not_fire_on_brands_empty_or_letterless(self) -> None:
        # These identical strings are the CORRECT answer. A noisy audit gets
        # ignored, so the false-positive guards matter more than the catch.
        keys = {
            "brand": "Onetime Secret",
            "brand_plan": "Identity Plus",
            "brand_tier": "Starlight",
            "brand_wrapped": "  Onetime Secret  ",
            "empty": "",
            "blank": "   ",
            "numeric": "1,024",
            "punct": "— · —",
            "placeholder": "{count}",
            "printf_only": "%s",
            "tag_only": "<b></b>",
            "brand_token": "{app} Starlight",
        }
        self._insert(keys, dict(keys))
        self.assertEqual(
            self._findings(),
            [],
            "en_leak fired on a string that is legitimately identical",
        )

    def test_en_leak_still_fires_on_prose_around_a_brand(self) -> None:
        self._insert(
            {"hero": "Welcome to Onetime Secret"},
            {"hero": "Welcome to Onetime Secret"},
        )
        self.assertEqual(self._checks(), ["en_leak"])

    def test_skipped_rows_are_outside_the_audit_set(self) -> None:
        # status='skipped' is the row-level "skip" marker (key-level skip never
        # reaches keys_json at all — io.walk_keys drops it).
        self._insert(
            {"warn": "Delete this secret forever"},
            {"warn": "Delete this secret forever"},
            status="skipped",
        )
        self._insert({"ok": "OK"}, {"ok": "Gut"})
        proc = self._audit("--strict")
        self.assertOk(proc, "skipped rows must not gate an export")
        self.assertIn("across 1 completed row(s)", proc.stdout)

    def test_en_leak_is_silent_for_an_english_target_locale(self) -> None:
        self._insert(
            {"warn": "Delete this secret forever"},
            {"warn": "Delete this secret forever"},
            locale="en_GB",
        )
        proc = self._audit("--strict", locale="en_GB")
        self.assertOk(proc, "identical IS the translation for en_GB")
        self.assertIn("across 1 completed row(s)", proc.stdout)

    # --- exit convention + output parity ------------------------------------

    def test_exit_convention_matches_validate_glossary(self) -> None:
        self._insert({"submit": "Submit"}, {"nope": "X"})
        self.assertOk(self._audit(), "default is advisory, exit 0")
        self.assertEqual(
            self._audit("--strict").returncode,
            1,
            "--strict must gate on a finding",
        )
        self.assertEqual(
            self._audit("--json", "--strict").returncode,
            1,
            "--json must not swallow the gate",
        )

    def test_json_carries_the_same_findings_as_the_human_output(self) -> None:
        self._insert(
            {"a": "Hello {name}", "b": "Cancel", "c": "Delete forever"},
            {"a": "Hallo", "b": "Abbrechen", "c": "Delete forever", "d": "X"},
        )
        human = self._audit()
        self.assertOk(human, "audit human")
        proc = self._audit("--json")
        self.assertOk(proc, "audit --json")
        data = json.loads(proc.stdout)

        self.assertEqual(data["locale"], "de")
        self.assertEqual(data["rows_checked"], 1)
        self.assertEqual(data["findings_total"], len(data["findings"]))
        self.assertEqual(
            data["counts_by_check"],
            {"status": 0, "key_set": 1, "tokens": 1, "en_leak": 1},
            f"expected one finding per check, got {data['findings']}",
        )
        self.assertEqual(
            data["findings_total"],
            3,
            "human/JSON parity check assumes 3 findings",
        )
        self.assertEqual(data["errors_total"], 2)
        self.assertEqual(data["advisories_total"], 1)
        # Every JSON finding must be locatable in the human rendering.
        for finding in data["findings"]:
            self.assertIn(f"[{finding['check']}]", human.stdout)
            self.assertIn(f" {finding['key']}: ", human.stdout)
        self.assertIn("TOTAL: 3 finding(s) (2 error, 1 advisory)", human.stdout)

    def test_missing_db_errors_without_a_traceback(self) -> None:
        env = {**self.env, "I18N_DB_FILE": str(self.tmp / "absent.db")}
        proc = self.run_cli("tasks", "audit", "de", env=env)
        self.assertEqual(proc.returncode, 1)
        self.assertIn("Database not found", proc.stderr)
        self.assertNotIn("Traceback", proc.stderr)


if __name__ == "__main__":
    unittest.main()
