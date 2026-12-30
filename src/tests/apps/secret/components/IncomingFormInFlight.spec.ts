// src/tests/apps/secret/components/IncomingFormInFlight.spec.ts
//
// What the incoming form does when the response to its request arrives after
// the sender went to another page. The form runs with the real composable,
// stores and router; only the HTTP call is kept open. The two creation forms
// have the same tests in src/tests/components/CreationFormsInFlight.spec.ts.

import IncomingForm from '@/apps/secret/conceal/IncomingForm.vue';
import { watchNavigationAttempts } from '@/router/navigationAttempts';
import { useIncomingStore } from '@/shared/stores/incomingStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { FORCED_RELOAD_MARKER } from '@/utils/forcedPageLoad';
import { createRealI18n, createTestI18n, setupTestPinia } from '@tests/setup';
import { captureAppLogs } from '@tests/utils/appLogs';
import { dropFocus } from '@tests/utils/dropFocus';
import { failedChunk } from '@tests/utils/failedChunk';
import { useRealRouter } from '@tests/utils/routerSetup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { readFileSync } from 'node:fs';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createMemoryHistory, createRouter, type RouteComponent } from 'vue-router';

useRealRouter();
enableAutoUnmount(afterEach);

const blank = { render: () => null };

/** `confirmation` is the component of the confirmation page. */
async function openForm({
  confirmation = blank as RouteComponent,
  single = false,
  i18n = createTestI18n,
} = {}) {
  const { pinia, api, axiosMock } = await setupTestPinia({ mountApp: false });
  axiosMock!.onGet('/api/incoming/config').reply(200, {
    config: {
      enabled: true,
      recipients: [
        { digest: 'abc', display_name: 'Support' },
        ...(single ? [] : [{ digest: 'def', display_name: 'Billing' }]),
      ],
    },
  });
  const replies: ((status: number) => void)[] = [];
  axiosMock!.onPost('/api/incoming/secret').reply(
    () =>
      new Promise((resolve) => {
        const key = `synthetic-receipt-${replies.length + 1}`;
        replies.push((status) => {
          if (status !== 200) {
            resolve([status, {}]);
            return;
          }
          resolve([
            200,
            {
              success: true,
              message: 'Synthetic response',
              record: {
                receipt: { identifier: key, key },
                secret: { identifier: 'synthetic-secret-1', key: 'synthetic-secret-1' },
              },
            },
          ]);
        });
      })
  );

  const router = createRouter({
    history: createMemoryHistory(),
    routes: [
      { path: '/incoming', component: blank },
      { path: '/incoming/:receiptKey', name: 'IncomingSuccess', component: confirmation },
      { path: '/elsewhere', component: blank },
    ],
  });
  // As the app's router does (src/router/index.ts).
  watchNavigationAttempts(router);
  await router.push('/incoming');

  const mountForm = () =>
    mount(IncomingForm, {
      attachTo: document.body,
      global: { plugins: [pinia, i18n(), router], provide: { api } },
    });
  const wrapper = mountForm();
  const notice = vi.spyOn(useNotificationsStore(), 'show');
  await flushPromises();
  const chooseRecipient = async () => {
    await wrapper.get('#incoming-recipient').trigger('click');
    await wrapper.get('[role="option"]').trigger('click');
  };
  if (!single) await chooseRecipient();
  await wrapper.get('textarea').setValue('synthetic draft');

  const reply = async (index: number, status: number) => {
    replies[index](status);
    await flushPromises();
  };

  return {
    wrapper,
    mountForm,
    reply,
    router,
    notice,
    route: () => router.currentRoute.value.path,
    draft: () => wrapper.get('textarea').element.value,
    /** The status region of the form, which stays when the corner notice hides. */
    status: () => wrapper.get('[data-testid="incoming-submitted-status"]'),
    chooseRecipient,
    canSubmit: () =>
      !wrapper.get<HTMLButtonElement>('[data-testid="incoming-form-submit"]').element.disabled,
    submit: async () => {
      await wrapper.get('form').trigger('submit');
      await vi.waitFor(() => expect(axiosMock!.history.post).toHaveLength(1));
    },
    respond: () => reply(0, 200),
    fail: () => reply(0, 500),
  };
}

/** Keeps the navigation to /elsewhere waiting until the returned function runs. */
function holdNavigation(router: Awaited<ReturnType<typeof openForm>>['router']) {
  let release!: (allow: boolean) => void;
  const held = new Promise<boolean>((resolve) => {
    release = resolve;
  });
  router.beforeEach((to) => (to.path === '/elsewhere' ? held : true));
  return release;
}

// The two creation forms have the same tests.
describe('IncomingForm when the request fails', () => {
  it.each(['textarea', '#incoming-memo', '[data-testid="incoming-form-submit"]'])(
    'puts the focus back on %s',
    async (selector) => {
      captureAppLogs();
      const { wrapper, submit, fail, draft } = await openForm();
      const control = wrapper.get<HTMLElement>(selector).element;
      control.focus();
      expect(document.activeElement).toBe(control);
      await submit();
      dropFocus();

      await fail();

      expect(draft()).toBe('synthetic draft');
      expect(document.activeElement).toBe(control);
    }
  );

  it('leaves the focus where the sender moved it meanwhile', async () => {
    captureAppLogs();
    const { wrapper, submit, fail } = await openForm();
    const elsewhere = document.body.appendChild(document.createElement('button'));
    wrapper.get('textarea').element.focus();
    await submit();
    dropFocus();
    elsewhere.focus();

    await fail();

    expect(document.activeElement).toBe(elsewhere);
    elsewhere.remove();
  });
});

describe('a second Incoming form while the first request is pending', () => {
  async function sendBoth({ i18n = createTestI18n, sameRecipient = false } = {}) {
    captureAppLogs();
    const first = await openForm({ i18n });
    await first.submit();
    const firstLabel = first.wrapper.get('[data-testid="incoming-form-submit"]').text();
    await first.router.push('/incoming/previous-receipt');
    first.wrapper.unmount();
    await first.router.push('/incoming');
    const second = first.mountForm();
    await flushPromises();
    await second.get('#incoming-recipient').trigger('click');
    await second.findAll('[role="option"]')[sameRecipient ? 0 : 1].trigger('click');
    await second.get('textarea').setValue('second draft');
    await second.get('form').trigger('submit');
    await flushPromises();
    const { reply, route, router } = first;
    return { firstLabel, second, reply, route, router, notices: useNotificationsStore() };
  }

  async function leaveBoth(sameRecipient = false) {
    const en = JSON.parse(readFileSync('generated/locales/en.json', 'utf8'));
    const { firstLabel, second, reply, router, notices } = await sendBoth({
      i18n: () => createRealI18n({ en }),
      sameRecipient,
    });
    const secondLabel = second.get('[data-testid="incoming-form-submit"]').text();
    await router.push('/elsewhere');
    second.unmount();
    useIncomingStore().clear();
    return { firstLabel, secondLabel, reply, notices, navigate: vi.spyOn(router, 'push') };
  }

  it.each([true, false])('labels both late results (older first: %s)', async (olderFirst) => {
    const { firstLabel, secondLabel, reply, notices, navigate } = await leaveBoth();

    const order = olderFirst ? [0, 1] : [1, 0];
    for (const index of order) await reply(index, index === 0 ? 200 : 503);
    const firstNotice = notices.message;
    notices.hide();
    await flushPromises();

    const expected = [
      'Secret #1 for Support was submitted.',
      "We couldn't confirm whether secret #2 for Billing was submitted.",
    ];
    expect([firstNotice, notices.message]).toEqual(order.map((index) => expected[index]));
    expect(firstLabel).toContain('#1');
    expect(secondLabel).toContain('#2');
    expect(navigate).not.toHaveBeenCalled();
  });

  it('keeps both acceptances for the same recipient in reverse order', async () => {
    const { reply, notices } = await leaveBoth(true);
    await reply(1, 200);
    await reply(0, 200);
    const latest = notices.message;
    notices.hide();
    await flushPromises();
    expect([latest, notices.message]).toEqual([
      'Secret #2 for Support was submitted.',
      'Secret #1 for Support was submitted.',
    ]);
  });

  it.each([true, false])('keeps the error with its draft (older first: %s)', async (olderFirst) => {
    const { second, reply, route, notices } = await sendBoth();
    if (olderFirst) await reply(0, 200);
    await reply(1, 503);
    if (!olderFirst) await reply(0, 200);

    expect(route()).toBe('/incoming');
    expect(second.get('textarea').element.value).toBe('second draft');
    expect(notices.message).toBe('incoming.previous_submission_accepted');
    notices.hide();
    await flushPromises();
    expect(second.get('[role="alert"]').text()).toBe('web.COMMON.unexpected_error');

    await second.get('form').trigger('submit');
    await flushPromises();
    await reply(2, 200);
    expect(second.find('[role="alert"]').exists()).toBe(false);
    expect(route()).toBe('/incoming/synthetic-receipt-3');
  });

  it('distinguishes an earlier failure from the new confirmation', async () => {
    const { reply, route, notices } = await sendBoth();
    await reply(1, 200);
    await reply(0, 503);

    expect(route()).toBe('/incoming/synthetic-receipt-2');
    expect(notices.message).toBe('incoming.previous_submission_unconfirmed');
  });

  it('keeps the error on the current form until reset', async () => {
    const { second, reply } = await sendBoth();
    await reply(1, 503);
    await reply(0, 200);
    expect(second.get('[role="alert"]').text()).toBeTruthy();
    await second.get('[data-testid="incoming-form-reset"]').trigger('click');
    expect(second.find('[role="alert"]').exists()).toBe(false);
  });
});

describe('IncomingForm when the response arrives', () => {
  it('opens the confirmation page when the sender stayed on the form', async () => {
    const { submit, respond, route, notice } = await openForm();
    await submit();

    await respond();

    expect(route()).toBe('/incoming/synthetic-receipt-1');
    expect(notice).not.toHaveBeenCalled();
  });

  it('leaves the sender on the page they went to and says the secret was submitted', async () => {
    const { router, submit, respond, route, notice } = await openForm();
    await submit();
    await router.push('/elsewhere');

    await respond();

    expect(route()).toBe('/elsewhere');
    expect(notice).toHaveBeenCalledExactlyOnceWith('incoming.submitted_title', 'success', 'top');
  });

  it('does not override a navigation that is still waiting on a guard', async () => {
    const { router, submit, respond, route, wrapper } = await openForm();
    const release = holdNavigation(router);
    await submit();
    const leaving = router.push('/elsewhere');

    await respond();
    release(true);
    await leaving;

    expect(route()).toBe('/elsewhere');
    wrapper.unmount();
    expect(useNotificationsStore().message).toBe('incoming.previous_submission_accepted');
  });

  it('does not redirect for a request sent during another navigation', async () => {
    const { router, submit, respond, route, notice } = await openForm();
    const release = holdNavigation(router);
    const leaving = router.push('/elsewhere');
    await submit();

    // The other navigation is cancelled; the sender is still on the form.
    release(false);
    await leaving;
    await respond();

    expect(route()).toBe('/incoming');
    expect(notice).toHaveBeenCalledExactlyOnceWith('incoming.submitted_title', 'success', 'top');
  });

  // The secret is on its way to the recipient. Left in the form, it could be
  // sent a second time.
  it('clears the form for a sender who is still on it', async () => {
    const { router, submit, respond, route, draft, canSubmit } = await openForm();
    const release = holdNavigation(router);
    await submit();
    const leaving = router.push('/elsewhere');
    release(false);
    await leaving;
    expect(draft()).toBe('synthetic draft');

    await respond();

    expect(route()).toBe('/incoming');
    expect(draft()).toBe('');
    expect(canSubmit()).toBe(false);
  });

  it('says the secret was submitted when the sender leaves while that page loads', async () => {
    let load!: (component: RouteComponent) => void;
    const { router, submit, respond, route, notice } = await openForm({
      confirmation: () => new Promise<RouteComponent>((resolve) => (load = resolve)),
    });
    await submit();
    await respond();
    await router.push('/elsewhere');
    expect(notice).not.toHaveBeenCalled();

    load(blank);
    await flushPromises();

    expect(route()).toBe('/elsewhere');
    expect(notice).toHaveBeenCalledExactlyOnceWith('incoming.submitted_title', 'success', 'top');
  });

  // The page is a separate chunk: after a deployment it can fail to load.
  it('says the secret was submitted when the confirmation page cannot open', async () => {
    const { submit, respond, route, notice, draft } = await openForm({
      confirmation: () => Promise.reject(new Error('Synthetic load failure')),
    });
    await submit();

    await respond();

    expect(route()).toBe('/incoming');
    expect(notice).toHaveBeenCalledExactlyOnceWith('incoming.submitted_title', 'success', 'top');
    expect(draft()).toBe('');
  });

  // The corner notice hides after a few seconds. A sender who missed it would
  // see an empty form and could send the secret again.
  describe('and the confirmation page cannot open', () => {
    async function submitWithoutPage(single = false) {
      const form = await openForm({
        single,
        confirmation: () => Promise.reject(new Error('Synthetic load failure')),
      });
      // A status region is announced when its text changes, so it has to be
      // on the page before it says something.
      const region = form.status();
      expect(region.attributes('role')).toBe('status');
      expect(region.text()).toBe('');
      await form.submit();
      await form.respond();
      expect(form.status().element).toBe(region.element);
      return form;
    }

    it('keeps the message on the form', async () => {
      const { status } = await submitWithoutPage();

      expect(status().text()).toBe('incoming.submitted_title');
      expect(status().isVisible()).toBe(true);
    });

    it.each(['the text', 'the reference', 'the recipient'])(
      'removes the message when the sender starts a new secret with %s',
      async (first) => {
        const { wrapper, status, chooseRecipient } = await submitWithoutPage();

        if (first === 'the text') await wrapper.get('textarea').setValue('another draft');
        if (first === 'the reference') await wrapper.get('#incoming-memo').setValue('CASE-1');
        if (first === 'the recipient') await chooseRecipient();

        expect(status().text()).toBe('');
        expect(useNotificationsStore().isVisible).toBe(false);
      }
    );

    it('keeps the sole recipient and clears the message on the next draft', async () => {
      const { wrapper, status, canSubmit } = await submitWithoutPage(true);
      expect(wrapper.get('#incoming-recipient').text()).toBe('Support');
      expect(status().text()).toBe('incoming.submitted_title');
      await wrapper.get('textarea').setValue('another draft');
      expect(status().text()).toBe('');
      expect(canSubmit()).toBe(true);
    });

    it('removes the success notice before showing a new submission error', async () => {
      captureAppLogs();
      const { wrapper, reply } = await submitWithoutPage(true);
      const notices = useNotificationsStore();
      expect(notices.message).toBe('incoming.submitted_title');

      await wrapper.get('textarea').setValue('another draft');
      await wrapper.get('form').trigger('submit');
      await flushPromises();
      await reply(1, 503);

      expect(wrapper.get('[role="alert"]').text()).toBe('web.COMMON.unexpected_error');
      expect(notices.isVisible).toBe(false);
    });

    it('removes the fallback notice when the sender leaves that form', async () => {
      const { wrapper } = await submitWithoutPage();
      const notices = useNotificationsStore();
      expect(notices.isVisible).toBe(true);
      wrapper.unmount();
      expect(notices.isVisible).toBe(false);
    });

    it('leaves a newer notice alone when the next draft starts', async () => {
      const { wrapper } = await submitWithoutPage(true);
      const notices = useNotificationsStore();
      notices.show('Another notice', 'info');
      await wrapper.get('textarea').setValue('another draft');
      expect(notices.message).toBe('Another notice');
    });

    it('keeps the message when the sender clears the empty form', async () => {
      const { wrapper, status } = await submitWithoutPage();

      await wrapper.get('[data-testid="incoming-form-reset"]').trigger('click');

      expect(status().text()).toBe('incoming.submitted_title');
    });
  });

  it('says it on the form too when the sender did not leave after all', async () => {
    const { router, submit, respond, status } = await openForm();
    const release = holdNavigation(router);
    await submit();
    const leaving = router.push('/elsewhere');
    release(false);
    await leaving;

    await respond();

    expect(status().text()).toBe('incoming.submitted_title');
  });

  it('says nothing on the form when the confirmation page opens', async () => {
    const { submit, respond, status } = await openForm();
    await submit();

    await respond();

    expect(status().text()).toBe('');
  });

  // A missing file reloads the page elsewhere in the app. Here the reload
  // would come before the message could be read, at a form that is empty.
  it('does not reload the form when the file of the confirmation page is missing', async () => {
    captureAppLogs();
    sessionStorage.removeItem(FORCED_RELOAD_MARKER);
    const reload = vi.fn();
    const { router, submit, respond, route, notice } = await openForm({
      confirmation: failedChunk(reload),
    });
    router.addRoute({ path: '/other', component: failedChunk(reload) });
    await submit();

    await respond();

    expect(reload).not.toHaveBeenCalled();
    expect(route()).toBe('/incoming');
    expect(notice).toHaveBeenCalledExactlyOnceWith('incoming.submitted_title', 'success', 'top');

    // The next page the sender opens gets the reload that updates the app.
    await expect(router.push('/other')).rejects.toThrow('Failed to fetch');
    expect(reload).toHaveBeenCalledTimes(1);
  });

  // The sender has not been told yet, and the form is empty: a reload for the
  // other page's file would take the message with it.
  it('does not reload for another page while the confirmation page is still loading', async () => {
    captureAppLogs();
    sessionStorage.removeItem(FORCED_RELOAD_MARKER);
    const reload = vi.fn();
    let load!: (page: RouteComponent) => void;
    const { router, submit, respond, route, notice } = await openForm({
      confirmation: () => new Promise((resolve) => (load = resolve)),
    });
    router.addRoute({ path: '/other', component: failedChunk(reload) });
    await submit();
    await respond();

    await expect(router.push('/other')).rejects.toThrow('Failed to fetch');
    expect(reload).not.toHaveBeenCalled();
    expect(notice).not.toHaveBeenCalled();

    load(blank);
    await flushPromises();
    expect(route()).toBe('/incoming');
    expect(notice).toHaveBeenCalledExactlyOnceWith('incoming.submitted_title', 'success', 'top');
  });
});
