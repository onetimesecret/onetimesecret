// Both recipient screens use the real clipboard helper against synthetic writes.
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import Branded from '@/apps/secret/components/branded/SecretDisplayCase.vue';
import Canonical from '@/apps/secret/components/canonical/SecretDisplayCase.vue';
import { createI18nInstance } from '@/i18n';
import { SecretDisplayType } from '@/schemas/contracts/secret';
import { mockSecretRecord } from '@tests/fixtures/receipt.fixture';
import { createTestI18n, setupTestPinia } from '@tests/setup';
import { captureConsole } from '@tests/utils/appLogs';

enableAutoUnmount(afterEach);

const value = 'Synthetic selection';
const markdown = 'A **sample**\n\nSecond paragraph';
const copied = 'web.secrets.secret_content_copied_to_clipboard';
const failed = 'web.secrets.copy_content_manually';
const writeText = vi.fn<(text: string) => Promise<void>>();
let setup: Awaited<ReturnType<typeof setupTestPinia>>;

beforeEach(async () => {
  writeText.mockReset().mockResolvedValue(undefined);
  vi.stubGlobal('navigator', { clipboard: { writeText } });
  vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new Error('Unexpected fetch')));
  setup = await setupTestPinia({ mountApp: false, mockAxios: true });
  setup.axiosMock?.onAny().reply(503, {});
});

afterEach(() => {
  // The old handlers appended temporary status nodes outside their components.
  document.querySelectorAll('body > [role="status"]').forEach(node => node.remove());
  expect(setup.axiosMock?.history.get).toHaveLength(0);
  expect(setup.axiosMock?.history.post).toHaveLength(0);
  expect(globalThis.fetch).not.toHaveBeenCalled();
  setup.axiosMock?.reset();
  vi.unstubAllGlobals();
});

function messages() {
  return Array.from(document.querySelectorAll('[role="status"]'), el => el.textContent?.trim());
}

describe.each(['canonical', 'branded'])('%s recipient copy status', layout => {
  function display(locale?: ReturnType<typeof createI18nInstance>, showMarkdown = false) {
    const props = {
      record: {
        ...mockSecretRecord,
        display_type: showMarkdown ? SecretDisplayType.MARKDOWN : SecretDisplayType.TEXT,
        secret_value: showMarkdown ? markdown : value,
      },
      details: null,
    };
    const global = {
      plugins: [setup.pinia, locale?.instance ?? createTestI18n()],
      provide: { api: setup.api },
      stubs: { NeedHelpModal: true, OIcon: true, RouterLink: true },
    };
    const page = layout === 'branded'
      ? mount(Branded, { props: { ...props, domainId: 'synthetic' }, global, attachTo: document.body })
      : mount(Canonical, { props, global, attachTo: document.body });
    // The copy button is the one that reports a write in progress.
    const button = page.get('button[title][aria-busy]');
    const label = () => button.get('span').text();
    const click = async () => {
      await button.trigger('click');
      await flushPromises();
    };
    return { page, button, label, click };
  }

  it('lets the message set the reading direction of the selectable text', () => {
    const { page } = display();
    expect(page.get('[data-testid="secret-content"]').attributes('dir')).toBe('auto');
  });

  it('shows the copy action before the first write', () => {
    const { button, label } = display();
    expect(button.attributes('title')).toBe('web.LABELS.copy_to_clipboard');
    expect(label()).toBe('web.LABELS.copy_to_clipboard');
    expect(messages()).not.toContain(copied);
  });

  // Copying is an action, not a setting that stays on: the button is not a
  // toggle, and its accessible name is the text a sighted person reads on it.
  it('is a plain button named by its visible text', async () => {
    const { button, label, click } = display();
    const name = () => button.attributes('aria-label') ?? label();
    expect(button.attributes('aria-pressed')).toBeUndefined();
    expect(name()).toBe(label());
    await click();
    expect(label()).toBe('web.STATUS.copied');
    expect(button.attributes('aria-pressed')).toBeUndefined();
    expect(name()).toBe(label());
  });

  it('announces a successful write and clears that state on a denied retry', async () => {
    const errors = captureConsole('error');
    const { button, label, click } = display();
    await click();
    expect(writeText).toHaveBeenCalledExactlyOnceWith(value);
    expect(messages()).toContain(copied);
    expect(button.attributes('title')).toBe('web.STATUS.copied');
    expect(label()).toBe('web.STATUS.copied');
    writeText.mockRejectedValueOnce(new Error('Denied'));
    await click();
    expect(errors).toHaveBeenCalledOnce();
    expect(messages()).not.toContain(copied);
    expect(messages()).toContain(failed);
    expect(button.attributes('title')).toBe('web.LABELS.copy_to_clipboard');
    expect(label()).toBe('web.LABELS.copy_to_clipboard');
  });

  it.each(['denied', 'unavailable'])('offers manual copy when %s', async mode => {
    const errors = captureConsole('error');
    if (mode === 'unavailable') vi.stubGlobal('navigator', {});
    else writeText.mockRejectedValueOnce(new Error('Denied'));
    const { page, label, click } = display();
    const scroll = vi.fn();
    page.get('[role="status"]').element.scrollIntoView = scroll;
    await click();
    expect(scroll).toHaveBeenCalledExactlyOnceWith({ block: 'nearest', inline: 'nearest' });
    expect(errors).toHaveBeenCalledOnce();
    expect(writeText).toHaveBeenCalledTimes(mode === 'denied' ? 1 : 0);
    expect(messages()).not.toContain(copied);
    expect(messages()).toContain(failed);
    expect(page.get('[role="status"]').classes()).not.toContain('sr-only');
    expect(label()).toBe('web.LABELS.copy_to_clipboard');
    if (mode === 'denied') {
      await click();
      expect(messages()).not.toContain(failed);
      expect(messages()).toContain(copied);
      expect(scroll).toHaveBeenCalledOnce();
    }
  });

  it.each(['plain', 'markdown'])(
    'updates the %s description after a denied copy and a successful retry',
    async (kind) => {
      const errors = captureConsole('error');
      const markdownMode = kind === 'markdown';
      const { page, click } = display(undefined, markdownMode);
      const text = '[data-testid="secret-content"]';
      const content = page.get(markdownMode ? '[data-testid="secret-content-markdown"]' : text);
      const prompt = 'web.COMMON.press_copy_button_below';
      const description = (element: Element) =>
        document.getElementById(element.getAttribute('aria-describedby') ?? '');
      const expectDefault = (element: Element) => {
        if (layout === 'canonical') {
          expect(description(element)?.textContent?.trim()).toBe(prompt);
        } else {
          expect(element.hasAttribute('aria-describedby')).toBe(false);
        }
      };
      expectDefault(content.element);
      writeText.mockRejectedValueOnce(new Error('Denied'));
      await click();
      expect(errors).toHaveBeenCalledOnce();

      const status = page.get('button[aria-busy] + [role="status"]');
      expect(page.text()).not.toContain(prompt);
      expect(status.text()).toContain(markdownMode ? 'web.secrets.copy_markdown_manually' : failed);
      expect(description(content.element)).toBe(status.element);
      if (markdownMode) {
        await page.get('[data-testid="secret-markdown-view-source"]').trigger('click');
      }
      expect(description(page.get(text).element)).toBe(status.element);

      await click();
      expect(status.text()).toBe(copied);
      expectDefault(page.get(text).element);
    }
  );

  it('does not scroll back when the reader moved during the write', async () => {
    const errors = captureConsole('error');
    const { page, click } = display();
    const scroll = vi.fn();
    page.get('[role="status"]').element.scrollIntoView = scroll;
    let deny!: () => void;
    writeText.mockReturnValueOnce(
      new Promise<void>((_, reject) => {
        deny = () => reject(new Error('Denied'));
      })
    );

    await click();
    vi.stubGlobal('scrollY', window.scrollY + 100);
    deny();
    await flushPromises();

    expect(errors).toHaveBeenCalledOnce();
    expect(messages()).toContain(failed);
    expect(scroll).not.toHaveBeenCalled();
  });

  it('does not announce a late success after leaving the page', async () => {
    let finish!: () => void;
    writeText.mockReturnValueOnce(new Promise<void>(resolve => { finish = resolve; }));
    const { page, click } = display();
    await click();
    expect(messages()).not.toContain(copied);
    page.unmount();
    finish();
    await flushPromises();
    expect(messages()).not.toContain(copied);
  });

  it('exposes one pending write and accepts a retry after rejection', async () => {
    const errors = captureConsole('error');
    let deny!: () => void;
    writeText.mockReturnValueOnce(new Promise<void>((_, reject) => {
      deny = () => reject(new Error('Denied'));
    }));
    const { button, click } = display();
    await click();
    await click();
    expect(writeText).toHaveBeenCalledExactlyOnceWith(value);
    expect(button.attributes('aria-busy')).toBe('true');
    expect(button.attributes('aria-disabled')).toBe('true');
    deny();
    await flushPromises();
    expect(errors).toHaveBeenCalledOnce();
    expect(messages()).toContain(failed);
    expect(button.attributes('aria-busy')).toBe('false');
    expect(button.attributes('aria-disabled')).toBe('false');
    await click();
    expect(writeText).toHaveBeenCalledTimes(2);
    expect(messages()).toContain(copied);
  });

  async function compiledLocale(code: string) {
    const locale = createI18nInstance();
    // The second locale exercises fallback for missing messages.
    locale.composer.missingWarn = false;
    locale.composer.fallbackWarn = false;
    expect(await locale.setLocale(code)).toBe(true);
    return locale;
  }

  it.each(['en', 'de'])('renders compiled plain-text guidance in %s', async code => {
    const errors = captureConsole('error');
    const locale = await compiledLocale(code);
    const { page, click } = display(locale);
    writeText.mockRejectedValueOnce(new Error('Denied'));
    await click();
    expect(errors).toHaveBeenCalledOnce();
    const text = page.get('[role="status"]').text();
    expect(text).not.toContain('web.secrets.');
    if (code === 'en' || !locale.composer.te(failed, code)) {
      expect(text).toBe('Could not copy. Select and copy the text manually.');
    }
  });

  it.each(['en', 'de'])('names the Source control for raw Markdown in %s', async code => {
    const errors = captureConsole('error');
    const locale = await compiledLocale(code);
    const { page, click } = display(locale, true);
    const source = page.get('[data-testid="secret-markdown-view-source"]');
    const rendered = page.get('[data-testid="secret-content-markdown"]');
    await vi.waitFor(() => expect(rendered.text()).toContain('sample'));
    expect(rendered.text()).not.toContain('**sample**');
    const scroll = vi.fn();
    page.get('[role="status"]').element.scrollIntoView = scroll;
    let deny!: () => void;
    writeText.mockReturnValueOnce(new Promise<void>((_, reject) => {
      deny = () => reject(new Error('Denied'));
    }));
    await click();
    expect(writeText).toHaveBeenCalledExactlyOnceWith(markdown);
    (source.element as HTMLButtonElement).focus();
    deny();
    await flushPromises();
    expect(document.activeElement).toBe(source.element);
    expect(scroll).not.toHaveBeenCalled();
    expect(source.attributes('aria-pressed')).toBe('false');
    const status = page.get('[role="status"]');
    expect(status.text()).toContain(source.text());
    expect(status.text()).not.toContain('web.secrets.');
    if (code === 'en' || !locale.composer.te('web.secrets.copy_markdown_manually', code)) {
      expect(status.text()).toBe(
        'Could not copy. Select and copy the original Markdown in ' + source.text() + ' view.'
      );
    }
    await source.trigger('click');
    const textarea = page.get('[data-testid="secret-content"]').element as HTMLTextAreaElement;
    expect(textarea.value).toBe(markdown);
    expect(textarea.readOnly).toBe(true);
    writeText.mockRejectedValueOnce(new Error('Denied'));
    await click();
    expect(errors).toHaveBeenCalledTimes(2);
    expect(writeText).toHaveBeenNthCalledWith(2, markdown);
    expect(scroll).toHaveBeenCalledOnce();
    expect(status.text()).toContain(source.text());
    await click();
    expect(writeText).toHaveBeenNthCalledWith(3, markdown);
    expect(status.text()).toBe(locale.composer.t(copied));
  });
});
