# Onetime Secret — Documentation

Reference documentation for developing, operating, and understanding Onetime
Secret. Start with the section that matches your task.

Naming and structure conventions for this tree are recorded in
[`.gitignore`](./.gitignore).

## Sections

| Section                                                        | What's inside                                                                                      |
| -------------------------------------------------------------- | -------------------------------------------------------------------------------------------------- |
| [architecture/](./architecture/README.md)                      | System design, the layered frontend/backend model, and [decision records (ADRs)](./adr/README.md). |
| [authentication/](./authentication/README.md)                  | Auth modes (simple vs full), per-install and per-domain SSO, WebAuthn, OmniAuth testing.           |
| [authorizations/](./authorizations/membership-entitlements.md) | Organization membership entitlements and role-intersected capabilities.                            |
| [REST API](./architecture/rest-api.md)                         | Version selection, authentication and the [endpoint reference](https://api.onetimesecret.com).    |
| [product/](./product/README.md)                                | Secret lifecycle, invites, branding, switcher visibility and workspace terminology.                |
| [development/](./development/README.md)                        | Local setup, i18n workflows, testing, isolated environments, accessibility.                        |
| [runbooks/](./runbooks/README.md)                              | Operational procedures for diagnosing and resolving specific production conditions.                |
| [specs/](./specs/README.md)                                    | Durable specifications and information-flow models for discrete features.                          |
| [test-plans/](./test-plans/README.md)                          | Intent-based, LLM-optimized test specifications and QA plans.                                      |
| [branding-screenshots/](./branding-screenshots/README.md)      | Visual verification captures for the branding system.                                              |
| [operations/](./operations/)                                   | Administration, domain policies, network isolation and proxy diagnostics.                          |
| [deployment/](./deployment/trusted-proxies.md)                  | Trusted proxy configuration.                                                                     |

## Conventions

- **Filenames:** lowercase with hyphens (`custom-mail-sender.md`). ADRs are
  numbered (`adr-012-...`).
- Add a `README.md` when a section needs an index so readers can navigate it
  directly in the repository.
- **Point to the source of truth; don't restate it.** When behaviour is defined
  in code, config, or an ADR, link there rather than duplicating detail that
  will drift.
- **Prefer durable references.** Cite symbols, methods, and config keys rather
  than file line numbers or branch names, which go stale quickly.
