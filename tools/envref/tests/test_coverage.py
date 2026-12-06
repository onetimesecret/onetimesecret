"""`bin/envref coverage`: every env var the code reads is in .env.reference.

The check moved here from scripts/check-env-reference.sh (ADR-042 gives this
package the reference and the check that it matches the code). It had no
tests in scripts/. These run the bundled script against a scratch checkout,
so a verdict depends only on the fixture: a variable the fixture's code reads
and the reference does not document fails, and the ignore file is read from
this package's place in the tree.
"""

import subprocess
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from envref.paths import sh_script

IGNORE = "tools/envref/env-reference-ignore.txt"

FIXTURE = {
    ".env.reference": "#DOCUMENTED_VAR=\nEXAMPLE_VAR=1\n",
    ".env.example": "EXAMPLE_VAR=1\n",
    "README.md": "```\ndocker run -e DOCUMENTED_VAR=x onetimesecret\n```\n",
    "lib/reader.rb": "a = ENV['DOCUMENTED_VAR']\nb = ENV.fetch(\"IGNORED_VAR\", nil)\n",
    # The check greps all four; a missing one is an error, as in the repo.
    "apps/app.rb": "",
    "etc/defaults/config.yaml": "",
    "config.ru": "",
    IGNORE: "# a reason\nIGNORED_VAR\n",
}


def build(root: Path, extra: dict[str, str] | None = None) -> None:
    for relpath, text in {**FIXTURE, **(extra or {})}.items():
        path = root / relpath
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)


def run_check(root: Path) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["bash", str(sh_script("check-env-reference.sh"))],
        cwd=root,
        env={"PATH": "/usr/bin:/bin:/usr/local/bin", "ENVREF_REPO_ROOT": str(root)},
        capture_output=True,
        text=True,
    )


class CoverageTest(unittest.TestCase):
    def test_documented_and_ignored_variables_pass(self):
        with TemporaryDirectory() as tmp:
            build(Path(tmp))
            proc = run_check(Path(tmp))
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("PASS: every consumed env var is documented", proc.stdout)
        self.assertIn("(3 consumed, 2 documented, 1 ignored)", proc.stdout)

    def test_an_undocumented_variable_fails_and_is_named(self):
        with TemporaryDirectory() as tmp:
            build(Path(tmp), {"apps/new.rb": "ENV['NEW_UNDOCUMENTED_VAR']\n"})
            proc = run_check(Path(tmp))
        self.assertEqual(proc.returncode, 1)
        self.assertIn("  NEW_UNDOCUMENTED_VAR", proc.stderr)
        self.assertIn(f"nor listed in {IGNORE}", proc.stderr)

    def test_an_ignored_variable_that_is_now_documented_is_a_note(self):
        with TemporaryDirectory() as tmp:
            build(Path(tmp), {IGNORE: "IGNORED_VAR\nDOCUMENTED_VAR\n"})
            proc = run_check(Path(tmp))
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn(f"AND still in {IGNORE}", proc.stdout)
        self.assertIn("  DOCUMENTED_VAR", proc.stdout)

    def test_a_missing_ignore_file_fails(self):
        with TemporaryDirectory() as tmp:
            build(Path(tmp))
            (Path(tmp) / IGNORE).unlink()
            proc = run_check(Path(tmp))
        self.assertEqual(proc.returncode, 1)
        self.assertIn(f"FAIL: {IGNORE} not found", proc.stderr)


if __name__ == "__main__":
    unittest.main()
