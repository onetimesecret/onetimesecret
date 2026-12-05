# tools/locale/src/ots_locale/commands/batch.py

"""``batch`` command group: the multi-locale workflow scripts.

Each subcommand runs one script from ``sh/`` with its arguments unchanged
(see :mod:`ots_locale.commands.passthrough`). ``locales/BATCH_OPERATIONS.md``
describes the workflow they make up:

    create-all              enqueue tasks for every locale
    export-all              export each drained, audit-clean locale
    export-and-commit       export and commit locale by locale
    branch-per-locale       one i18n/update-<locale> branch per locale
    pr-per-locale           one reviewed pull request per such branch
    review-locale-branches  the deterministic stages of the branch review
"""

from __future__ import annotations

from . import passthrough

SCRIPTS = (
    ("create-all", "Enqueue translation tasks for every locale"),
    ("export-all", "Export every drained, audit-clean locale (dry run by default)"),
    ("export-and-commit", "Export completed locales and commit each one"),
    ("branch-per-locale", "Split locale content changes into one branch per locale"),
    ("pr-per-locale", "Open one reviewed pull request per i18n/update-<locale> branch"),
    ("review-locale-branches", "Deterministic stages of the locale-branch review"),
)


def register(subparsers) -> None:
    g = subparsers.add_parser(
        "batch",
        help="Multi-locale workflow scripts (each takes its own --help)",
        description="Multi-locale workflow scripts. Arguments after the "
        "subcommand go to the script unchanged; each has its own --help.",
    )
    gsub = g.add_subparsers(dest="cmd", required=True)
    for name, help_text in SCRIPTS:
        passthrough.add(gsub, name, help_text, passthrough.script(f"{name}.sh"))
