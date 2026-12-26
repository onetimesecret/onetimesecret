// src/tests/apps/secret/composables/useShareLinkCopy.spec.ts
//
// Copying a share link from a receipt row: one path for every row. A failed
// copy is shown to the user, a successful one is worded for a status element,
// and the reset timer does not outlive the row.

import { useShareLinkCopy } from '@/apps/secret/composables/useShareLinkCopy';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { captureConsole } from '@tests/utils/appLogs';
import { mount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { defineComponent } from 'vue';

const LINK = 'https://onetimesecret.com/secret/secret-extid-1';

describe('useShareLinkCopy', () => {
  const writeText = vi.fn<(text: string) => Promise<void>>();

  beforeEach(() => {
    writeText.mockReset().mockResolvedValue(undefined);
    vi.stubGlobal('navigator', { clipboard: { writeText } });
  });

  afterEach(() => {
    vi.clearAllTimers();
    vi.useRealTimers();
    vi.unstubAllGlobals();
  });

  function mountHelper() {
    let copy!: ReturnType<typeof useShareLinkCopy>;
    const host = mount(
      defineComponent({
        setup() {
          copy = useShareLinkCopy();
          return () => null;
        },
      }),
      { global: { plugins: [createTestI18n(), createTestingPinia({ createSpy: vi.fn })] } }
    );
    // Exclude unrelated timers from test app startup.
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    return { host, copy, notifications: useNotificationsStore() };
  }

  it('copies the link and words the result for a status element', async () => {
    const { host, copy, notifications } = mountHelper();
    expect(copy.copyStatus.value).toBe('');

    expect(await copy.copyShareLink(LINK)).toBe(true);

    expect(writeText).toHaveBeenCalledExactlyOnceWith(LINK);
    expect(copy.isCopied.value).toBe(true);
    expect(copy.copyStatus.value).toBe('web.COMMON.copied_to_clipboard');
    expect(notifications.show).not.toHaveBeenCalled();

    vi.advanceTimersByTime(2000);
    expect(copy.isCopied.value).toBe(false);
    expect(copy.copyStatus.value).toBe('');
    host.unmount();
  });

  it('shows a message when the browser refuses the copy', async () => {
    const errors = captureConsole('error');
    writeText.mockRejectedValueOnce(new DOMException('denied', 'NotAllowedError'));
    const { host, copy, notifications } = mountHelper();

    expect(await copy.copyShareLink(LINK)).toBe(false);

    expect(notifications.show).toHaveBeenCalledExactlyOnceWith(
      'web.receipt.copy_link_failed',
      'error',
      'top'
    );
    expect(copy.isCopied.value).toBe(false);
    expect(copy.copyStatus.value).toBe('');
    expect(errors).toHaveBeenCalledOnce();
    host.unmount();
  });

  it('shows the same message when there is no clipboard (insecure page)', async () => {
    const errors = captureConsole('error');
    vi.stubGlobal('navigator', {});
    const { host, copy, notifications } = mountHelper();

    expect(await copy.copyShareLink(LINK)).toBe(false);

    expect(notifications.show).toHaveBeenCalledExactlyOnceWith(
      'web.receipt.copy_link_failed',
      'error',
      'top'
    );
    expect(errors).toHaveBeenCalledOnce();
    host.unmount();
  });

  it('dismisses a previous link-copy failure on retry without hiding other errors', async () => {
    const { host, copy, notifications } = mountHelper();
    notifications.$patch({
      isVisible: true,
      severity: 'error',
      message: 'web.receipt.copy_link_failed',
    });
    expect(await copy.copyShareLink(LINK)).toBe(true);
    expect(notifications.hide).toHaveBeenCalledOnce();

    notifications.message = 'Another error';
    expect(await copy.copyShareLink(LINK)).toBe(true);
    expect(notifications.hide).toHaveBeenCalledOnce();
    host.unmount();
  });

  it('keeps one clipboard write in flight per row and allows retry once it settles', async () => {
    let finish!: () => void;
    writeText.mockReturnValueOnce(
      new Promise<void>((resolve) => {
        finish = resolve;
      })
    );
    const { host, copy, notifications } = mountHelper();
    const pending = copy.copyShareLink(LINK);
    expect(await copy.copyShareLink(LINK)).toBe(false);
    expect(writeText).toHaveBeenCalledOnce();
    finish();
    expect(await pending).toBe(true);
    expect(await copy.copyShareLink(LINK)).toBe(true);
    expect(writeText).toHaveBeenCalledTimes(2);
    expect(notifications.show).not.toHaveBeenCalled();
    host.unmount();
  });

  it('leaves no timer behind when the row is removed', async () => {
    const { host, copy } = mountHelper();
    expect(await copy.copyShareLink(LINK)).toBe(true);
    expect(vi.getTimerCount()).toBe(1);

    host.unmount();

    expect(vi.getTimerCount()).toBe(0);
  });
});
