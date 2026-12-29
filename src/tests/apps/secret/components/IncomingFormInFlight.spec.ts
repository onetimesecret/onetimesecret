// src/tests/apps/secret/components/IncomingFormInFlight.spec.ts
//
// What the incoming form does when the response to its request arrives after
// the sender went to another page. The form runs with the real composable,
// stores and router; only the HTTP call is kept open. The two creation forms
// have the same tests in src/tests/components/CreationFormsInFlight.spec.ts.

import IncomingForm from '@/apps/secret/conceal/IncomingForm.vue';
import { watchNavigationAttempts } from '@/router/navigationAttempts';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { FORCED_RELOAD_MARKER } from '@/utils/forcedPageLoad';
import { createTestI18n, setupTestPinia } from '@tests/setup';
import { captureAppLogs } from '@tests/utils/appLogs';
import { dropFocus } from '@tests/utils/dropFocus';
import { failedChunk } from '@tests/utils/failedChunk';
import { useRealRouter } from '@tests/utils/routerSetup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createMemoryHistory, createRouter, type RouteComponent } from 'vue-router';

useRealRouter();
enableAutoUnmount(afterEach);

const blank = { render: () => null };

/** `confirmation` is the component of the confirmation page. */
async function openForm({ confirmation = blank as RouteComponent, single = false } = {}) {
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
  let respond!: () => void;
  let fail!: () => void;
  axiosMock!.onPost('/api/incoming/secret').reply(
    () =>
      new Promise((resolve) => {
        fail = () => resolve([500, {}]);
        respond = () =>
          resolve([
            200,
            {
              success: true,
              message: 'Synthetic response',
              record: {
                receipt: { identifier: 'synthetic-receipt-1', key: 'synthetic-receipt-1' },
                secret: { identifier: 'synthetic-secret-1', key: 'synthetic-secret-1' },
              },
            },
          ]);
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

  const wrapper = mount(IncomingForm, {
    attachTo: document.body,
    global: { plugins: [pinia, createTestI18n(), router], provide: { api } },
  });
  const notice = vi.spyOn(useNotificationsStore(), 'show');
  await flushPromises();
  const chooseRecipient = async () => {
    await wrapper.get('#incoming-recipient').trigger('click');
    await wrapper.get('[role="option"]').trigger('click');
  };
  if (!single) await chooseRecipient();
  await wrapper.get('textarea').setValue('synthetic draft');

  return {
    wrapper,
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
    respond: async () => {
      respond();
      await flushPromises();
    },
    fail: async () => {
      fail();
      await flushPromises();
    },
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
    const { router, submit, respond, route, notice } = await openForm();
    const release = holdNavigation(router);
    await submit();
    const leaving = router.push('/elsewhere');

    await respond();
    release(true);
    await leaving;

    expect(route()).toBe('/elsewhere');
    expect(notice).toHaveBeenCalledExactlyOnceWith('incoming.submitted_title', 'success', 'top');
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
