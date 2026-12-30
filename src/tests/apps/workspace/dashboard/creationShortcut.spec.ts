// src/tests/apps/workspace/dashboard/creationShortcut.spec.ts
//
// The Cmd/Ctrl+Enter creation shortcut on the dashboard, with the real
// options bar, passphrase chip, form and split button. The chip sits in the
// options bar, outside the <form> element.

import DashboardIndex from '@/apps/workspace/dashboard/DashboardIndex.vue';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { useRealRouter } from '@tests/utils/routerSetup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';
import { createMemoryHistory, createRouter } from 'vue-router';

vi.mock('@/shared/composables/useDomainContext', () => ({
  useDomainContext: () => ({
    currentContext: ref({ domain: '', displayName: '', isCanonical: true }),
    isContextActive: ref(false),
  }),
}));

useRealRouter();
enableAutoUnmount(afterEach);
afterEach(() => {
  localStorage.removeItem('onetimeWorkspaceMode');
});

async function mountDashboard() {
  const router = createRouter({
    history: createMemoryHistory(),
    routes: ['/dashboard', '/receipt/:receiptIdentifier'].map((path) => ({
      path,
      component: { render: () => null },
    })),
  });
  await router.push('/dashboard');

  const post = vi.fn(async (_path: string, _body: unknown) => ({
    data: {
      record: {
        receipt: { identifier: 'synthetic-receipt-1', shortid: 'receipt1' },
        secret: { identifier: 'synthetic-result-1', shortid: 'secret1', secret_ttl: 3600 },
        share_domain: 'fixture.invalid',
      },
    },
  }));

  const pinia = createTestingPinia({
    createSpy: vi.fn,
    stubActions: false,
    initialState: {
      bootstrap: {
        authenticated: true,
        authStatus: 'authenticated',
        cust: { extid: 'synthetic-customer', email: 'example@fixture.invalid', role: 'customer' },
        secret_options: { default_ttl: 3600, ttl_options: [3600] },
      },
      localReceipt: { workspaceMode: true },
    },
  });

  const wrapper = mount(DashboardIndex, {
    attachTo: document.body,
    global: {
      provide: { api: { post } },
      plugins: [createTestI18n(), pinia, router],
      stubs: {
        OIcon: true,
        UpgradeBanner: true,
        // A list below the form with a link of its own, as the real table has.
        RecentSecretsTable: {
          template: '<div><a href="/receipt/earlier" data-testid="recent-link">earlier</a></div>',
          methods: { refreshAfterCreation: () => undefined },
        },
      },
    },
  });

  const textarea = wrapper.get<HTMLTextAreaElement>('textarea');

  async function openPassphraseChip(passphrase: string) {
    const chip = wrapper
      .findAll('button')
      .find((button) => button.text().includes('web.COMMON.secret_passphrase'));
    if (!chip) throw new Error('passphrase chip not found');
    await chip.trigger('click');
    await flushPromises();
    const input = wrapper.get<HTMLInputElement>('#passphrase-input');
    await input.setValue(passphrase);
    return input.element;
  }

  function press(target: HTMLElement, init: KeyboardEventInit) {
    const event = new KeyboardEvent('keydown', {
      key: 'Enter',
      bubbles: true,
      cancelable: true,
      ...init,
    });
    target.dispatchEvent(event);
    return event;
  }

  return { wrapper, post, textarea, openPassphraseChip, press };
}

describe('dashboard creation shortcut', () => {
  it.each([{ metaKey: true }, { ctrlKey: true }])(
    'creates the secret from the passphrase chip with %j',
    async (modifier) => {
      const { post, textarea, openPassphraseChip, press } = await mountDashboard();
      await textarea.setValue('synthetic draft');
      const input = await openPassphraseChip('synthetic-passphrase');
      input.focus();

      press(input, modifier);
      await flushPromises();

      expect(post).toHaveBeenCalledTimes(1);
      expect(post).toHaveBeenCalledWith(expect.stringMatching(/\/secret\/conceal$/), {
        secret: expect.objectContaining({
          kind: 'conceal',
          secret: 'synthetic draft',
          passphrase: 'synthetic-passphrase',
        }),
      });
    }
  );

  it.each([{ metaKey: true }, { ctrlKey: true }])(
    'does not create a secret from %j + Enter on a link in the list below the form',
    async (modifier) => {
      const { wrapper, post, textarea, press } = await mountDashboard();
      await textarea.setValue('synthetic draft');
      const link = wrapper.get<HTMLAnchorElement>('[data-testid="recent-link"]').element;
      link.focus();

      const enter = press(link, modifier);
      await flushPromises();

      // The browser's own meaning of the key on a link is left to it.
      expect(enter.defaultPrevented).toBe(false);
      expect(post).not.toHaveBeenCalled();
    }
  );

  it('creates the secret from the content field', async () => {
    const { post, textarea, press } = await mountDashboard();
    await textarea.setValue('synthetic draft');
    textarea.element.focus();

    press(textarea.element, { ctrlKey: true });
    await flushPromises();

    expect(post).toHaveBeenCalledTimes(1);
  });

  it('keeps plain Enter in the passphrase chip from creating the secret', async () => {
    const { post, textarea, openPassphraseChip, press } = await mountDashboard();
    await textarea.setValue('synthetic draft');
    const input = await openPassphraseChip('synthetic-passphrase');
    input.focus();

    const enter = press(input, {});
    await flushPromises();

    expect(enter.defaultPrevented).toBe(true);
    expect(post).not.toHaveBeenCalled();
  });
});
