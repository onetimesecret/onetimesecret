// src/tests/shared/components/ui/MarkdownRenderer.spec.ts
//
// The parser is its own chunk, imported on first render. A load that fails
// must leave the source up as plain text and be forgotten, so that the next
// render fetches the chunk again. A chunk import fails in two ways: the
// import rejects, or it resolves without the module (Vite's preload helper
// resolves with undefined when a vite:preloadError handler calls
// preventDefault(); ours does not, see src/utils/preloadError.ts). The second
// is modelled here by a module without the renderer export.

import MarkdownRenderer from '@/shared/components/ui/MarkdownRenderer.vue';
import { captureAppLogs, type AppLogs } from '@/tests/utils/appLogs';
import { failedChunk } from '@/tests/utils/failedChunk';
import { mount, type VueWrapper } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: (key: string) => key }),
}));

/** The chunk the component imports on first render. Mocked per test with vi.doMock. */
const CHUNK = '@/shared/utils/markdown';

// The chunk import settles over several turns of the event loop in vitest, so
// each outcome is awaited rather than flushed. The real module (markdown-it,
// highlight.js, DOMPurify) can take more than vi.waitFor's default second to
// evaluate when the suite runs many files at once; the wait returns as soon as
// the outcome is on screen, so a long limit costs nothing in the normal case.
const SETTLE_MS = 15_000;
// Each test waits for the chunk at most twice; its own limit must cover that.
const TEST_MS = 2 * SETTLE_MS + 5_000;

const renderedHtml = (wrapper: VueWrapper) =>
  vi.waitFor(
    () => {
      const rendered = wrapper.find('[data-testid="markdown-rendered"]');
      expect(rendered.exists()).toBe(true);
      return rendered.html();
    },
    { timeout: SETTLE_MS }
  );

const fallbackText = (wrapper: VueWrapper) =>
  vi.waitFor(
    () => {
      const fallback = wrapper.find('[data-testid="markdown-fallback"]');
      expect(fallback.exists()).toBe(true);
      return fallback.text();
    },
    { timeout: SETTLE_MS }
  );

describe('MarkdownRenderer', () => {
  let logs: AppLogs;

  beforeEach(() => {
    logs = captureAppLogs();
  });

  afterEach(() => {
    vi.doUnmock(CHUNK);
  });

  it(
    'renders once the chunk has loaded',
    async () => {
      const wrapper = mount(MarkdownRenderer, { props: { source: 'hello' } });

      expect(await renderedHtml(wrapper)).toContain('<p>hello</p>');
      expect(logs.error).not.toHaveBeenCalled();
    },
    TEST_MS
  );

  it(
    'makes room for the widest ordered marker as the preview changes',
    async () => {
      const wrapper = mount(MarkdownRenderer, { props: { source: '12. Paper\n13. Card' } });
      await renderedHtml(wrapper);
      const list = () => wrapper.get('ol').element;
      expect(list().style.paddingInlineStart).toBe('');

      await wrapper.setProps({ source: '999999. Paper\n1. Card' });
      await vi.waitFor(() => expect(list().start).toBe(999999));
      // Native numbering takes the second item to seven digits. Leave
      // another two characters for the period and space after the number.
      expect(list().style.paddingInlineStart).toBe('9ch');
    },
    TEST_MS
  );

  it.each(['open', 'closed'])(
    'keeps the page when the Markdown chunk fails with the preview %s',
    async (state) => {
      const reload = vi.fn();
      const fail = failedChunk(reload);
      const started = vi.fn();
      let release!: () => void;
      const pending = new Promise<void>((resolve) => (release = resolve));
      vi.doMock(CHUNK, async () => {
        started();
        await pending;
        return fail();
      });

      const wrapper = mount(MarkdownRenderer, { props: { source: 'first' } });
      await vi.waitFor(() => expect(started).toHaveBeenCalled(), { timeout: SETTLE_MS });
      // Submitting with Stay on page closes the preview. The next draft
      // can have a recipient but no message when Vite reports the failure.
      if (state === 'closed') wrapper.unmount();
      release();
      await vi.dynamicImportSettled();

      expect(reload).not.toHaveBeenCalled();
      if (state === 'open') {
        expect(await fallbackText(wrapper)).toBe('first');
        wrapper.unmount();
      } else {
        expect(logs.error).not.toHaveBeenCalled();
      }

      // An unrelated load can still recover once the import settles.
      await expect(fail()).rejects.toThrow();
      expect(reload).toHaveBeenCalledTimes(1);
    },
    TEST_MS
  );

  it.each([
    [
      'rejects',
      () => {
        throw new Error('chunk failed');
      },
    ],
    ['resolves without the renderer', () => ({})],
  ])(
    'shows the source as plain text when the chunk import %s, and fetches again on the next render',
    async (_, outcome: () => Record<string, unknown>) => {
      vi.doMock(CHUNK, outcome);
      const wrapper = mount(MarkdownRenderer, { props: { source: 'first' } });

      expect(await fallbackText(wrapper)).toBe('first');
      expect(logs.error).toHaveBeenCalledTimes(1);

      // The chunk is reachable again: the next render has to import it anew
      // rather than reuse the failed load.
      vi.doUnmock(CHUNK);
      await wrapper.setProps({ source: 'second' });

      expect(await renderedHtml(wrapper)).toContain('<p>second</p>');
    },
    TEST_MS
  );
});
