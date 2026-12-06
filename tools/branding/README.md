# `tools/branding/`: brand-asset generators

Two generators for the application's static brand assets, in one package behind
`bin/branding` (ADR-042):

- **Favicons.** The root-served brand-asset pack (`favicon.ico`, `favicon.svg`,
  `apple-touch-icon.png`, `icon-192/512.png`, `safari-pinned-tab.svg`,
  `site.webmanifest`, `social-preview.png`) from a single glyph + palette. The
  committed neutral **default pack** in `public/branding/default/` is produced
  here (#3774); so are the optional, _uncommitted_ brand packs that overlay it
  at runtime (#3739).
- **Globes.** The regional globe icons in
  `src/shared/components/icons/sprites/OtsSprites.vue`, drawn as vectors from
  Natural Earth 1:50m data (public domain, through `world-atlas`).

For the runtime side (selecting/serving a pack, chokepoints, helpers) see
[`docs/architecture/branding.md`](../../docs/architecture/branding.md) and
[`docs/product/branding-favicon.md`](../../docs/product/branding-favicon.md).

## Running it

```bash
bin/branding --help
bin/branding favicons                   # neutral pack → public/branding/default/ (tracked)
bin/branding favicons --preset maruhi   # a preset → public/branding/maruhi/
bin/branding check                      # CI drift guard over the committed neutral text assets
bin/branding test                       # unit tests (node --test)
bin/branding globes                     # rebuild OtsSprites.vue, plus previews in tools/branding/src/globes/out/
bin/branding globes --check             # exit 1 when OtsSprites.vue is stale
bin/branding globes earth-japan         # preview SVGs only; the sprite is written on a full build
```

The `gen:favicons` scripts in the root `package.json` are aliases for these
commands: `pnpm run gen:favicons`, `pnpm run gen:favicons:<preset>`,
`pnpm run gen:favicons:check` and `pnpm run gen:favicons:test`.

`bin/branding` is the only supported entry point. It finds the checkout and
starts `src/cli.mjs` with Node. The CLI runs the module for the command in a
child Node process with the rest of the arguments unchanged, so each module
parses its own flags and its output and exit status are the command's.

## Dependencies

`favicons` needs `sharp` and `png-to-ico`; `globes` needs `d3-geo`,
`topojson-client`, `clipper-lib` and `world-atlas`. All of them, and everything
they pull in, are pinned in `package-lock.json`.

Before `favicons` or `globes` runs, the CLI installs that lockfile with `npm ci`,
unless `node_modules` already came from these exact files: after each install
a stamp in `node_modules` records the hash of `package.json` and the lockfile.
`npm ci` refuses to install when `package.json` and the lockfile disagree, so a
dependency edit without a re-lock fails instead of quietly changing what
everyone renders with.
To change a dependency, edit `package.json`, run

```bash
npm install --prefix tools/branding --package-lock-only
```

and commit both files.

`check` and `test` import only Node built-ins and install nothing, which is how
CI runs them without fetching `sharp`.

The package stays out of the root pnpm workspace on purpose, so the native
`sharp` build never enters the application bundle or `pnpm-lock.yaml`.

## Layout

```text
tools/branding/
├── package.json          dependencies of both generators
├── package-lock.json     the one lockfile
├── src/
│   ├── cli.mjs           the only place that reads the command name
│   ├── deps.mjs          npm ci against package-lock.json, with the stamp
│   ├── paths.mjs         package and repository roots
│   ├── favicons/
│   │   ├── mark.mjs               glyph geometry, neutral palette, text assets
│   │   ├── generate-favicons.mjs  the rasterizer (favicons)
│   │   ├── check.mjs              the drift guard (check)
│   │   ├── preset-loader.mjs      loads and validates presets/<name>.mjs
│   │   └── presets/               named MARK_* override bundles
│   └── globes/
│       ├── build.mjs              renders presets.mjs, writes OtsSprites.vue (globes)
│       ├── make-globe.mjs         the projection, morphology and smoothing pipeline
│       └── presets.mjs            one entry per committed globe icon
└── tests/
    └── mark.test.mjs     mark.mjs and preset-loader.mjs, node:test only
```

- `mark.mjs` is the single source of truth for glyph geometry and the neutral
  palette. It reads generator-only `MARK_*` env vars (deliberately **not** the
  runtime `BRAND_*` vars, so an ambient `BRAND_PRIMARY_COLOR` can't re-skin the
  neutral defaults).
- `check.mjs` and `tests/mark.test.mjs` are the CI guards over the committed
  neutral pack and the generator's pure logic.
- `globes/make-globe.mjs` documents the globe preset options at its top.

## Tests

```bash
bin/branding test
```

CI runs `bin/branding test` and then `bin/branding check` in GitHub's
`build-assets` job (`.github/workflows/ci.yml`) and GitLab's `frontend-build`
job (`.gitlab/ci/frontend.yml`). `bin/branding globes --check` runs in no CI
job; run it after editing `tools/branding/src/globes/`.

## Preset-per-pack convention

A **preset** is a named data file at `src/favicons/presets/<name>.mjs` that
default-exports a `{ MARK_*: value }` object — a set of overrides applied as env
defaults, not a fork of the generator. One code path produces every pack.
`maruhi` and `onetimesecret` regenerate the company's own historical marks;
`vshare` ("VaultShare") and `linkdepot` ("LinkDepot") are sample
**general-purpose** brand identities with no connection to Onetime Secret,
showing that a pack can be a fully independent product name/mark/palette. The
OSS repo itself ships only the neutral default and treats all of these as sample
overlays, not the product identity.

Each preset points its output at a **pack directory** under
`public/branding/<name>/` via `MARK_OUT_PUBLIC_DIR`, plus a reviewable source-SVG
copy under `src/assets/branding/<name>/`. A preset run also writes a starter
`brand.yaml` (colour + product name) into its pack the first time, and preserves
an existing one on re-runs (#3774) so hand-added identity keys survive. It never
writes to `public/branding/default/`, so the committed neutral pack (and its CI
guard) is untouched.

## Packs live in `public/branding/<pack>/`

The `default` pack IS tracked (#3774): it holds the neutral asset set + a
value-free `brand.yaml` and is the pack every unset `BRAND_PACK` resolves to.
The `vshare` and `linkdepot` **sample** packs are also tracked — their generated
assets and hand-authored `brand.yaml` are committed as reference implementations
of a fully re-skinned pack. Every other pack's image files are **generator
output and gitignored** — a deliberate rule that keeps ad-hoc generated brand
assets out of version control (#3048/#3049). The company packs (`maruhi`,
`onetimesecret`) live here as preset _code_, not committed assets. Regenerate
them on demand rather than checking in.

## Generating a pack

```bash
bin/branding favicons                      # neutral pack → public/branding/default/ (tracked)
bin/branding favicons --preset maruhi      # example preset → public/branding/maruhi/
bin/branding favicons --preset vshare      # sample general-purpose preset → public/branding/vshare/
bin/branding favicons --preset linkdepot   # sample general-purpose preset → public/branding/linkdepot/
```

`--preset <name>` (or `MARK_PRESET=<name>`) applies
`src/favicons/presets/<name>.mjs`. The preset's `MARK_OUT_PUBLIC_DIR` (e.g.
`public/branding/maruhi`) is resolved against the repo root. Override any value
inline, e.g. `MARK_PRIMARY_COLOR='#…' bin/branding favicons --preset maruhi`.

To add your own pack, copy `src/favicons/presets/maruhi.mjs` to
`src/favicons/presets/<name>.mjs`, set
`MARK_OUT_PUBLIC_DIR: 'public/branding/<name>'`, then run
`bin/branding favicons --preset <name>`. Unknown `MARK_*` keys in a preset are
reported and skipped, not silently ignored.

## Selecting a pack at runtime

Two knobs, one mechanism (#3739). If both are set, `BRAND_ASSETS_DIR` wins.

| Env var            | Config key              | Selects by | Example                       |
| ------------------ | ----------------------- | ---------- | ----------------------------- |
| `BRAND_PACK`       | `site.brand_pack`       | pack NAME  | `BRAND_PACK=maruhi bin/dev`   |
| `BRAND_ASSETS_DIR` | `site.brand_assets_dir` | PATH       | `BRAND_ASSETS_DIR=/mnt/brand` |

- `BRAND_PACK` is a bare **name** resolved to `public/branding/<name>/`. Path
  separators are rejected — it is a name, not a path.
- `BRAND_ASSETS_DIR` is an explicit **path**, intended for runtime mounts (e.g. a
  Docker/Kubernetes volume at `/mnt/brand`).

Files present in the selected directory are served; anything absent falls
through to the neutral `public/web/` default. The overlay stack is built once at
boot, so adding or changing files in a selected pack requires a restart.

## Baking a pack into a Docker image

Optional — the runtime knobs above are the primary path. After generating a
pack, select it at build time:

```bash
docker build --build-arg BRAND_PACK=maruhi .
```

The Dockerfile overlays `public/branding/<pack>/` onto `public/branding/default/`
during the build, so the runtime serves it with no env var set. It **fails the
build** if `BRAND_PACK` names a pack that was never generated, so a typo or an
ungenerated pack can't silently ship the neutral assets.

## Globes

`tools/branding/src/globes/presets.mjs` has one entry per icon; its symbol id is `ots-<name>`,
used as `<OIcon collection="ots" name="<name>" />`. Edit a preset, then run
`bin/branding globes` and commit the regenerated `OtsSprites.vue`. The pipeline
is pure JavaScript with no rasterizing, so its output is deterministic and
`bin/branding globes --check` can compare it with the committed sprite. Preview
SVGs for each icon go to `tools/branding/src/globes/out/`, which is gitignored.
