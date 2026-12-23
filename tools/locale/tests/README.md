# locale CLI tests

Characterization smoke suite for the locale CLI. It drives the real CLI
(`python -m ots_locale`, which is what `bin/locale` starts) as a subprocess
against a throwaway tmp tree, isolated through the `I18N_*` path overrides in
`ots_locale.config`. It asserts behavioural *invariants* (determinism, no-loss
round-trips, checksum verification) rather than frozen golden bytes, so it stays
green as locale content evolves while still catching regressions in the tooling.

These freeze, as executable checks, the properties the one-time differential
verification proved (old loose scripts vs the consolidated package). The old
scripts are gone, so a true differential is no longer possible; these invariants
are the durable equivalent.

## Running

The suite runs on the standard library, inside the package's locked
environment, where `ots_locale` is installed:

```bash
# from the repo root
uv run --locked --project tools/locale python -m unittest discover -s tools/locale/tests

# or with pytest (optional extra)
uv run --locked --project tools/locale --extra test pytest tools/locale/tests
```

## Isolation

Every test runs against a fresh `tempfile.mkdtemp()` tree, never the real repo.
The exception is `test_stale_warnings.py`, which reads `locales/content`: it
fails when one of four warnings has a translation of an older English text.
The four `I18N_*` overrides relocate each filesystem surface:

| Override | Surface |
| --- | --- |
| `I18N_CONTENT_DIR` | source-of-truth flat-key JSON tree |
| `I18N_GENERATED_DIR` | app-consumable merged compiled output |
| `I18N_DB_DIR` | schema / exports / working-DB directory |
| `I18N_DB_FILE` | the working SQLite file (defaults under `DB_DIR`) |

Source fixtures are a small slice of the real `content/en` files (guaranteed
valid, fast), so assertions target invariants, not specific key values.
