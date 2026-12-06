# tools/locale/tests/test_entry_points.py

"""The ways into the locale CLI, and the subcommands that hand off.

``bin/locale`` (ADR-042) and the ``locales/scripts/i18n`` compatibility
wrapper must reach the same CLI. The wrapper must keep working on a bare
python3 with nothing installed, because the image build and the test lanes
call it there. The ``batch`` and ``governance`` subcommands must pass their
arguments to the program they start unchanged, options and ``--help``
included.

    uv run --locked --project tools/locale python -m unittest discover -s tools/locale/tests
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
BIN = ROOT / "bin" / "locale"
WRAPPER = ROOT / "locales" / "scripts" / "i18n"
CLI = [sys.executable, "-m", "ots_locale"]


def _run(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=120, **kw)


class EntryPointTest(unittest.TestCase):
    def test_wrapper_runs_without_the_package_installed(self) -> None:
        # -S skips site-packages, so the editable install this suite runs in
        # cannot be what makes ots_locale importable: the wrapper must.
        proc = _run([sys.executable, "-S", str(WRAPPER), "--help"])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(proc.stdout, _run([*CLI, "--help"]).stdout)

    def test_wrapper_keeps_exit_codes(self) -> None:
        proc = _run([sys.executable, "-S", str(WRAPPER), "nosuch"])
        self.assertEqual(proc.returncode, 2)
        self.assertIn("invalid choice", proc.stderr)

    @unittest.skipUnless(shutil.which("uv"), "bin/locale starts through uv")
    def test_bin_locale_reaches_the_same_cli(self) -> None:
        proc = _run([str(BIN), "--help"])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(proc.stdout, _run([*CLI, "--help"]).stdout)

    def test_bin_locale_without_uv_says_so(self) -> None:
        # A PATH with only what the shim needs before it looks for uv.
        with tempfile.TemporaryDirectory() as tmp:
            for tool in ("bash", "dirname", "cat"):
                os.symlink(shutil.which(tool), Path(tmp) / tool)
            proc = _run(
                [str(Path(tmp) / "bash"), str(BIN), "--help"],
                env={"PATH": tmp, "HOME": tmp},
            )
        self.assertEqual(proc.returncode, 127, proc.stderr)
        self.assertIn("uv", proc.stderr)


class PassthroughTest(unittest.TestCase):
    def test_options_reach_the_script(self) -> None:
        # export-all rejects options it does not know; that message proves the
        # flag arrived at the script rather than at argparse.
        proc = _run([*CLI, "batch", "export-all", "--no-such-flag"])
        self.assertEqual(proc.returncode, 1)
        self.assertIn("unknown option: --no-such-flag", proc.stderr)

    def test_help_is_the_scripts_own(self) -> None:
        proc = _run([*CLI, "batch", "create-all", "--help"])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("--dry-run", proc.stdout)
        self.assertNotIn("usage:", proc.stdout)

    def test_script_output_and_status_pass_through(self) -> None:
        proc = _run([*CLI, "batch", "review-locale-branches", "families"])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertRegex(proc.stdout, r"(?m)^germanic: ")
        proc = _run([*CLI, "batch", "review-locale-branches"])
        self.assertEqual(proc.returncode, 1)

    def test_python_tools_keep_their_exit_codes(self) -> None:
        proc = _run([*CLI, "governance", "register-coverage", "--resolved", "/no/such.json"])
        self.assertEqual(proc.returncode, 2)
        self.assertIn("resolved model not found", proc.stderr)
        proc = _run([*CLI, "content", "interpolate-product-name", "--help"])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("--report-only", proc.stdout)

    def test_every_script_is_a_subcommand(self) -> None:
        # A script added to sh/ without a subcommand would be unreachable
        # through bin/locale, which is the only supported way in.
        sh_dir = ROOT / "tools" / "locale" / "src" / "ots_locale" / "sh"
        from ots_locale.commands import batch

        wired = {f"{name}.sh" for name, _ in batch.SCRIPTS} | {"derive-governance.sh"}
        self.assertEqual(wired, {p.name for p in sh_dir.glob("*.sh")})


if __name__ == "__main__":
    unittest.main()
