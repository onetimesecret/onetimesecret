# tools/locale/src/ots_locale/__init__.py

"""OneTimeSecret locale tooling.

One CLI over the locale workflow: content compile/decompile and hashes, the
SQLite translation-task queue, the shared DB tables and the validators.
Shared concerns (paths, JSON key I/O, the SQLite task database, table
rendering) live in this package's top-level modules; each command group lives
under :mod:`ots_locale.commands`.

The import name is ``ots_locale`` because a package named ``locale`` would
shadow the standard library module. The command is still ``locale``::

    bin/locale <group> <subcommand> [options]
"""
