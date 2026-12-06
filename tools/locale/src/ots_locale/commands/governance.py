# tools/locale/src/ots_locale/commands/governance.py

"""``governance`` command group: the translation-rules side of the workflow.

    derive             derive resolved governance into generated/i18n/
                       (sh/derive-governance.sh)
    register-coverage  say whether a locale's resolved register enforces
                       anything (register_coverage.py)

Both keep their own argument parsing; see
:mod:`ots_locale.commands.passthrough`.
"""

from __future__ import annotations

from . import passthrough


def _register_coverage(argv: list[str]) -> int:
    from .. import register_coverage

    return register_coverage.main(argv)


def register(subparsers) -> None:
    g = subparsers.add_parser(
        "governance",
        help="Translation-rules governance: derive, register coverage",
        description="Translation-rules governance. Arguments after the "
        "subcommand go to it unchanged; each has its own --help.",
    )
    gsub = g.add_subparsers(dest="cmd", required=True)
    passthrough.add(
        gsub,
        "derive",
        "Derive resolved governance into generated/i18n/ at the CI pin",
        passthrough.script("derive-governance.sh"),
    )
    passthrough.add(
        gsub,
        "register-coverage",
        "Report whether a locale's resolved register enforces anything",
        _register_coverage,
    )
