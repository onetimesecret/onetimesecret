// src/tests/utils/url.spec.ts

import { afterEach, describe, expect, it, vi } from 'vitest';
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

    stripQueryParam('key');

    expect(window.location.pathname).toBe('/verify-account');
    expect(window.location.search).toBe('');
  });

  it('keeps the other params and the hash', () => {
    window.history.replaceState(null, '', '/verify-account?key=abc123&redirect=%2Forg%2Fx#top');

    stripQueryParam('key');

    const params = new URLSearchParams(window.location.search);
    expect(params.has('key')).toBe(false);
    expect(params.get('redirect')).toBe('/org/x');
    expect(window.location.hash).toBe('#top');
  });

  it('leaves the history entry alone when the param is absent', () => {
    window.history.replaceState({ kept: true }, '', '/verify-account?redirect=%2Fx');
    const replaceState = vi.spyOn(window.history, 'replaceState');

    stripQueryParam('key');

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

    stripQueryParam('key');

    expect(window.history.state).toEqual({
      current: '/verify-account?redirect=%2Fx',
      position: 3,
    });
  });

  it('keeps history state that carries no path', () => {
    window.history.replaceState({ verified: true }, '', '/signin?auth_notice=x');

    stripQueryParam('auth_notice');

    expect(window.history.state).toEqual({ verified: true });
    expect(window.location.search).toBe('');
  });
});
