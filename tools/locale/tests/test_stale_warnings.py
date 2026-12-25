# tools/locale/tests/test_stale_warnings.py

"""Four texts that must be current in every language, or absent.

A text whose English source changed after it was translated is stale. The app
still shows it, and the next translation run replaces it. For most texts that
is harmless. These four tell the reader what to do at a step that cannot be
repeated or undone, and an older version of them says the wrong thing: the
admin prompts asked for the domain's public ID where the dialog accepts only
the domain name, and the SSO message said to try again with a request that is
already spent. A missing text is better there, because the app then shows the
English one.

Unlike the rest of this suite, this reads the repository's own content
(``locales/content``). It is here because the i18n-validate job runs these
tests for a change that only edits locale content; the Vitest job does not run
for one.

    uv run --locked --project tools/locale python -m unittest discover -s tools/locale/tests
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

from ots_locale.io import Entry, classify_entry, read_entries

# tools/locale/tests/ -> repo root is three parents up.
CONTENT = Path(__file__).resolve().parents[3] / "locales" / "content"

KEYS = {
    "admin-domains.json": (
        "web.admin.domains.actions.repair.confirmDescription",
        "web.admin.domains.actions.transfer.confirmDescription",
        "web.admin.domains.actions.remove.confirmDescription",
    ),
    "session-auth-extended.json": ("web.link_sso.errors.invalid_password",),
}


def _entries(locale: str, file_name: str) -> dict[str, Entry]:
    path = CONTENT / locale / file_name
    if not path.is_file():
        return {}
    return read_entries(json.loads(path.read_text(encoding="utf-8")))


class StaleWarnings(unittest.TestCase):
    def test_no_language_has_an_outdated_text(self) -> None:
        locales = sorted(
            d.name for d in CONTENT.iterdir() if d.is_dir() and d.name != "en"
        )
        self.assertIn("de", locales)

        for file_name, keys in KEYS.items():
            source = _entries("en", file_name)
            for key in keys:
                self.assertIn(key, source, f"{file_name}: renamed or moved?")
                en_hash = source[key].content_hash
                self.assertTrue(en_hash, f"{key}: no content_hash in English")

                stale = [
                    locale
                    for locale in locales
                    if classify_entry(_entries(locale, file_name).get(key), en_hash)
                    == "stale"
                ]
                with self.subTest(key=key):
                    self.assertEqual(
                        stale,
                        [],
                        f"{key} has a translation of an older English text. "
                        "Translate it again, or remove it from these languages "
                        "with `bin/locale content remove-key` so that they "
                        "show the English text.",
                    )


if __name__ == "__main__":
    unittest.main()
