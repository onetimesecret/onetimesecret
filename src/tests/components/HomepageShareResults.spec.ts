// src/tests/components/HomepageShareResults.spec.ts
import HomepageContent from '@/apps/secret/conceal/HomepageContent.vue';
import { watchNavigationAttempts } from '@/router/navigationAttempts';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { captureAppLogs } from '@tests/utils/appLogs';
import { useRealRouter } from '@tests/utils/routerSetup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createMemoryHistory, createRouter, RouterView } from 'vue-router';

useRealRouter();
enableAutoUnmount(afterEach);
afterEach(() => {
  vi.unstubAllGlobals();
  sessionStorage.removeItem('onetimeReceiptCache');
  localStorage.removeItem('onetimeWorkspaceMode');
});

function result(id: string, created: number | Date = Date.now() / 1000) {
  return {
    data: {
      record: {
        receipt: { identifier: `receipt-${id}`, shortid: 'same', created },
        secret: { identifier: `secret-${id}`, shortid: 'same', secret_ttl: 300 },
        share_domain: 'fixture.invalid',
      },
    },
  };
}

function request() {
  type Response = ReturnType<typeof result>;
  let resolve!: (response: Response) => void;
  let reject!: (error: Error) => void;
  const promise = new Promise<Response>((accept, fail) => {
    resolve = accept;
    reject = fail;
  });

  return { promise, resolve, reject };
}

async function returnHome() {
  captureAppLogs();
  vi.stubGlobal(
    'IntersectionObserver',
    class {
      observe() {}
      disconnect() {}
    }
  );
  const writeText = vi.fn().mockResolvedValue(undefined);
  vi.stubGlobal('navigator', { clipboard: { writeText } });
  const router = createRouter({
    history: createMemoryHistory(),
    routes: [
      { path: '/', component: HomepageContent },
      { path: '/signin', component: { render: () => null } },
    ],
  });
  watchNavigationAttempts(router);
  await router.push('/');
  const pinia = createTestingPinia({
    createSpy: vi.fn,
    stubActions: false,
    initialState: {
      bootstrap: {
        site_host: 'fixture.invalid',
        site_ssl: true,
        secret_options: { default_ttl: 300, ttl_options: [300] },
      },
      localReceipt: { workspaceMode: true },
    },
  });
  const first = request();
  const second = request();
  const post = vi.fn().mockReturnValueOnce(first.promise).mockReturnValueOnce(second.promise);
  const wrapper = mount(RouterView, {
    attachTo: document.body,
    global: {
      plugins: [createTestI18n(), pinia, router],
      provide: { api: { post } },
      stubs: { HomepageTaglines: true, OIcon: true },
    },
  });
  const submit = () => wrapper.get('form').trigger('submit');
  const editor = () => wrapper.get<HTMLTextAreaElement>('textarea');
  await editor().setValue('first draft');
  await submit();
  vi.stubGlobal('confirm', () => true);
  await router.push('/signin');
  expect(router.currentRoute.value.path).toBe('/signin');
  await router.push('/');
  await editor().setValue('second draft');
  await submit();
  expect(post).toHaveBeenCalledTimes(2);

  const copies = () => wrapper.findAll('li button[title="web.LABELS.copy_to_clipboard"]');
  const alert = wrapper.get('[data-testid="secret-form-alerts"]');
  const error = () => alert.text();

  async function checkCurrent() {
    await vi.waitFor(() => expect(copies()).toHaveLength(2));
    const [current, earlier] = copies();
    const confirmation = wrapper.get('[data-testid="created-receipt"]');
    expect(current.attributes('aria-describedby')).toBe(confirmation.attributes('id'));
    const description = document.getElementById(earlier.attributes('aria-describedby')!);
    expect(description?.textContent).toContain('web.receipt.earlier_created');
    await current.trigger('click');
    await earlier.trigger('click');
    expect(writeText).toHaveBeenCalledTimes(2);
    expect(writeText.mock.calls[0][0].endsWith('/secret/secret-second')).toBe(true);
    expect(writeText.mock.calls[1][0].endsWith('/secret/secret-first')).toBe(true);
  }

  return {
    first,
    second,
    notices: useNotificationsStore(pinia),
    editor,
    post,
    submit,
    copies,
    alert,
    error,
    checkCurrent,
    confirmation: () => wrapper.find('[data-testid="created-receipt"]').exists(),
  };
}

describe('Guest returns to Stay on page with the first request still pending', () => {
  it('saves server creation times for sorting after reload, even when replies arrive out of order', async () => {
    const { first, second, checkCurrent } = await returnHome();
    const start = Math.floor(Date.now() / 1000) - 9;
    second.resolve(result('second', new Date(start * 1000 + 750)));
    await flushPromises();
    first.resolve(result('first', start + 0.25));
    await flushPromises();
    await checkCurrent();

    // A reload sorts by the saved times, even for two receipts in the same second.
    const saved = JSON.parse(sessionStorage.getItem('onetimeReceiptCache')!);
    expect(saved).toEqual(
      expect.arrayContaining([
        expect.objectContaining({ receiptExtid: 'receipt-first', createdAt: start * 1000 + 250 }),
        expect.objectContaining({ receiptExtid: 'receipt-second', createdAt: start * 1000 + 750 }),
      ])
    );
  });

  it('does not offer a link or save it when the reply arrives after server expiry', async () => {
    const { first, second, copies, confirmation } = await returnHome();
    const now = Math.floor(Date.now() / 1000);
    const clock = vi.spyOn(Date, 'now').mockReturnValue(now * 1000);
    try {
      // The server expires the link on a whole second even for a fractional creation time.
      first.resolve(result('first', now - 310));
      second.resolve(result('second', now - 300 + 0.75));
      await flushPromises();
      expect(copies()).toHaveLength(0);
      expect(confirmation()).toBe(false);
      expect(sessionStorage.getItem('onetimeReceiptCache')).toBeNull();
    } finally {
      clock.mockRestore();
    }
  });

  it.each([true, false])(
    'keeps the second error through retry (first answers last: %s)',
    async (late) => {
      const { first, second, notices, editor, post, submit, copies, error, checkCurrent } =
        await returnHome();
      if (!late) first.resolve(result('first'));
      await flushPromises();
      second.reject(new Error('Unavailable'));
      await flushPromises();
      if (late) first.resolve(result('first'));
      await flushPromises();

      expect(notices.message).toBe('web.receipt.earlier_created');
      notices.hide();
      expect(error()).toContain('web.COMMON.unexpected_error');
      expect(editor().element.value).toBe('second draft');
      await vi.waitFor(() => expect(copies()).toHaveLength(1));
      expect(sessionStorage.getItem('onetimeReceiptCache')).not.toContain('fromEarlierForm');
      const onlyCopy = copies()[0];
      expect(
        document.getElementById(onlyCopy.attributes('aria-describedby')!)?.textContent
      ).toContain('web.receipt.earlier_created');
      const retry = request();
      post.mockReturnValueOnce(retry.promise);
      await submit();
      expect(error()).toContain('web.COMMON.unexpected_error');
      retry.resolve(result('second'));
      await flushPromises();
      expect(error()).toBe('');
      expect(editor().element.value).toBe('');
      await checkCurrent();
    }
  );

  it('updates the mounted alert for a second identical failure', async () => {
    const { first, second, alert, error, post, submit } = await returnHome();
    first.resolve(result('first'));
    second.reject(new Error('Unavailable'));
    await flushPromises();
    const message = error();
    expect(message).toContain('web.COMMON.unexpected_error');
    expect(alert.attributes('role')).toBe('alert');
    const changes = vi.fn();
    const observer = new MutationObserver(changes);
    observer.observe(alert.element, { childList: true, characterData: true, subtree: true });
    try {
      const retry = request();
      post.mockReturnValueOnce(retry.promise);
      await submit();
      expect(error()).toBe(message);
      expect(changes).not.toHaveBeenCalled();
      retry.reject(new Error('Unavailable'));
      await flushPromises();
      expect(error()).toBe(message);
      expect(changes).toHaveBeenCalled();
    } finally {
      observer.disconnect();
    }
  });

  it('clears the request error when the sender discards the failed draft', async () => {
    const { first, second, editor, error } = await returnHome();
    first.resolve(result('first'));
    second.reject(new Error('Unavailable'));
    await flushPromises();
    expect(error()).toContain('web.COMMON.unexpected_error');
    await editor().setValue('');
    expect(error()).toBe('');
  });

  it('keeps the current result first when the earlier link arrives last', async () => {
    const { first, second, checkCurrent, editor, post, submit, confirmation } = await returnHome();
    second.resolve(result('second'));
    await flushPromises();
    first.resolve(result('first'));
    await flushPromises();
    await checkCurrent();

    // A new attempt must not leave the previous confirmation above the list.
    const third = request();
    post.mockReturnValueOnce(third.promise);
    await editor().setValue('third draft');
    await submit();
    expect(confirmation()).toBe(false);
    third.reject(new Error('Unavailable'));
    await flushPromises();
    expect(confirmation()).toBe(false);
  });

  it('identifies a late failure without replacing a newer notice', async () => {
    const { first, second, notices, error } = await returnHome();
    second.resolve(result('second'));
    await flushPromises();
    notices.show('Current notice', 'info');
    first.reject(new Error('Unavailable'));
    await flushPromises();
    expect(error()).toBe('');
    expect(notices.message).toBe('Current notice');
    notices.hide();
    await flushPromises();
    expect(notices.message).toBe('web.receipt.earlier_unconfirmed');
  });
});
