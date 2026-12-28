// src/tests/plugins/core/diagnostics/spanScrubbing.spec.ts
//
// Span attributes on their way to Sentry. The first half runs the REAL SDK
// (client, Vue router instrumentation, transport) and reads the envelopes, so
// it also fails if an SDK upgrade moves an attribute somewhere the scrubbers do
// not look. beforeSend.spec.ts covers the handlers with the SDK mocked.

import { createDiagnostics } from '@/plugins/core/enableDiagnostics';
import { scrubSpanData } from '@/plugins/core/diagnostics/spanScrubbing';
import type { DiagnosticsConfig } from '@/types/diagnostics';
import {
  createTransport,
  getActiveSpan,
  getClient,
  getRootSpan,
  startInactiveSpan,
} from '@sentry/core';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { createMemoryHistory, createRouter, type Router } from 'vue-router';

vi.mock('@/services/bootstrap.service', () => ({
  getBootstrapValue: vi.fn().mockReturnValue(null),
}));

// Short enough that the identifier pattern does not catch it by shape.
const TOKEN = 'tok-Ab_12';
const component = { template: '<div />' };

describe('span attributes sent by the SDK', () => {
  let sent: string[];
  let router: Router;

  beforeEach(() => {
    sent = [];
    router = createRouter({
      history: createMemoryHistory(),
      routes: [
        { path: '/', name: 'Home', component },
        { path: '/reset', name: 'Reset', component },
        { path: '/thing/:token', name: 'Thing', component },
        {
          path: '/open/:slug',
          name: 'Open',
          component,
          meta: { sentryScrubParams: false },
        },
        { path: '/bounced/:token', name: 'Bounced', component, beforeEnter: () => '/' },
      ],
    });
    const config = {
      sentry: {
        dsn: 'https://key@sentry.invalid/123',
        tracesSampleRate: 1,
        transport: (options: Parameters<typeof createTransport>[0]) =>
          createTransport(options, async (request) => {
            sent.push(String(request.body));
            return { statusCode: 200 };
          }),
      },
    } as unknown as NonNullable<DiagnosticsConfig>;
    createDiagnostics({ host: 'example.com', config, router });
  });

  afterEach(async () => {
    await getClient()?.close();
  });

  /** Ends the running transaction and returns the transactions sent so far. */
  async function transactions() {
    const active = getActiveSpan();
    if (active) getRootSpan(active).end();
    await getClient()?.flush();
    return sent
      .flatMap((body) => body.split('\n'))
      .map((line) => JSON.parse(line))
      .filter((item) => item.type === 'transaction' && item.contexts);
  }

  it('sends no route param or sensitive query param of a page load', async () => {
    await router.push(`/thing/${TOKEN}?key=${TOKEN}&interval=month`);
    const [event] = await transactions();

    expect(event.contexts.trace.op).toBe('pageload');
    expect(event.contexts.trace.data).toMatchObject({
      'params.token': '[REDACTED]',
      'url.path.parameter.token': '[REDACTED]',
      'query.key': '[REDACTED]',
      'query.interval': 'month',
    });
    expect(sent.join('\n')).not.toContain(TOKEN);
  });

  it('sends no route param of a later navigation', async () => {
    await router.push('/');
    await transactions();
    await router.push(`/thing/${TOKEN}`);
    const navigation = (await transactions()).at(-1);

    expect(navigation.contexts.trace.op).toBe('navigation');
    expect(navigation.contexts.trace.data['params.token']).toBe('[REDACTED]');
    expect(sent.join('\n')).not.toContain(TOKEN);
  });

  it('sends no route param of a navigation that a guard redirects', async () => {
    await router.push('/');
    await transactions();
    await router.push(`/bounced/${TOKEN}`);
    await transactions();

    expect(sent.join('\n')).toContain('"params.token":"[REDACTED]"');
    expect(sent.join('\n')).not.toContain(TOKEN);
  });

  it('redacts the attributes of a route that opts out of param scrubbing', async () => {
    await router.push('/open/pricing');
    const [event] = await transactions();

    expect(event.contexts.trace.data['params.slug']).toBe('[REDACTED]');
  });

  // A browser names these spans after the navigation timing entry, which is the
  // URL of the document. jsdom has no such entry, so the test adds the spans.
  it.each([
    [`/reset?key=${TOKEN}`, '/reset?key=[REDACTED]'],
    [`/thing/${TOKEN}?interval=month`, '/thing/[REDACTED]?interval=month'],
    ['/open/pricing', '/open/pricing'],
  ])('scrubs the page URL that names a page load span: %s', async (path, expected) => {
    await router.push('/');
    startInactiveSpan({
      name: `https://example.com${path}`,
      op: 'browser.request',
    }).end();
    const [event] = await transactions();

    expect(event.spans[0].description).toBe(`https://example.com${expected}`);
    expect(sent.join('\n')).not.toContain(TOKEN);
  });

  it('scrubs query params in a request description and leaves its method', async () => {
    await router.push('/');
    startInactiveSpan({ name: `GET /api/thing?token=${TOKEN}`, op: 'http.client' }).end();
    const [event] = await transactions();

    expect(event.spans[0].description).toBe('GET /api/thing?token=[REDACTED]');
  });

  it('scrubs a span that is sent without a transaction', async () => {
    startInactiveSpan({
      name: 'body > button',
      attributes: { transaction: `/invite/${TOKEN}`, 'sentry.op': 'ui.interaction.click' },
      experimental: { standalone: true },
    }).end();
    await getClient()?.flush();

    expect(sent.join('\n')).toContain('/invite/[REDACTED]');
    expect(sent.join('\n')).not.toContain(TOKEN);
  });
});

describe('scrubSpanData', () => {
  function scrubbed(data: Record<string, unknown>) {
    scrubSpanData(data);
    return data;
  }

  it('redacts repeatable route params and leaves an absent optional one', () => {
    expect(scrubbed({ 'params.path': ['a', 'b'], 'params.tab': '' })).toEqual({
      'params.path': '[REDACTED]',
      'params.tab': '',
    });
  });

  it('matches sensitive query names in any case and scrubs repeated values', () => {
    expect(
      scrubbed({ 'query.Token': 'abc', 'query.key': ['a', 'b'], 'query.email': ['u@example.com'] })
    ).toEqual({
      'query.Token': '[REDACTED]',
      'query.key': '[REDACTED]',
      'query.email': ['[EMAIL_REDACTED]'],
    });
  });

  it('scrubs a path with its own query inside a query param', () => {
    expect(scrubbed({ 'query.redirect': `/invite/${TOKEN}?token=${TOKEN}&x=1` })).toEqual({
      'query.redirect': '/invite/[REDACTED]?token=[REDACTED]&x=1',
    });
  });

  it('scrubs an identifier used as a query param name', () => {
    const id = 'a'.repeat(62);
    expect(Object.keys(scrubbed({ [`query.${id}`]: '1' }))).toEqual(['query.[REDACTED]']);
  });

  it('applies the text net to attributes it does not know', () => {
    expect(
      scrubbed({
        'lcp.url': `https://example.com/secret/${TOKEN}`,
        'sentry.op': 'pageload',
        'sentry.sample_rate': 1,
      })
    ).toEqual({
      'lcp.url': 'https://example.com/secret/[REDACTED]',
      'sentry.op': 'pageload',
      'sentry.sample_rate': 1,
    });
  });

  it('gives the same result when it runs twice', () => {
    const once = scrubbed({
      'params.token': TOKEN,
      'query.key': 'k',
      'query.redirect': `/invite/${TOKEN}`,
      'http.url': `https://example.com/api/v2/secret/${TOKEN}?key=k`,
      'http.query': '?key=k&email=u@example.com',
    });
    expect(scrubbed({ ...once })).toEqual(once);
    expect(JSON.stringify(once)).not.toContain(TOKEN);
  });
});
