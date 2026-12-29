// src/plugins/core/diagnostics/scrubbers.ts
//
// Dependency-free utilities for scrubbing sensitive data from strings and URLs.
// Extracted from enableDiagnostics.ts to avoid pulling in Sentry/Vue dependencies.
//
// Used by:
// - axios interceptors (breadcrumb scrubbing)
// - Sentry beforeBreadcrumb handler
// - Sentry beforeSend handler

import { scrubSensitivePath } from '@/generated/sentry-scrub-patterns';

/**
 * Legacy fallback pattern for sensitive URL paths.
 *
 * Current approach uses deterministic route metadata (fail-safe, opt-out):
 * - Frontend: src/routes/index.ts route definitions with scrub metadata
 * - Backend: Otto routes with `sensitive=true` annotation, e.g.:
 *   `GET /receipt/:identifier ... sensitive=true`
 *
 * This regex catches paths missed by route-derived patterns:
 * - /secret/, /private/, /receipt/, /incoming/ - core secret paths
 * - /invite/ - invitation tokens
 * - /confirm/ - email confirmation tokens
 * - /link-sso/, /sso-link-confirm/ - tokens that connect an SSO identity to an
 *   account
 *
 * SEPARATORS: a slash may be percent-encoded. A page that sends the visitor to
 * sign in puts its own path in the query (`/signin?redirect=%2Finvite%2F...`),
 * and a redirect that carries that address again encodes it once more
 * (`%252F`). The prefix is one capture group, so the replacement keeps the
 * separators as they came in.
 *
 * VALUE CLASS: `[^/?#\s]+`, not `[a-zA-Z0-9]+`. An invitation token is
 * `SecureRandom.urlsafe_base64(32)` and an email-confirmation token is
 * likewise base64url, so both routinely contain `-` and `_`. An
 * alphanumeric-only class stopped at the first one and left the remainder of
 * the token in the payload -- `/invite/ab-cdef_gh` scrubbed to
 * `/invite/[REDACTED]-cdef_gh`, which is a partial credential, not a redacted
 * one. Stopping at `/`, `?`, `#` and whitespace keeps the match inside a
 * single path segment, so this stays safe to apply to a whole URL (where it
 * must not swallow the query string) and to free text alike.
 *
 * The `(?!:)` guard keeps PARAMETERIZED ROUTE NAMES intact. Sentry transaction
 * names are route templates, not URLs -- `/secret/:secretKey` is the name of a
 * group, not an instance of one. The old alphanumeric class excluded `:`
 * incidentally; a class that stops only at `/?#` and whitespace would swallow
 * `:secretKey` and collapse every parameterized transaction into
 * `/secret/[REDACTED]`, destroying the grouping the transaction name exists to
 * provide. Redacting a template that contains no data is pure signal loss.
 *
 * MIRROR -- the token arms (invite, confirm, link-sso, sso-link-confirm) and the
 * encoded separator are duplicated in AUTH_TOKEN_PATH_PATTERN and
 * PATH_SEPARATOR in lib/onetime/initializers/setup_diagnostics.rb, whose value
 * class `[^/?#]+` is the same modulo the whitespace exclusion JS
 * needs for free text. A Sentry payload can be assembled by either half, so
 * both must cover a shape or neither does;
 * tests/fixtures/sensitive_path_corpus.json is run through both to prove it.
 *
 * @see scrubSensitivePath - generated patterns from route metadata
 * @see src/generated/sentry-scrub-patterns.ts - generated output
 * @internal Exported for testing
 */
export const SENSITIVE_PATH_PATTERN =
  /((?:\/|%(?:25)*2F)(?:secret|private|receipt|incoming|invite|confirm|link-sso|sso-link-confirm)(?:\/|%(?:25)*2F))(?!:)[^/?#\s]+/gi;

/**
 * Fallback pattern for verifiable identifiers appearing in unexpected paths
 * or free text. Matches both the current 62-char base-36 IDs (v0.24) and the
 * legacy 31-char IDs (v0.23). Routers/backend define verifiable identifiers as
 * base-36 (`[0-9a-z]`).
 *
 * Anchoring is asymmetric BY DESIGN:
 *   - The 62-char branch is UNANCHORED so a secret glued to adjacent word
 *     characters (`?ref=<id>abc`, `<id>x`, `load <id>_meta`) is still caught.
 *     A `\b`-anchored 62 branch silently leaked all of those shapes. The
 *     over-redaction risk is minimal: no ops-useful token is >= 62 chars, and
 *     partially redacting a longer blob is fail-safe, not a bug.
 *   - The 31-char branch stays `\b`-anchored and length-exact so ops-useful
 *     values of nearby lengths — trace IDs (32 hex), commit hashes (40 hex) —
 *     survive untouched; an unanchored 31 branch would match inside them.
 *
 * DOCUMENTED DIVERGENCE FROM BACKEND (by design, not drift):
 *   Frontend: /(?:[0-9a-z]{62}|\b[0-9a-z]{31}\b)/gi  (case-INSENSITIVE)
 *   Backend:  /(?:[0-9a-z]{62}|\b[0-9a-z]{31}\b)/    (case-SENSITIVE)
 *     — lib/onetime/initializers/setup_diagnostics.rb IDENTIFIER_TEXT_PATTERN
 *   Anchoring now matches (62 branch unanchored, 31 branch \b-anchored on
 *   both sides); the only remaining divergence is case-sensitivity.
 *
 * The backend stays strict (lowercase-only) because it controls its own
 * identifier generation and wants to avoid redacting mixed-case ops tokens.
 * The frontend is deliberately case-insensitive: it scrubs data from browser
 * URLs/messages of unknown provenance, so it errs toward over-redaction.
 *
 * @internal Exported for testing
 */
export const VERIFIABLE_ID_PATTERN = /(?:[0-9a-z]{62}|\b[0-9a-z]{31}\b)/gi;

/**
 * Query-parameter names whose VALUES carry secrets and must be redacted.
 * Mirrors the backend SENSITIVE_QUERY_PARAMS list.
 *   — lib/onetime/initializers/setup_diagnostics.rb SENSITIVE_QUERY_PARAMS
 *
 * @internal Exported for testing
 */
export const SENSITIVE_QUERY_PARAMS = ['key', 'secret', 'token', 'passphrase'] as const;

/**
 * Pattern for email addresses in free text, query values and URLs.
 *
 * MIRROR — this pattern and its `[EMAIL_REDACTED]` sentinel are duplicated
 * verbatim as EMAIL_PATTERN in
 * lib/onetime/initializers/setup_diagnostics.rb. The two must change
 * TOGETHER, in the same commit: a Sentry payload can be assembled by either
 * half, so a widening applied to only one half still leaks. The only
 * permitted difference is the flags — JS needs `u` to enable `\p{...}` and
 * `g` for replace-all; Ruby needs neither. The source between the delimiters
 * is byte-identical, and tests/fixtures/email_redaction_corpus.json is run
 * through both to prove it.
 *
 * SUPERSET-OF-THE-VALIDATOR INVARIANT: whatever the validator accepts is
 * storable, so every redactor must be at least as wide as the validator
 * (Truemail's REGEX_EMAIL_PATTERN), which allows `\p{L}` on BOTH sides of the
 * `@` and a `\p{L}{2,63}` TLD. The former ASCII-only class matched none of
 * `josé@example.com`, `用户@example.com`, `user@пример.рф` — all storable —
 * so they reached Sentry in the clear. Hence:
 *   - local part: `[\p{L}\p{N}._%+'-]`
 *   - host:       `[\p{L}\p{N}.\p{Pd}]`  (\p{Pd} subsumes ASCII '-'; Truemail
 *                                        admits non-ASCII dashes in a label)
 *   - TLD:        `\p{L}{2,}`            (IDN TLDs: .рф, .онлайн)
 * `\p{N}` is deliberately NOT allowed in the TLD so `1.2@3.4` survives and
 * version/coordinate strings stay readable for operators.
 *
 * `u` is required for `\p{...}`; it also makes the pattern reject the
 * malformed escapes ECMAScript would otherwise tolerate. `g` is load-bearing
 * for `String#replace` (replace-all) — `lastIndex` is reset by `replace`, but
 * any direct `.test()`/`.exec()` in a test must reset it explicitly.
 *
 * No atomic group here (ECMAScript cannot express one), matching the backend:
 * every quantifier is a single pass over a character class with a literal
 * (`@`, `.`) separating it from the next, so the worst case is polynomial,
 * not exponential.
 *
 * @internal Exported for testing
 */
export const EMAIL_PATTERN = /[\p{L}\p{N}._%+'-]+@[\p{L}\p{N}.\p{Pd}]+\.\p{L}{2,}/gu;

/**
 * Scrubs sensitive data from arbitrary strings using regex patterns.
 * Used for exception messages, standalone messages, and other text.
 *
 * Scrubs:
 * - Email addresses -> [EMAIL_REDACTED]
 * - 62-char verifiable IDs -> [REDACTED]
 * - Sensitive path patterns -> /type/[REDACTED]
 *
 * @param text - The string to scrub
 * @returns The scrubbed string with sensitive data replaced
 */
export function scrubSensitiveStrings(text: string): string {
  if (!text || typeof text !== 'string') {
    return text;
  }

  let result = text;

  // Scrub email addresses.
  //
  // Invariant: every sentinel emitted by any pass here must be whitespace
  // -free (matches /^\[[A-Z_]+\]$/). Later passes apply path-scrub patterns
  // using the `[^/\s]+` value class, which stops at any whitespace inside a
  // preceding sentinel. A sentinel like `[EMAIL REDACTED]` (with a literal
  // space) would cause the path regex to split its capture mid-sentinel,
  // producing cosmetically-corrupted output like `[REDACTED] REDACTED]`.
  // The data is still scrubbed, but the sentinels stop composing cleanly.
  // Keep all sentinel tokens square-bracketed, uppercase, underscored.
  result = result.replace(EMAIL_PATTERN, '[EMAIL_REDACTED]');

  // Scrub sensitive path patterns using generated route-derived patterns
  result = scrubSensitivePath(result);

  // Fallback: scrub any remaining sensitive paths not covered by generated patterns
  result = result.replace(SENSITIVE_PATH_PATTERN, '$1[REDACTED]');

  // Scrub verifiable IDs. Ordering invariant: this runs AFTER the path passes.
  // The `2F` of an encoded slash is made of identifier characters, so this
  // pattern can match across the slash into the value. That breaks the slash
  // the path pattern looks for and leaves the end of the value in the text.
  result = result.replace(VERIFIABLE_ID_PATTERN, '[REDACTED]');

  return result;
}

/**
 * Apply generated patterns to the pathname portion of a URL.
 *
 * The generated patterns are unanchored, so applying them directly to a full
 * URL would pull the query string into the capture group — the value class
 * `[^/\s]+` does not stop at `?` or `#`. This function parses the input
 * through `URL` (using a synthetic base for bare paths), scrubs only
 * `parsed.pathname`, and reassembles protocol + host + scrubbed path +
 * search + hash. Query params and fragments are preserved verbatim so they
 * can still drive breadcrumb-level debugging.
 *
 * Note: `scrubSensitiveStrings` intentionally applies the same patterns
 * directly to free-form text, where the whitespace boundary causes any
 * embedded `?foo=bar#frag` suffix to be redacted along with the identifier.
 * That over-scrubbing is a fail-safe, not a bug: a sensitive value leaking
 * into a query string inside an exception message should go away with the
 * rest of the URL.
 */
function extractAndScrubPath(input: string): string {
  try {
    // Use a synthetic base so bare paths (e.g. /api/v1/secret/abc?foo=bar)
    // parse cleanly. The base is discarded when reassembling — we only use
    // its parser. Detect "had host" by checking the raw input for a protocol
    // prefix, since `new URL('/p', 'http://_')` yields host `_` which we must
    // not echo back.
    //
    // Protocol-relative URLs (`//host/path`) are detected alongside
    // fully-qualified URLs so the host is preserved during reassembly.
    // Removing the `startsWith('//')` branch would cause such URLs to
    // silently drop their host. Adding it must also preserve the `//`
    // prefix on output (do not echo back the synthetic `http:` scheme
    // from the base URL).
    //
    // data: URIs (`data:text/plain,foo`) are not a real Sentry breadcrumb
    // input shape and are not accounted for. Under current logic they
    // would have their scheme stripped because the scheme regex requires
    // `://`.
    const isProtocolRelative = input.startsWith('//');
    const isFullURL = /^[a-z][a-z0-9+.-]*:\/\//i.test(input);
    const hadHost = isProtocolRelative || isFullURL;
    const parsed = new URL(input, 'http://_');
    const scrubbedPath = scrubSensitivePath(parsed.pathname);

    // Reassemble the query/fragment from the RAW input, not from
    // `parsed.search`/`parsed.hash`. The URL serializer percent-encodes every
    // non-ASCII byte it round-trips, so `?email=user@пример.рф` comes back as
    // `?email=user@mail.%D0%BF...` — and the later EMAIL_PATTERN pass cannot
    // match a percent-encoded host, so an IDN address rode out to Sentry in
    // the clear. The backend twin (`scrub_url` in setup_diagnostics.rb) gsubs
    // the raw string and has never had this blind spot; slicing the raw suffix
    // is what keeps the two halves agreeing, and it is what this function's
    // contract already claimed ("preserved verbatim").
    const suffixIndex = input.search(/[?#]/);
    const rawSuffix = suffixIndex === -1 ? '' : input.slice(suffixIndex);

    if (!hadHost) return scrubbedPath + rawSuffix;
    const prefix = isProtocolRelative ? '//' : parsed.protocol + '//';
    return prefix + parsed.host + scrubbedPath + rawSuffix;
  } catch {
    // Fallback for genuinely malformed inputs (e.g. control chars that the
    // URL parser rejects even with a base).
    return scrubSensitivePath(input);
  }
}

/**
 * Redacts the VALUES of sensitive query parameters within a raw query string,
 * preserving the parameter names. Operates on a query string (not a full URL),
 * with or without a leading `?` — Sentry stores span `http.query` as
 * `parsedUrl.search`, which INCLUDES the leading `?` (@sentry/core fetch
 * instrumentation), while `scrubUrlQueryParamNames` passes the portion after
 * `?`. A leading `?` is stripped before splitting (so `?token=x` matches the
 * `token` param, not a bogus `?token` name) and preserved in the output so the
 * value round-trips faithfully.
 *
 * Matching is case-insensitive on the parameter NAME only (mirrors the backend
 * `SENSITIVE_QUERY_PARAMS.include?(key.downcase)`). Empty trailing segments are
 * preserved by keeping the raw split, so `a=1&` round-trips.
 *
 * @param query - Raw query string, e.g. `key=abc&foo=bar` or `?key=abc&foo=bar`
 * @returns The query string with sensitive param values replaced by [REDACTED]
 */
export function scrubSensitiveQueryParams(query: string): string;
export function scrubSensitiveQueryParams(query: null | undefined): null | undefined;
export function scrubSensitiveQueryParams(
  query: string | null | undefined
): string | null | undefined {
  if (!query) {
    return query;
  }

  const hasLeadingQuestionMark = query.startsWith('?');
  const bareQuery = hasLeadingQuestionMark ? query.slice(1) : query;

  const sensitive = SENSITIVE_QUERY_PARAMS as readonly string[];
  const scrubbed = bareQuery
    .split('&')
    .map((param) => {
      const eq = param.indexOf('=');
      if (eq === -1) {
        return param;
      }
      const name = param.slice(0, eq);
      if (sensitive.includes(name.toLowerCase())) {
        return `${name}=[REDACTED]`;
      }
      return param;
    })
    .join('&');
  return hasLeadingQuestionMark ? `?${scrubbed}` : scrubbed;
}

/**
 * Scrubs a query string (Sentry span `http.query` data, stored as
 * `parsedUrl.search` WITH its leading `?`): first redacts sensitive param
 * values by name (A1), then applies the sensitive-path, email and verifiable-ID
 * pattern nets to anything remaining. A param value can be a path with a token
 * in it (`?redirect=/invite/<token>`). Distinct from `scrubUrlWithPatterns`,
 * which expects a URL/path, not a query string.
 *
 * @param query - Raw query string, e.g. `?token=abc&email=user@x.com`
 * @returns The scrubbed query string (leading `?` preserved if present)
 */
export function scrubQueryStringValues(query: string): string;
export function scrubQueryStringValues(query: null | undefined): null | undefined;
export function scrubQueryStringValues(
  query: string | null | undefined
): string | null | undefined {
  if (!query) {
    return query;
  }
  let result = scrubSensitiveQueryParams(query);
  // `&` ends the value here, unlike in a whole URL or free text: the input is
  // known to be a query string, so the params after a path stay readable.
  result = result
    .split('&')
    .map((param) => param.replace(SENSITIVE_PATH_PATTERN, '$1[REDACTED]'))
    .join('&');
  // Ordering invariant: the email pass must run BEFORE the identifier pass.
  // An ID-shaped local part (e.g. <62-char-id>@example.com) would otherwise
  // be replaced first, leaving `[REDACTED]@domain` that EMAIL_PATTERN can no
  // longer match — leaking the email domain.
  result = result.replace(EMAIL_PATTERN, '[EMAIL_REDACTED]');
  result = result.replace(VERIFIABLE_ID_PATTERN, '[REDACTED]');
  return result;
}

/**
 * Applies `scrubSensitiveQueryParams` to the query portion of a full URL or
 * bare path, preserving the base and any `#fragment`. String-based (not `URL`)
 * to avoid re-encoding param values and to mirror the backend's manual split.
 */
export function scrubUrlQueryParamNames(url: string): string {
  const qIndex = url.indexOf('?');
  if (qIndex === -1) {
    return url;
  }
  const base = url.slice(0, qIndex);
  const rest = url.slice(qIndex + 1);
  const hashIndex = rest.indexOf('#');
  const query = hashIndex === -1 ? rest : rest.slice(0, hashIndex);
  const fragment = hashIndex === -1 ? '' : rest.slice(hashIndex);
  return `${base}?${scrubSensitiveQueryParams(query)}${fragment}`;
}

/**
 * Scrubs sensitive identifiers from a URL path using regex patterns.
 * Used for HTTP breadcrumbs where we don't have route context.
 *
 * Scrubs:
 * - Known sensitive paths (/secret/, /private/, /receipt/, /incoming/, /invite/, /confirm/,
 *   /link-sso/, /sso-link-confirm/), also with percent-encoded slashes
 * - Sensitive query-param VALUES by name (?key=, ?secret=, ?token=, ?passphrase=)
 * - 62-char and 31-char verifiable IDs
 * - Email addresses in query strings (e.g., ?email=user@example.com)
 *
 * @param url - The URL string to scrub
 * @returns The scrubbed URL with sensitive identifiers replaced by [REDACTED]
 */
export function scrubUrlWithPatterns(url: string): string {
  if (!url || typeof url !== 'string') {
    return url;
  }

  // First pass: scrub using generated route-derived patterns. Patterns are
  // unanchored but applied to `parsed.pathname` via `extractAndScrubPath` so
  // that the capture group never includes the query string or fragment.
  let result = extractAndScrubPath(url);

  // Second pass: fallback for paths not covered by generated patterns
  result = result.replace(SENSITIVE_PATH_PATTERN, '$1[REDACTED]');

  // Third pass: redact sensitive query-param values by name (?token=... etc.)
  result = scrubUrlQueryParamNames(result);

  // Fourth pass: scrub email addresses (e.g., in query params like
  // ?email=user@example.com). Ordering invariant: the email pass must run
  // BEFORE the identifier pass — an ID-shaped local part would otherwise be
  // replaced first, leaving `[REDACTED]@domain` that EMAIL_PATTERN can no
  // longer match.
  result = result.replace(EMAIL_PATTERN, '[EMAIL_REDACTED]');

  // Fifth pass: scrub any remaining 62/31-char verifiable IDs
  result = result.replace(VERIFIABLE_ID_PATTERN, '[REDACTED]');

  return result;
}
