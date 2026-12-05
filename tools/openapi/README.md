# tools/openapi

Generates an OpenAPI 3.1 spec from Otto `routes.txt` files and Zod v4 schemas. No third-party OpenAPI libraries required.

The package is used through one command, `bin/openapi` (ADR-042). The npm
scripts `openapi:generate` and `schemas:scan` call it too.

## Running it

```bash
bin/openapi --help                                # The commands
bin/openapi generate                              # Generate all non-frozen specs
bin/openapi generate --force                      # Include frozen specs (v1)
bin/openapi generate --target v3                  # Generate only v3 spec
bin/openapi generate --target v2,v3               # Generate v2 and v3 specs
bin/openapi generate --dry-run                    # Preview without writing
bin/openapi generate --verbose                    # Show per-route details (+ = has schema)
bin/openapi generate --no-tags                    # Omit OpenAPI tags from operations
bin/openapi generate --sort path                  # Sort paths lexicographically
bin/openapi generate --sort method                # Sort methods per REST convention (GET, POST, PUT, PATCH, DELETE)
bin/openapi generate --sort path,method           # Both
bin/openapi scan                                  # Scan Ruby SCHEMA constants, print coverage gap report
bin/openapi test                                  # Run the tests in tests/ (see Tests)
```

Today no target in `openapi.config.json` is marked frozen and the generator
does not read `--force`, so a run without `--target` writes all four files,
v1 included.

`pnpm run openapi:generate -- <flags>` and `pnpm run schemas:scan` run the
same commands. CI calls the npm script: `.github/workflows/bump-api-docs.yml`
and `bin/ci api-docs-diff`. The second also runs it on the merge request's base
commit, which can predate `bin/openapi`, so keep the script names.

`bin/openapi` makes the repository root the working directory before it
starts anything. The modules read `apps/api/*/routes.txt`, the Ruby sources and
`generated/openapi/` relative to it, as they did when `pnpm run` started them
from the root.

## Runtime

There is no `package.json` here. tsx, zod, glob and `@ruby/prism` come from the
root `package.json` and are locked in the root `pnpm-lock.yaml`.
`pnpm install --frozen-lockfile` installs them, and `bin/openapi` starts
`cli.ts` with `pnpm exec tsx`. pnpm checks `node_modules` against the lockfile
before it runs, as it does for `pnpm run`. If pnpm or the installed tsx is
missing, `bin/openapi` stops with exit status 69 and says what to install.

A pnpm workspace package was the other option. It was not chosen for two
reasons:

- The generator imports the application's Zod schemas from `src/` through the
  `@/` alias and calls `z.toJSONSchema()` on them. It must use the zod the
  application uses. A workspace package would declare zod, glob, `@ruby/prism`
  and tsx a second time, in a second importer of the lockfile, where the two
  copies can drift apart.
- `pnpm-workspace.yaml` lists no packages today. Adding one changes the layout
  of `pnpm-lock.yaml` for every contributor and gains nothing here.

`tsconfig.json` has the settings `scripts/tsconfig.json` gave these files: it
extends the root config and maps `@/*` to `src/*`. `scripts/tsconfig.json`
stays for `scripts/generate-i18n-types.ts` and
`scripts/generate-sentry-scrub-patterns.ts`. The second imports
`otto-routes-parser.ts` and `sensitive-spec.ts` from this package as modules.

## Layout

```text
tools/openapi/
├── cli.ts                 the commands of bin/openapi; the only argument dispatch
├── generate-openapi.ts    generate: joins routes and schemas, writes generated/openapi/
├── schema-scanner.ts      scan: SCHEMA constants in the Ruby sources, coverage report
├── otto-routes-parser.ts  parses apps/api/*/routes.txt into route metadata
├── route-config.ts        shared helpers (standardErrorResponses, mergeResponses) and the SpecTarget type
├── sensitive-spec.ts      sensitive=true route params, shared with the Sentry scrub pattern generator
├── openapi.config.json    servers list and spec targets (v1, v2, v3, internal)
├── tsconfig.json
├── tests/
│   ├── test-parser.ts     smoke tests for the routes parser
│   └── test-scanner.ts    smoke tests for the schema scanner
└── what-is-this.md        background and roadmap notes
```

`cli.ts` runs each command's module in a child node process with the same tsx
loader and tsconfig. The module sees the argv it saw when it was run as
`tsx --tsconfig ... <module>.ts`, so the move changed only their header
comments.

## Tests

```bash
bin/openapi test             # both files in tests/, each in its own process
bin/openapi test parser      # tests/test-parser.ts only
bin/openapi test scanner     # tests/test-scanner.ts only
```

Before the move no script or CI job ran these files. They were run by hand
with `tsx --tsconfig scripts/tsconfig.json scripts/openapi/tests/<file>.ts`.
`tests/test-scanner.ts` fails today, with the same result
before and after the move: 11 passed and 71 failed. Its second check compares
each covered response key with the v3 registry only, while the scanner resolves
keys in the registry of each API (v1, internal, incoming and the others). Its
V2/V3 parity check also reports `ShowSecretStatus`.

The Vitest specs for these modules live in `src/tests/` and run with the
frontend suite in CI:

```bash
pnpm test:base run src/tests/scripts/openapi \
  src/tests/schemas/api/v3-openapi-producer.spec.ts \
  src/tests/generated/sentry-scrub-patterns.spec.ts
```

They stay there because the Vitest projects in `vitest.config.ts` select specs
by their location under `src/tests/`, and the CI path filters select the Vitest
job by paths under `src/`.

## Output

The generator produces one self-contained OpenAPI 3.1 spec per API surface:

```
generated/openapi/
├── openapi.v1.json          # v1 routes (frozen — skipped unless --force)
├── openapi.v2.json          # v2 routes
├── openapi.v3.json          # v3 routes
└── openapi.internal.json    # account + colonel + domains + organizations + invite
```

These files are gitignored build artifacts — they are generated on demand and
consumed by the Bump.sh workflow (`.github/workflows/bump-api-docs.yml`).
Each spec is fully self-contained with its own schemas inlined per-operation.

## How it works

1. `otto-routes-parser.ts` auto-discovers and parses all `apps/api/{name}/routes.txt`
2. `schema-scanner.ts` scans Ruby logic classes and models for `SCHEMA` constants (configurable globs)
3. `generate-openapi.ts` joins routes with scanned schemas, derives operationId/summary/tags from handler class names
4. Matched schemas are converted via `z.toJSONSchema()` (Zod v4 native, JSON Schema 2020-12)
5. Output is one OpenAPI 3.1 JSON file per spec target, plus a gap report on stderr

## Terminology: V2/V3 are API versions, not Zod versions

References to "V2" and "V3" throughout this codebase refer to the Onetime Secret
REST API versions (`/api/v2/*`, `/api/v3/*`), not Zod library versions. The project
uses Zod v4 (the npm `zod` package) for all schema definitions across both API versions.

## Schema data flow: Wire → Domain → Documentation

Each V3 schema serves three roles in a single definition:

```typescript
// Wire → Domain → Documentation
//
// 1. VALIDATE: Parse the JSON response from the API
secretResponseSchema.parse(json)       // input:  { created: 1641234567 }
//
// 2. TRANSFORM: Coerce wire values into domain types for Pinia/components
//    ↓ .transform(v => new Date(v * 1000))
//    result: { created: Date }          // output: consumed by stores & components
//
// 3. DOCUMENT: Generate JSON Schema for API consumers
//    z.toJSONSchema(schema, { io: "input" })
//    ↓ documents the input (wire) type, not the output (domain) type
//    result: { "type": "number" }       // OpenAPI spec reflects what the API sends
```

The `io: "input"` parameter is what makes this work. Without it, `z.toJSONSchema()`
defaults to the output type — and `Date` serializes as `{}` (unrepresentable in
JSON Schema). With `io: "input"`, it documents the wire format instead.

| Wire value (input)   | Domain value (output) | JSON Schema type |
|----------------------|----------------------|-----------------|
| `1641234567`         | `Date`               | `number`        |
| `"0"` / `"1"`       | `false` / `true`     | `string`        |
| `"1641234567"`       | `1641234567`         | `string`        |

This means you can safely add `.transform()` to any V3 schema field without breaking
the generated OpenAPI spec. V3 timestamp transforms live in `src/schemas/transforms.ts`
under `transforms.fromNumber.*` (as opposed to V2's `transforms.fromString.*` which
handle string-encoded Redis values).

## Adding schema coverage

Add a `SCHEMA` constant to a Ruby logic class or model:

```ruby
# Logic class (request + response)
SCHEMAS = { response: 'concealData', request: 'concealSecret' }.freeze

# Logic class (response only)
SCHEMAS = { response: 'receipt' }.freeze

# Model class
SCHEMA = 'models/secret'.freeze
```

Each key type validates against its own registry: `response` keys against `responseSchemas` (`src/schemas/api/v3/responses.ts`), `request` keys against `REQUEST_SCHEMA_REGISTRY` (`tools/openapi/generate-openapi.ts`), and `model` keys against `modelSchemas` (`src/schemas/registry.ts`). Run `bin/openapi scan` to verify coverage.

## Adding operation descriptions

Add `@api` tags to Ruby handler class comments to enrich the generated OpenAPI spec with human-readable descriptions. The schema scanner (which already walks every class node via `@ruby/prism`) extracts these tags and passes them through to the generator.

```ruby
# Conceal a secret (create from user-provided value)
#
# @api Store a secret value and receive a one-time share link. The secret
#   is encrypted at rest and can only be retrieved once. Optionally
#   protect with a passphrase or set a shorter TTL.
class ConcealSecret < V2::Logic::Secrets::ConcealSecret
  SCHEMAS = { response: 'concealData', request: 'concealSecret' }.freeze
```

Comments without the `@api` prefix are implementation notes for Ruby developers and are ignored by the scanner. Continuation lines (indented `#   ...`) are joined into the description.

This produces:

```json
{
  "operationId": "v3_concealSecret",
  "summary": "Conceal Secret",
  "description": "Store a secret value and receive a one-time share link. The secret is encrypted at rest and can only be retrieved once. Optionally protect with a passphrase or set a shorter TTL."
}
```

### Tag reference

| Tag | OpenAPI field | Example |
|-----|---------------|---------|
| `@api` | `operation.description` | `@api Store a secret and receive a share link.` |

Only `@api` is supported initially. Additional tags (e.g. `@api-param`, `@api-example`, `@api-since`) may be added as the pipeline matures.

### Design notes

This convention is inspired by [SwaggerYard](https://github.com/livingsocial/swagger_yard) (YARD tags → OpenAPI) and [apiDoc](https://apidocjs.com/) (inline `@api*` annotations → docs), adapted for the non-Rails Prism-based pipeline already in use here. The `@api` prefix was chosen to avoid collision with YARD's `@param`/`@return` namespace, should YARD ever be used for Ruby-side documentation.
