# tools/locale/src/ots_locale/commands/content.py

"""``content`` command group.

Locale content-file operations, ported behavior-for-behavior from the legacy
standalone scripts:

  - ``compile``    <- ``locales/scripts/build/compile.py``
  - ``decompile``  <- ``locales/scripts/build/decompile.py``
  - ``hashes``     <- ``locales/scripts/add_hashes.py``
  - ``add-field``  <- ``locales/scripts/add_field.py``

``remove-key`` has no legacy counterpart; it is the inverse of ``add-field``
(whole top-level keys rather than a field within every entry), added to drain
the keys a source-side rename strands in the translated locales.

Path constants and the source locale come from :mod:`ots_locale.config`; JSON file
handling and key traversal come from :mod:`ots_locale.io`. No module re-derives path
constants or re-implements those primitives.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
from pathlib import Path
from typing import Any

from ..config import CONTENT_DIR, GENERATED_DIR, SOURCE_LOCALE
from ..io import (
    KeyPathConflictError,
    load_json_file,
    save_json_file,
    set_nested_value,
    walk_keys,
)
from . import passthrough

# compile and decompile share a single app-consumable surface: the merged,
# nested per-locale files under ``generated/locales`` (config's GENERATED_DIR).
# compile writes them; decompile recovers manual edits back into the flat-key
# content source of truth. There is no per-file ``src/locales`` seam anymore.


# ---------------------------------------------------------------------------
# Registration
# ---------------------------------------------------------------------------


def register(subparsers) -> None:
    g = subparsers.add_parser("content", help="Locale content file operations")
    gsub = g.add_subparsers(dest="cmd", required=True)

    _register_compile(gsub)
    _register_decompile(gsub)
    _register_hashes(gsub)
    _register_add_field(gsub)
    _register_remove_key(gsub)
    passthrough.add(
        gsub,
        "interpolate-product-name",
        "Replace the hard-coded product name with {product_name}",
        _interpolate_product_name,
    )


def _interpolate_product_name(argv: list[str]) -> int:
    # Its own parser and output; formerly locales/scripts/interpolate-product-name.py.
    from .. import interpolate_product_name

    interpolate_product_name.main(argv)
    return 0


def _register_compile(gsub) -> None:
    c = gsub.add_parser(
        "compile",
        help="Sync translations from content JSON to generated/locales.",
        description="Sync translations from content JSON to generated/locales.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Compiles each locale's flat-key content JSON into a single merged, nested
JSON file under generated/locales (the app-consumable form).

Examples:
    i18n content compile eo --dry-run
    i18n content compile eo
    i18n content compile --all
    i18n content compile --all --dry-run
    i18n content compile --all --output-dir generated/locales
        """,
    )
    c.add_argument(
        "locale",
        nargs="?",
        help="Target locale code (e.g., 'eo', 'de')",
    )
    c.add_argument(
        "--all",
        action="store_true",
        help="Compile all locales in the content directory",
    )
    c.add_argument(
        "--dry-run",
        action="store_true",
        help="Show what would be compiled without writing",
    )
    c.add_argument(
        "-v",
        "--verbose",
        action="store_true",
        help="Verbose output",
    )
    c.add_argument(
        "--output-dir",
        dest="output_dir",
        type=Path,
        default=GENERATED_DIR,
        help=f"Output directory for merged files (default: {GENERATED_DIR})",
    )
    c.set_defaults(func=_compile_handler, _parser=c)


def _register_decompile(gsub) -> None:
    c = gsub.add_parser(
        "decompile",
        help="Sync translations from generated/locales to content JSON.",
        description="Sync translations from generated/locales to content JSON.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Recovers manual edits to the compiled generated/locales files back into the
flat-key content JSON (the source of truth). Each generated key is routed to
the content file that owns it -- the target locale's own layout first, the
source locale as fallback for keys not yet present in that locale.

Examples:
    i18n content decompile en --dry-run
    i18n content decompile en --file feature-organizations.json
    i18n content decompile en
    i18n content decompile --all
    i18n content decompile en --report-orphans
        """,
    )
    c.add_argument(
        "locale",
        nargs="?",
        help="Target locale code (e.g., 'en', 'de')",
    )
    c.add_argument(
        "--all",
        action="store_true",
        help="Sync all locales that have a generated/locales file",
    )
    c.add_argument(
        "--file",
        dest="file_filter",
        help="Only write changes routed to this content file (e.g., '00-common.json')",
    )
    c.add_argument(
        "--dry-run",
        action="store_true",
        help="Show what would be synced without making changes",
    )
    c.add_argument(
        "--report-orphans",
        action="store_true",
        help="Report keys in content that no longer exist in the generated file",
    )
    c.add_argument(
        "--remove",
        action="store_true",
        help="Remove content keys absent from the generated file (dangerous)",
    )
    c.add_argument(
        "-v",
        "--verbose",
        action="store_true",
        help="Verbose output",
    )
    c.set_defaults(func=_decompile_handler, _parser=c)


def _register_hashes(gsub) -> None:
    c = gsub.add_parser(
        "hashes",
        help="Add content hashes to source keys and propagate to locales.",
        description="Add content hashes to source keys and propagate to locales.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    c.add_argument(
        "--apply",
        action="store_true",
        help="Write the changes. Without it the run is a dry run (preview only).",
    )
    c.add_argument(
        "--max-rewrites",
        type=int,
        default=_HASHES_DEFAULT_MAX_REWRITES,
        metavar="N",
        help=(
            "Exit non-zero if more than N *existing* content hashes are rewritten "
            "(the tree-wide-drift red flag). New keys don't count. Raise this for "
            "a legitimately large source-text edit. "
            f"Default: {_HASHES_DEFAULT_MAX_REWRITES}."
        ),
    )
    c.set_defaults(func=_hashes_handler, _parser=c)


def _register_add_field(gsub) -> None:
    c = gsub.add_parser(
        "add-field",
        help="Add a named field to every entry in the given locale JSON files.",
        description="Add a named field to every entry in the given locale JSON files.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        # Mirrors the legacy add_field.py, whose epilog was `__doc__` (the full
        # module docstring). Reproduced literally here since this module's own
        # __doc__ differs.
        epilog="""
Add a field to all entries in locale content JSON files.

Inserts the field after "text" and before "content_hash"/"source_hash" for
consistent ordering. Entries that already have the field are skipped.

Usage:
    # Dry run (default)
    python3 locales/scripts/add_field.py --name renderer --value erb \\
        locales/content/*/email.json

    # Apply changes
    python3 locales/scripts/add_field.py --name renderer --value erb --apply \\
        locales/content/*/email.json

    # Null value (field present, value is null)
    python3 locales/scripts/add_field.py --name needs_review --apply \\
        locales/content/*/email.json

    # Non-string value (number, boolean, array, object) via JSON
    python3 locales/scripts/add_field.py --name priority --value-json 1 --apply \\
        locales/content/*/email.json
    python3 locales/scripts/add_field.py --name reviewed --value-json false --apply \\
        locales/content/*/email.json
""",
    )
    c.add_argument(
        "files",
        nargs="+",
        type=Path,
        help="Locale JSON files to process.",
    )
    c.add_argument(
        "--name",
        required=True,
        help="Field name to add.",
    )
    value_group = c.add_mutually_exclusive_group()
    value_group.add_argument(
        "--value",
        default=None,
        help="Field value as a string. Omit (and --value-json) for null.",
    )
    value_group.add_argument(
        "--value-json",
        default=None,
        help=(
            "Field value parsed as JSON. Use for numbers, booleans, arrays, "
            'or objects (e.g. --value-json true, --value-json \'["a","b"]\').'
        ),
    )
    c.add_argument(
        "--apply",
        action="store_true",
        help="Write changes. Default is dry run.",
    )
    c.set_defaults(func=_add_field_handler, _parser=c)


def _register_remove_key(gsub) -> None:
    c = gsub.add_parser(
        "remove-key",
        help="Delete whole top-level keys from the given locale JSON files.",
        description=(
            "Delete whole top-level keys from the given locale JSON files."
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=f"""
Keys are matched exactly. There is no prefix, glob, or substring matching, so
deleting a stale `…sso.enabled` cannot take a live `…sso.status_enabled` with
it. Entry *fields* are out of scope -- this removes the whole key; see
`add-field` for the within-entry axis.

--orphans derives the delete set per file: every key in the file with no
counterpart in the same-named file under `content/{SOURCE_LOCALE}`. That is
exactly the residue a source-side key rename leaves in the translated locales,
and it needs no hand-maintained list as further renames land. A file whose
source counterpart is missing or unparseable contributes no orphans rather
than being emptied.

Scope --orphans with the glob you pass: it reports every orphan in those
files, including pre-existing ones unrelated to the rename you are draining.
Read the dry run before adding --apply.

Usage:
    # Dry run (default) -- what a rename stranded, one file across all locales
    python3 locales/scripts/i18n content remove-key --orphans \\
        locales/content/*/workspace-organizations.json

    # Apply
    python3 locales/scripts/i18n content remove-key --orphans --apply \\
        locales/content/*/workspace-organizations.json

    # Named keys instead, repeatable
    python3 locales/scripts/i18n content remove-key --apply \\
        --key web.organizations.sso.enabled \\
        --key web.organizations.sso.enabled_hint \\
        locales/content/*/workspace-organizations.json

Recompile afterwards so `generated/locales` stops carrying the dead keys:
    pnpm locales:generate
""",
    )
    c.add_argument(
        "files",
        nargs="+",
        type=Path,
        help="Locale JSON files to process.",
    )
    c.add_argument(
        "--key",
        action="append",
        default=[],
        metavar="KEY",
        help="Exact top-level key to delete. Repeatable.",
    )
    c.add_argument(
        "--orphans",
        action="store_true",
        help=(
            "Also delete every key absent from the matching "
            f"content/{SOURCE_LOCALE} file."
        ),
    )
    c.add_argument(
        "--apply",
        action="store_true",
        help="Write changes. Default is dry run.",
    )
    c.set_defaults(func=_remove_key_handler, _parser=c)


# ---------------------------------------------------------------------------
# compile  (<- build/compile.py)
# ---------------------------------------------------------------------------


def _compile_get_translations(content: dict[str, Any]) -> dict[str, str]:
    """Extract translations from content format.

    Only returns keys that have a non-empty 'text' field and no 'skip' flag.
    """
    translations = {}

    for key, entry in content.items():
        if not isinstance(entry, dict):
            continue
        if entry.get("skip"):
            continue
        text = entry.get("text", "")
        if text:
            translations[key] = text

    return translations


def _compile_is_metadata_key(key: str) -> bool:
    """Check if a key is metadata (has underscore-prefixed segment)."""
    return any(part.startswith("_") for part in key.split("."))


def _compile_get_source_keys(locale_dir: Path) -> set[str]:
    """Get the set of valid translation keys for a locale.

    Returns keys that have non-empty 'text', no 'skip' flag, and are not
    metadata keys (no underscore-prefixed segments in the key path).
    """
    keys: set[str] = set()

    if not locale_dir.exists():
        return keys

    for content_file in locale_dir.glob("*.json"):
        content = load_json_file(content_file)
        if not content:
            continue

        for key, entry in content.items():
            if _compile_is_metadata_key(key):
                continue
            if not isinstance(entry, dict):
                continue
            if entry.get("skip"):
                continue
            if entry.get("text", ""):
                keys.add(key)

    return keys


def _compile_sync_locale_merged(
    locale: str,
    output_dir: Path,
    dry_run: bool = False,
    verbose: bool = False,
) -> int:
    """Sync all translations for a locale into a single merged JSON file."""
    content_dir = CONTENT_DIR / locale

    if not content_dir.exists():
        if verbose:
            print(f"No content found for '{locale}'")
            print(f"  Expected: {content_dir}")
        return 0

    content_files = sorted(content_dir.glob("*.json"))

    if not content_files:
        if verbose:
            print(f"No content files found in {content_dir}")
        return 0

    all_translations: dict[str, str] = {}

    for content_file in content_files:
        content = load_json_file(content_file)
        if not content:
            continue

        translations = _compile_get_translations(content)
        all_translations.update(translations)

        if verbose:
            print(f"  {content_file.name}: {len(translations)} keys")

    if not all_translations:
        if verbose:
            print(f"No translations found for '{locale}'")
        return 0

    if dry_run:
        print(
            f"\n[DRY-RUN] Would write {output_dir / f'{locale}.json'} ({len(all_translations)} keys)"
        )
        if verbose:
            sample = list(all_translations.items())[:5]
            for key, value in sample:
                print(f"  {key}: {value[:50]}...")
            if len(all_translations) > 5:
                print(f"  ... and {len(all_translations) - 5} more")
        return len(all_translations)

    merged_data: dict[str, Any] = {}

    for key, translation in all_translations.items():
        try:
            set_nested_value(merged_data, key, translation, strict=True)
        except KeyPathConflictError as e:
            print(f"Error in {locale}: {e}", file=sys.stderr)
            print(
                "  This indicates conflicting key structures.", file=sys.stderr
            )
            print("  Fix the source data before syncing.", file=sys.stderr)
            sys.exit(1)

    output_file = output_dir / f"{locale}.json"
    save_json_file(output_file, merged_data)

    if verbose:
        print(f"Updated {output_file}: {len(all_translations)} keys")

    return len(all_translations)


def _compile_handler(args) -> int:
    parser: argparse.ArgumentParser = args._parser

    if not args.locale and not args.all:
        parser.error("Either LOCALE or --all must be specified")
    if args.locale and args.all:
        parser.error("Cannot specify both LOCALE and --all")

    if args.all:
        locale_dirs = sorted(
            [d.name for d in CONTENT_DIR.iterdir() if d.is_dir()]
        )
        if not locale_dirs:
            print(f"No locale directories found in {CONTENT_DIR}")
            return 1
        print(
            f"Compiling {len(locale_dirs)} locales: {', '.join(locale_dirs[:5])}{'...' if len(locale_dirs) > 5 else ''}"
        )
        print()
    else:
        locale_dirs = [args.locale]

    output_dir = args.output_dir
    if args.verbose:
        print(f"Output directory: {output_dir}")

    all_key_counts: dict[str, int] = {}
    default_locale = SOURCE_LOCALE  # Used for percentage calculation

    for locale in locale_dirs:
        if args.verbose:
            if args.all:
                print(f"\n{'=' * 60}")
                print(f"Locale: {locale}")
                print(f"{'=' * 60}")

            print(f"Compiling '{locale}'")
            print(f"  From: {CONTENT_DIR / locale}")
            print(f"  To:   {output_dir / f'{locale}.json'}")
            print()

        key_count = _compile_sync_locale_merged(
            locale=locale,
            output_dir=output_dir,
            dry_run=args.dry_run,
            verbose=args.verbose,
        )

        if key_count > 0:
            all_key_counts[locale] = key_count

    # Single-locale runs print nothing on their own (the merged helper is quiet
    # unless verbose); emit one confirmation line so the command isn't silent.
    if not args.all and not args.dry_run and not args.verbose:
        locale = locale_dirs[0]
        count = all_key_counts.get(locale, 0)
        print(
            f"Compiled {locale}: {count} keys -> {output_dir / f'{locale}.json'}"
        )

    if args.all and all_key_counts and not args.dry_run:
        source_keys = _compile_get_source_keys(CONTENT_DIR / default_locale)
        source_key_count = len(source_keys)

        locale_stats: dict[str, tuple[int, int, bool]] = {}
        for locale in all_key_counts:
            locale_keys = _compile_get_source_keys(CONTENT_DIR / locale)
            translated = len(source_keys & locale_keys)
            has_orphans = bool(locale_keys - source_keys)
            locale_stats[locale] = (
                translated,
                all_key_counts[locale],
                has_orphans,
            )

        other_locales = [
            (loc, stats)
            for loc, stats in locale_stats.items()
            if loc != default_locale
        ]
        other_locales.sort(key=lambda x: x[1][0], reverse=True)

        print(f"\n{'=' * 60}")
        print(f"Compile complete ({len(all_key_counts)} locales)")
        print(f"{'=' * 60}")

        if default_locale in locale_stats:
            print(f"  {default_locale:8} {source_key_count:5} keys (100.0%)")
            print()

        grand_total = sum(all_key_counts.values())
        for locale, (translated, total, has_orphans) in other_locales:
            if source_key_count > 0:
                pct = (translated / source_key_count) * 100
                pct_str = f"{pct:5.1f}%"
            else:
                pct_str = "  N/A"
            marker = " *" if has_orphans else ""
            print(f"  {locale:8} {translated:5} keys ({pct_str}){marker}")

        print(f"{'=' * 60}")
        print(
            f"Total: {grand_total} keys  (* = has orphaned keys not in source)"
        )

    return 0


# ---------------------------------------------------------------------------
# decompile  (<- build/decompile.py)
# ---------------------------------------------------------------------------


def _decompile_build_ownership(locale: str) -> dict[str, str]:
    """Map each content key to the content file that owns it.

    The target locale's own layout wins; the source locale fills in keys the
    target doesn't have yet (new-locale bootstrap and edit-recovery, where the
    generated file may carry keys the target locale hasn't split into files).
    """
    owner: dict[str, str] = {}
    for layout_locale in (locale, SOURCE_LOCALE):
        layout_dir = CONTENT_DIR / layout_locale
        if not layout_dir.exists():
            continue
        for content_file in sorted(layout_dir.glob("*.json")):
            data = load_json_file(content_file)
            for key in data:
                # First writer wins -> target locale's placement beats source.
                owner.setdefault(key, content_file.name)
    return owner


def _decompile_sync_locale(
    locale: str,
    file_filter: str | None = None,
    dry_run: bool = False,
    verbose: bool = False,
    report_orphans: bool = False,
    remove_orphans: bool = False,
) -> dict[str, dict[str, int]]:
    """Sync translations from the merged generated file back into content JSON.

    Reads ``generated/locales/<locale>.json`` (the app-consumable merged form),
    routes each key to the content file that owns it, and applies add/update
    edits. Orphan detection/removal compares content keys against the full set
    of keys present in the generated file.
    """
    generated_file = GENERATED_DIR / f"{locale}.json"
    content_dir = CONTENT_DIR / locale

    if not generated_file.exists():
        print(f"No generated file for '{locale}'")
        print(f"  Expected: {generated_file}")
        return {}

    generated_data = load_json_file(generated_file)
    gen_keys = dict(walk_keys(generated_data))
    if not gen_keys:
        if verbose:
            print(f"  {generated_file.name}: no keys found")
        return {}

    owner = _decompile_build_ownership(locale)

    # Route each generated key to its owning content file.
    routed: dict[str, dict[str, str]] = {}
    unrouted: list[str] = []
    for key_path, value in gen_keys.items():
        file_name = owner.get(key_path)
        if file_name is None:
            unrouted.append(key_path)
            continue
        routed.setdefault(file_name, {})[key_path] = value

    if unrouted:
        print(
            f"  Warning: {len(unrouted)} key(s) in {generated_file.name} map to "
            f"no content file (target or source layout); skipped."
        )
        if verbose:
            for key in unrouted[:10]:
                print(f"    - {key}")
            if len(unrouted) > 10:
                print(f"    ... and {len(unrouted) - 10} more")

    # Process every routed target plus every existing content file (so orphan
    # scanning sees files that receive no updates), restricted by --file.
    file_names = set(routed)
    if content_dir.exists():
        file_names.update(p.name for p in content_dir.glob("*.json"))
    if file_filter:
        file_names = {f for f in file_names if f == file_filter}

    stats: dict[str, dict[str, int]] = {}

    for file_name in sorted(file_names):
        content_file = content_dir / file_name
        content_data = load_json_file(content_file)
        file_keys = routed.get(file_name, {})

        added = 0
        updated = 0
        unchanged = 0
        removed = 0
        orphans = []

        for key_path, value in file_keys.items():
            if key_path in content_data:
                existing = content_data[key_path]
                if isinstance(existing, dict):
                    if existing.get("text") != value:
                        if dry_run:
                            if verbose:
                                print(f"  [UPDATE] {key_path}")
                                print(
                                    f"    old: {existing.get('text', '')[:50]}..."
                                )
                                print(f"    new: {value[:50]}...")
                        existing["text"] = value
                        updated += 1
                    else:
                        unchanged += 1
                else:
                    content_data[key_path] = {"text": value}
                    updated += 1
            else:
                content_data[key_path] = {"text": value}
                added += 1
                if dry_run and verbose:
                    print(f"  [ADD] {key_path}: {value[:50]}...")

        if report_orphans or remove_orphans:
            for key_path in list(content_data.keys()):
                # Metadata keys (any "_"-prefixed segment) never reach the
                # generated file; excluding them keeps --remove from nuking them.
                if _compile_is_metadata_key(key_path):
                    continue
                if key_path not in gen_keys:
                    orphans.append(key_path)
                    if remove_orphans:
                        if dry_run and verbose:
                            print(f"  [REMOVE] {key_path}")
                        del content_data[key_path]
                        removed += 1

        stats[file_name] = {
            "added": added,
            "updated": updated,
            "unchanged": unchanged,
            "removed": removed,
            "orphans": len(orphans),
        }

        if dry_run:
            msg = f"\n[DRY-RUN] {file_name}: {added} new, {updated} updated, {unchanged} unchanged"
            if remove_orphans:
                msg += f", {removed} to remove"
            print(msg)
            if (report_orphans or remove_orphans) and orphans:
                print(f"  Orphaned keys ({len(orphans)}):")
                for key in orphans[:10]:
                    print(f"    - {key}")
                if len(orphans) > 10:
                    print(f"    ... and {len(orphans) - 10} more")
            continue

        if added > 0 or updated > 0 or removed > 0:
            save_json_file(content_file, content_data)
            msg = f"Updated {content_file}: {added} added, {updated} updated"
            if removed > 0:
                msg += f", {removed} removed"
            print(msg)
        elif verbose:
            print(f"  {file_name}: no changes")

        if report_orphans and orphans:
            print(f"  Orphaned keys in {file_name} ({len(orphans)}):")
            for key in orphans[:10]:
                print(f"    - {key}")
            if len(orphans) > 10:
                print(f"    ... and {len(orphans) - 10} more")

    return stats


def _decompile_handler(args) -> int:
    parser: argparse.ArgumentParser = args._parser

    if not args.locale and not args.all:
        parser.error("Either LOCALE or --all must be specified")
    if args.locale and args.all:
        parser.error("Cannot specify both LOCALE and --all")

    if args.all:
        locale_dirs = (
            sorted(p.stem for p in GENERATED_DIR.glob("*.json"))
            if GENERATED_DIR.exists()
            else []
        )
        if not locale_dirs:
            print(f"No generated locale files found in {GENERATED_DIR}")
            return 1
        print(
            f"Syncing {len(locale_dirs)} locales: {', '.join(locale_dirs[:5])}{'...' if len(locale_dirs) > 5 else ''}"
        )
        print()
    else:
        locale_dirs = [args.locale]

    all_stats: dict[str, dict[str, dict[str, int]]] = {}

    for locale in locale_dirs:
        if args.all:
            print(f"\n{'=' * 60}")
            print(f"Locale: {locale}")
            print(f"{'=' * 60}")

        print(f"Syncing translations for '{locale}'")
        print(f"  From: {GENERATED_DIR / f'{locale}.json'}")
        print(f"  To:   {CONTENT_DIR / locale}")
        print()

        stats = _decompile_sync_locale(
            locale=locale,
            file_filter=args.file_filter,
            dry_run=args.dry_run,
            verbose=args.verbose,
            report_orphans=args.report_orphans,
            remove_orphans=args.remove,
        )

        if stats:
            all_stats[locale] = stats
            if not args.dry_run and not args.all:
                total_added = sum(s["added"] for s in stats.values())
                total_updated = sum(s["updated"] for s in stats.values())
                print(
                    f"\nSynced {total_added} new, {total_updated} updated across {len(stats)} files"
                )

    if args.all and all_stats and not args.dry_run:
        print(f"\n{'=' * 60}")
        print("Summary")
        print(f"{'=' * 60}")
        grand_added = 0
        grand_updated = 0
        for locale, file_stats in sorted(all_stats.items()):
            locale_added = sum(s["added"] for s in file_stats.values())
            locale_updated = sum(s["updated"] for s in file_stats.values())
            grand_added += locale_added
            grand_updated += locale_updated
            print(
                f"  {locale}: {locale_added} added, {locale_updated} updated across {len(file_stats)} files"
            )
        print(f"{'=' * 60}")
        print(
            f"Total: {grand_added} added, {grand_updated} updated across {len(all_stats)} locales"
        )

    return 0


# ---------------------------------------------------------------------------
# hashes  (<- add_hashes.py)
# ---------------------------------------------------------------------------


def _hashes_normalize_source_message(text: str) -> str:
    """Normalize source text for consistent hashing."""
    return text.strip()  # don't modify case


def _hashes_compute_hash(text: str) -> str:
    """Compute SHA256 hash of normalized text, truncated to 8 chars."""
    normalized = _hashes_normalize_source_message(text).encode("utf-8")
    return hashlib.sha256(normalized).hexdigest()[:8]


def _hashes_add_to_source(
    dry_run: bool = False,
) -> tuple[dict[str, dict[str, str]], dict[str, int], list[str]]:
    """Add content_hash to all source locale files.

    Returns ``(all_hashes, totals, changed_keys)`` where ``totals`` breaks the
    run into ``added`` (keys that had no content_hash -- new source keys),
    ``changed`` (keys whose stored content_hash differed from the recompute --
    the source text moved) and ``unchanged``. ``changed_keys`` is the list of
    ``file: key.path`` for every changed key, so the caller can show exactly
    which pre-existing strings moved. ``changed`` is the red-flag signal: a
    drifted base recomputes it into the thousands.
    """
    source_dir = CONTENT_DIR / SOURCE_LOCALE
    all_hashes: dict[str, dict[str, str]] = {}
    totals = {"added": 0, "changed": 0, "unchanged": 0}
    changed_keys: list[str] = []

    for json_file in sorted(source_dir.glob("*.json")):
        with open(json_file, encoding="utf-8") as f:
            data = json.load(f)

        file_hashes: dict[str, str] = {}
        added = changed = unchanged = 0

        for key_path, entry in data.items():
            if not isinstance(entry, dict):
                continue

            text = entry.get("text", "")
            if not text:
                continue

            new_hash = _hashes_compute_hash(text)
            file_hashes[key_path] = new_hash

            old_hash = entry.get("content_hash")
            if old_hash == new_hash:
                unchanged += 1
            else:
                entry["content_hash"] = new_hash
                if old_hash:
                    changed += 1  # existing hash rewritten -- source text moved
                    changed_keys.append(f"{json_file.name}: {key_path}")
                else:
                    added += 1  # brand-new source key

        all_hashes[json_file.name] = file_hashes
        totals["added"] += added
        totals["changed"] += changed
        totals["unchanged"] += unchanged

        if added or changed:
            if not dry_run:
                with open(json_file, "w", encoding="utf-8") as f:
                    json.dump(data, f, indent=2, ensure_ascii=False)
                    f.write("\n")
            verb = "would set" if dry_run else "set"
            print(
                f"{json_file.name}: {verb} +{added} new, {changed} changed "
                f"({len(file_hashes)} keys)"
            )
        else:
            print(f"{json_file.name}: {len(file_hashes)} hashes (no changes)")

    return all_hashes, totals, changed_keys


def _hashes_init_missing_in_locales(
    source_hashes: dict[str, dict[str, str]], dry_run: bool = False
) -> None:
    """Initialize missing source_hash in translation locale files."""
    locale_dirs = [
        d
        for d in CONTENT_DIR.iterdir()
        if d.is_dir() and d.name != SOURCE_LOCALE and not d.name.startswith(".")
    ]

    for locale_dir in sorted(locale_dirs):
        locale = locale_dir.name
        updates = 0

        for filename, hashes in source_hashes.items():
            locale_file = locale_dir / filename
            if not locale_file.exists():
                continue

            with open(locale_file, encoding="utf-8") as f:
                data = json.load(f)

            modified = False
            for key_path, source_hash in hashes.items():
                if key_path not in data:
                    continue

                entry = data[key_path]
                if not isinstance(entry, dict):
                    continue

                if "source_hash" not in entry:
                    entry["source_hash"] = source_hash
                    modified = True
                    updates += 1

            if modified and not dry_run:
                with open(locale_file, "w", encoding="utf-8") as f:
                    json.dump(data, f, indent=2, ensure_ascii=False)
                    f.write("\n")

        if updates > 0:
            action = "would add" if dry_run else "added"
            print(f"{locale}: {action} {updates} missing hashes")


_HASHES_GUIDANCE = """\
==============================  CONTENT WARNING   ==============================
  `content hashes` rewrites hash values across the WHOLE locale tree in 1 pass,
  harmonizing both source content_hash and source_hash values. It is a DRY RUN
  by default -- preview the counts below, then re-run with --apply to write.

  A content_hash = sha256(text), so it only changes when source text changes.

          new: a key that had no content_hash at all (a brand-new source
               string); expected.
    unchanged: the recomputed hash matched what was stored; no-op.
      changed: the source text changed; hmm.

  An individual change signals:
    - Punctuation, spelling or grammar
    - Replacing individual words
    - A complete rewrite

  Many changes together can signal something you did NOT intend:
    - Wrong base: branched off an integration/develop-merge that already
      carries the ~2000-hash tree-wide rewrite.
    - The normalization or hashing rule changed, re-stamping every key.
    - A bulk find/replace swept the source tree.

  If the number of changed hashes is wildly larger than the keys you added,
  STOP -- don't stop-drop-and-roll -- run `git diff --stat` and decide whether
  it's expected.

  Valid ameliorations:
    - Raise --max-rewrites for this run (or its default), "nothing to see here".
    - Carve the changed keys out from the new keys into separate PRs.
    - Restore the changed keys so you can merge just the new keys.
================================================================================
"""


_HASHES_DEFAULT_MAX_REWRITES = 50


def _hashes_handler(args) -> int:
    print(_HASHES_GUIDANCE, file=sys.stderr)

    dry_run = not args.apply
    if dry_run:
        print("DRY RUN -- no files written. Re-run with --apply to write.\n")

    print(f"Source locale: {SOURCE_LOCALE}")
    print(f"Content dir: {CONTENT_DIR}\n")

    print("=== Adding content_hash to source ===")
    source_hashes, totals, changed_keys = _hashes_add_to_source(dry_run=dry_run)

    print("\n=== Initializing missing source_hash in locales ===")
    _hashes_init_missing_in_locales(source_hashes, dry_run=dry_run)

    added, changed, unchanged = (
        totals["added"],
        totals["changed"],
        totals["unchanged"],
    )
    print(
        f"\nSummary: {added} new key(s), {changed} existing hash(es) rewritten, "
        f"{unchanged} unchanged."
    )

    if changed_keys:
        print("\nChanged keys (existing content_hash rewritten -- source moved):")
        for item in changed_keys:
            print(f"  {item}")

    if changed > args.max_rewrites:
        print(
            f"\nERROR: {changed} existing content hashes were rewritten, over the "
            f"--max-rewrites limit of {args.max_rewrites}.\n"
            "  A large rewrite of PRE-EXISTING hashes usually means the base picked "
            "up unrelated\n  drift, not the keys you added. The changed keys are "
            "listed above; inspect them\n  and `git diff --stat locales/content` "
            "before committing. If this edit legitimately\n  touched that many "
            "source strings, re-run with a higher --max-rewrites.",
            file=sys.stderr,
        )
        return 1

    return 0


# ---------------------------------------------------------------------------
# add-field  (<- add_field.py)
# ---------------------------------------------------------------------------


def _add_field_to_file(
    path: Path,
    name: str,
    value: object,
    *,
    dry_run: bool = True,
) -> int:
    """Add a field to all entries in a locale JSON file.

    Returns count of entries modified.
    """
    data = json.loads(path.read_text(encoding="utf-8"))
    modified = 0

    for key, entry in data.items():
        if not isinstance(entry, dict):
            continue
        if name in entry:
            continue

        new_entry: dict[str, object] = {}
        inserted = False
        for k, v in entry.items():
            new_entry[k] = v
            if k == "text" and not inserted:
                new_entry[name] = value
                inserted = True
        if not inserted:
            new_entry[name] = value

        data[key] = new_entry
        modified += 1

    if modified > 0 and not dry_run:
        path.write_text(
            json.dumps(data, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )

    return modified


def _add_field_handler(args) -> int:
    if args.value_json is not None:
        try:
            value: object = json.loads(args.value_json)
        except json.JSONDecodeError as exc:
            print(
                f"Error: --value-json is not valid JSON: {exc}", file=sys.stderr
            )
            return 2
    else:
        value = args.value

    dry_run = not args.apply
    if dry_run:
        print("DRY RUN (use --apply to write changes)\n")

    total_modified = 0
    total_files = 0

    for path in args.files:
        if not path.exists():
            print(f"  {path}: not found, skipping")
            continue
        if not path.is_file():
            continue

        total_files += 1
        count = _add_field_to_file(path, args.name, value, dry_run=dry_run)

        if count > 0:
            status = "would update" if dry_run else "updated"
            print(f"  {path}: {status} {count} entries")
        else:
            print(f"  {path}: no changes needed")

        total_modified += count

    label = "would modify" if dry_run else "modified"
    print(
        f"\nTotal: {label} {total_modified} entries across {total_files} files"
    )
    return 0


# ---------------------------------------------------------------------------
# remove-key  (no legacy counterpart; inverse of add-field)
# ---------------------------------------------------------------------------


def _remove_key_document(path: Path) -> dict:
    """Load a locale file, accepting only a top-level JSON object.

    ``load_json_file`` hands back whatever ``json.load`` produced and only
    falls back to ``{}`` on a decode error, so a *valid* non-object document
    (an array, say) arrives here as a list. Iterating one yields its elements
    rather than keys, which would make every key of a target file look
    orphaned. Anything but a mapping is reported and treated as keyless, so
    the file is skipped rather than emptied.
    """
    data = load_json_file(path)
    if isinstance(data, dict):
        return data
    print(f"Warning: {path} is not a JSON object, skipping", file=sys.stderr)
    return {}


def _remove_key_orphans(path: Path, data: dict) -> set[str]:
    """Keys in ``data`` with no counterpart in ``path``'s source-locale file.

    An absent, unparseable, or non-object source file yields no orphans:
    treating "no source keys" as "every key is an orphan" would empty the
    locale file instead of cleaning it.
    """
    source = _remove_key_document(CONTENT_DIR / SOURCE_LOCALE / path.name)
    if not source:
        return set()
    return {key for key in data if key not in source}


def _remove_key_from_file(
    path: Path,
    keys: set[str],
    data: dict,
    *,
    dry_run: bool = True,
) -> list[str]:
    """Delete the given top-level keys from a locale JSON file.

    Returns the keys actually removed, sorted. Surviving keys keep their
    original order.
    """
    removed = sorted(key for key in keys if key in data)

    for key in removed:
        del data[key]

    if removed and not dry_run:
        save_json_file(path, data)

    return removed


def _remove_key_handler(args) -> int:
    parser: argparse.ArgumentParser = args._parser

    if not args.key and not args.orphans:
        parser.error("At least one --key, or --orphans, must be specified")

    dry_run = not args.apply
    if dry_run:
        print("DRY RUN (use --apply to write changes)\n")

    total_removed = 0
    total_files = 0

    for path in args.files:
        if not path.exists():
            print(f"  {path}: not found, skipping")
            continue
        if not path.is_file():
            continue

        total_files += 1

        data = _remove_key_document(path)

        keys = set(args.key)
        if args.orphans:
            keys |= _remove_key_orphans(path, data)

        removed = _remove_key_from_file(path, keys, data, dry_run=dry_run)

        if removed:
            status = "would remove" if dry_run else "removed"
            print(f"  {path}: {status} {len(removed)} keys")
            for key in removed:
                print(f"      {key}")
        else:
            print(f"  {path}: no changes needed")

        total_removed += len(removed)

    label = "would remove" if dry_run else "removed"
    print(f"\nTotal: {label} {total_removed} keys across {total_files} files")
    return 0
