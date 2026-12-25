// src/tests/utils/url.spec.ts

import { afterEach, describe, expect, it, vi } from 'vitest';
import { createMemoryHistory, createRouter, createWebHistory } from 'vue-router';
import { isExternalUrl, stripQueryParam } from '@/utils/url';

describe('isExternalUrl', () => {
  it.each([
    ['https://example.com/help', true],
    ['HTTP://example.com', true],
    ['/help', false],
    ['mailto:someone@example.com', false],
  ])('%s → %s', (url, expected) => {
    expect(isExternalUrl(url)).toBe(expected);
  });
});

describe('stripQueryParam', () => {
  afterEach(() => {
    vi.restoreAllMocks();
    window.history.replaceState(null, '', '/');
  });

  it('removes the named param from the address bar', () => {
    window.history.replaceState(null, '', '/verify-account?key=abc123');

    stripQueryParam('key', createMemoryHistory());

    expect(window.location.pathname).toBe('/verify-account');
    expect(window.location.search).toBe('');
  });

  it('keeps the other params and the hash', () => {
    window.history.replaceState(null, '', '/verify-account?key=abc123&redirect=%2Forg%2Fx#top');

    stripQueryParam('key', createMemoryHistory());

    const params = new URLSearchParams(window.location.search);
    expect(params.has('key')).toBe(false);
    expect(params.get('redirect')).toBe('/org/x');
    expect(window.location.hash).toBe('#top');
  });

  it('leaves the history entry alone when the param is absent', () => {
    window.history.replaceState({ kept: true }, '', '/verify-account?redirect=%2Fx');
    const replaceState = vi.spyOn(window.history, 'replaceState');

    stripQueryParam('key', createMemoryHistory());

    expect(replaceState).not.toHaveBeenCalled();
    expect(window.location.search).toBe('?redirect=%2Fx');
  });

  // Vue Router writes state.current back as the entry's URL when it saves the
  // entry on the next push. A copy left there would put the param back.
  it('removes the param from the path Vue Router keeps in history state', () => {
    window.history.replaceState(
      { current: '/verify-account?key=abc123&redirect=%2Fx', position: 3 },
      '',
      '/verify-account?key=abc123&redirect=%2Fx'
    );

    stripQueryParam('key', createMemoryHistory());

    expect(window.history.state).toEqual({
      current: '/verify-account?redirect=%2Fx',
      position: 3,
    });
  });

  // G06-V2-1. The router's history keeps a copy of the current location and,
  // on a push, writes it into the new entry's state as `back`. Rewriting the
  // address bar alone left that copy as it was, so a key the page had taken
  // out of the address bar came back in the history state of the next page.
  describe('with the history the router runs on', () => {
    const page = { template: '<div />' };
    const routes = [
      { path: '/verify-account', component: page },
      { path: '/signin', component: page },
    ];
    const popped = () =>
      new Promise<void>((resolve) => {
        window.addEventListener('popstate', () => resolve(), { once: true });
      });

    it.each([
      ['', '/verify-account?key=abc123&redirect=%2Fx#top', '/verify-account?redirect=%2Fx#top'],
      ['/embedded/', '/verify-account?key=abc123', '/verify-account'],
    ])('keeps the param out of the next entry (base "%s")', async (base, landing, cleaned) => {
      const history = createWebHistory(base || undefined);
      const router = createRouter({ history, routes });
      try {
        await router.push(landing);

        stripQueryParam('key', history);

        expect(history.location).toBe(cleaned);
        expect(window.location.href).not.toContain('abc123');
        expect(JSON.stringify(window.history.state)).not.toContain('abc123');

        await router.push('/signin');

        expect(window.history.state.back).toBe(cleaned);
        expect(JSON.stringify(window.history.state)).not.toContain('abc123');

        const back = popped();
        router.back();
        await back;
        expect(`${window.location.pathname}${window.location.search}${window.location.hash}`).toBe(
          `${base.replace(/\/$/, '')}${cleaned}`
        );
        expect(JSON.stringify(window.history.state)).not.toContain('abc123');
      } finally {
        history.destroy();
      }
    });

    it('leaves the route object as it is, so the view is not remounted', async () => {
      const history = createWebHistory();
      const router = createRouter({ history, routes });
      try {
        await router.push('/verify-account?key=abc123');
        const before = router.currentRoute.value;

        stripQueryParam('key', history);

        expect(router.currentRoute.value).toBe(before);
        expect(router.currentRoute.value.query.key).toBe('abc123');
      } finally {
        history.destroy();
      }
    });

    it('keeps other entries of the history state', async () => {
      const history = createWebHistory();
      const router = createRouter({ history, routes });
      try {
        await router.push('/signin?auth_notice=x');
        window.history.replaceState({ ...window.history.state, verified: true }, '');

        stripQueryParam('auth_notice', history);

        expect(window.history.state).toMatchObject({ current: '/signin', verified: true });
      } finally {
        history.destroy();
      }
    });

    it('does not write to a history whose location has no such param', async () => {
      const history = createWebHistory();
      const router = createRouter({ history, routes });
      try {
        await router.push('/verify-account?redirect=%2Fx');
        const replace = vi.spyOn(history, 'replace');

        stripQueryParam('key', history);

        expect(replace).not.toHaveBeenCalled();
        expect(history.location).toBe('/verify-account?redirect=%2Fx');
      } finally {
        history.destroy();
      }
    });
  });

  it('keeps history state that carries no path', () => {
    window.history.replaceState({ verified: true }, '', '/signin?auth_notice=x');

    stripQueryParam('auth_notice', createMemoryHistory());

    expect(window.history.state).toEqual({ verified: true });
    expect(window.location.search).toBe('');
  });
});
