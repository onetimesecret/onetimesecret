# tools/locale/src/ots_locale/commands/passthrough.py

"""Subcommands whose arguments belong to the program they start.

The workflow scripts that used to sit next to the CLI in ``locales/scripts/``
each parse their own arguments, print their own ``--help`` and choose their
own exit codes. They are now package files: the shell scripts under ``sh/``,
the two Python tools as modules. This module registers them as subcommands
without declaring a single flag of theirs a second time: everything after the
subcommand name is handed over unchanged, ``--help`` included.

The trick is ``prefix_chars="\\0"`` on the subcommand's parser: it recognises
no option strings at all, so ``--execute`` or ``-h`` land in ``argv`` instead
of being rejected as unknown. ``argparse.REMAINDER`` cannot do this; it gives
up when the first remaining argument looks like an option.
"""

from __future__ import annotations

import os
from pathlib import Path
from typing import Callable, Sequence

SH_DIR: Path = Path(__file__).resolve().parents[1] / "sh"


def add(gsub, name: str, help: str, run: Callable[[list[str]], int]) -> None:
    """Register ``name`` under ``gsub``; ``run(argv)`` returns the exit code."""
    p = gsub.add_parser(name, help=help, add_help=False, prefix_chars="\0")
    p.add_argument("argv", nargs="*")
    p.set_defaults(func=lambda args: run(list(args.argv)))


def script(name: str) -> Callable[[Sequence[str]], int]:
    """A runner that replaces this process with ``bash sh/<name>``.

    exec, not a child process: the script gets the terminal, the signals and
    the exit status exactly as when it was run by path. The working directory
    is left alone, so each script finds the repository as it always has: some
    from their own location, some from the working directory (README).
    """
    path = SH_DIR / name

    def run(argv: Sequence[str]) -> int:
        os.execvp("bash", ["bash", str(path), *argv])
        return 127  # not reached: execvp raises instead of returning

    return run
