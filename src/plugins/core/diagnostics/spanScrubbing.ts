// src/plugins/core/diagnostics/spanScrubbing.ts
//
// Scrubs the attribute bag (`data`) of a Sentry span.
//
// The same bag reaches Sentry in three places, and all of them go through
// `scrubSpanData`:
//   - child spans of a transaction:  event.spans[].data
//   - the root span of a transaction: event.contexts.trace.data
//   - spans sent without a transaction (INP web vitals), which only the
//     `beforeSendSpan` option sees
//
// Internal to the diagnostics plugin; not re-exported from the public barrel.

import {
  scrubQueryStringValues,
  scrubSensitiveQueryParams,
  scrubSensitiveStrings,
  scrubUrlQueryParamNames,
  scrubUrlWithPatterns,
} from './scrubbers';

/** Attributes that contain a whole URL or path. */
const URL_KEYS: ReadonlySet<string> = new Set(['url', 'http.url', 'url.full']);

/**
 * Route params, as the router instrumentation of @sentry/vue names them: each
 * param is written twice, as `params.<name>` and `url.path.parameter.<name>`.
 */
const ROUTE_PARAM_KEY = /^(?:params|url\.path\.parameter)\./;

/** Query params from the same instrumentation: `query.<name>`, decoded. */
const QUERY_PARAM_KEY = /^query\.(.+)$/s;

const REDACTED = '[REDACTED]';

/**
 * Scrubs text that may contain a URL or a path with a query string, such as
 * `/signin?token=...`. Unlike `scrubUrlWithPatterns` it does not parse the
 * value, so text that is no URL (`month`) comes back as it was.
 */
export function scrubText(text: string): string {
  return scrubUrlQueryParamNames(scrubSensitiveStrings(text));
}

/** Applies `scrub` to a string, or to each string in an array. */
function mapStrings(value: unknown, scrub: (text: string) => string): unknown {
  if (typeof value === 'string') return scrub(value);
  if (Array.isArray(value)) return value.map((item) => mapStrings(item, scrub));
  return value;
}

function scrubAttribute(key: string, value: unknown): unknown {
  // Redacted whatever the route's `sentryScrubParams` says. The attribute does
  // not name its route, and the live URL can already belong to another one (a
  // guard redirect or a later navigation), so an opt-out cannot be matched to
  // it reliably. The page URL of the event still shows opted-out params.
  if (ROUTE_PARAM_KEY.test(key)) {
    return value === '' || value === null || value === undefined ? value : REDACTED;
  }

  const queryName = QUERY_PARAM_KEY.exec(key)?.[1];
  if (queryName !== undefined) {
    // Ask the query-string scrubber about the name, so one list decides.
    const isSensitive = scrubSensitiveQueryParams(`${queryName}=`) !== `${queryName}=`;
    return isSensitive ? REDACTED : mapStrings(value, scrubText);
  }

  if (URL_KEYS.has(key)) return mapStrings(value, scrubUrlWithPatterns);

  // http.query is stored as `parsedUrl.search`, which INCLUDES the leading `?`
  // (@sentry/core fetch instrumentation). The scrubber handles the `?` itself.
  if (key === 'http.query') return mapStrings(value, scrubQueryStringValues);

  // Everything else gets the text net, so an attribute that a later SDK
  // version adds is not sent as it is (today: `transaction`, `lcp.url`, ...).
  return mapStrings(value, scrubText);
}

/**
 * Scrubs every attribute of a span in place.
 *
 * Running it twice gives the same result: a transaction's spans pass through
 * `beforeSendSpan` and then `beforeSendTransaction`.
 */
export function scrubSpanData(data: Record<string, unknown> | undefined): void {
  if (!data) return;
  for (const [key, value] of Object.entries(data)) {
    // `?<anything>` becomes the attribute `query.<anything>`, so a name can
    // contain an email address or an identifier as well as a value can.
    const safeKey = QUERY_PARAM_KEY.test(key) ? scrubSensitiveStrings(key) : key;
    if (safeKey !== key) delete data[key];
    data[safeKey] = scrubAttribute(key, value);
  }
}
