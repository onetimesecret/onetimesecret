// Late clipboard settlement must not start new UI work after unmount.
import { mount } from '@vue/test-utils';
import { defineComponent } from 'vue';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { useClipboard } from '@/shared/composables/useClipboard';
import { captureConsole } from '@tests/utils/appLogs';

describe('clipboard write lifecycle', () => {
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
    let clipboard!: ReturnType<typeof useClipboard>;
    const host = mount(defineComponent({
      setup() {
        clipboard = useClipboard();
        return () => null;
      },
    }));
    // Exclude unrelated timers from test app startup.
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    return { host, clipboard };
  }

  it('returns the late write result without arming a timer for the departed view', async () => {
    let finish!: () => void;
    writeText.mockReturnValueOnce(new Promise<void>(resolve => { finish = resolve; }));
    const { host, clipboard } = mountHelper();
    const result = clipboard.copyToClipboard('synthetic');
    expect(writeText).toHaveBeenCalledExactlyOnceWith('synthetic');
    host.unmount();
    expect(vi.getTimerCount()).toBe(0);
    finish();
    expect(await result).toBe(true);
    expect(vi.getTimerCount()).toBe(0);
    expect(clipboard.isCopied.value).toBe(false);
  });

  it('still resets an active success after two seconds', async () => {
    const { host, clipboard } = mountHelper();
    expect(await clipboard.copyToClipboard('synthetic')).toBe(true);
    expect(vi.getTimerCount()).toBe(1);
    vi.advanceTimersByTime(1999);
    expect(clipboard.isCopied.value).toBe(true);
    vi.advanceTimersByTime(1);
    expect(clipboard.isCopied.value).toBe(false);
    expect(vi.getTimerCount()).toBe(0);
    host.unmount();
  });

  it('clears a pending reset on unmount', async () => {
    const { host, clipboard } = mountHelper();
    expect(await clipboard.copyToClipboard('synthetic')).toBe(true);
    expect(vi.getTimerCount()).toBe(1);
    host.unmount();
    expect(vi.getTimerCount()).toBe(0);
  });

  it('retains a false result on rejection without a success timer', async () => {
    const errors = captureConsole('error');
    writeText.mockRejectedValueOnce(new Error('Denied'));
    const { host, clipboard } = mountHelper();
    expect(await clipboard.copyToClipboard('synthetic')).toBe(false);
    expect(errors).toHaveBeenCalledOnce();
    expect(clipboard.isCopied.value).toBe(false);
    expect(vi.getTimerCount()).toBe(0);
    host.unmount();
  });
});
