// src/tests/apps/secret/components/IncomingMemo.spec.ts

import BrandedHomepage from '@/apps/secret/conceal/BrandedHomepage.vue';
import IncomingForm from '@/apps/secret/conceal/IncomingForm.vue';
import IncomingSuccess from '@/apps/secret/conceal/IncomingSuccess.vue';
import incomingRoutes from '@/apps/secret/routes/incoming';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { createTestI18n, setupTestPinia } from '@tests/setup';
import { captureAppLogs } from '@tests/utils/appLogs';
import { dropFocus } from '@tests/utils/dropFocus';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';

vi.mock('@/i18n', () => ({
  globalComposer: { t: (key: string) => key, te: () => false },
}));

vi.mock('vue-router', async (importOriginal) => ({
  ...await importOriginal<typeof import('vue-router')>(),
  useRoute: () => ({ params: { receiptKey: 'example' } }),
  useRouter: () => ({ push: vi.fn() }),
}));

enableAutoUnmount(afterEach);

const ticket = {
  memo_required: true,
  memo_label: 'Ticket number',
  memo_prompt: 'For example, CASE-246',
};

async function openForm(
  page: typeof IncomingForm | typeof BrandedHomepage,
  settings: Record<string, unknown>,
  domain: 'canonical' | 'custom' = 'custom'
) {
  const { pinia, api, axiosMock } = await setupTestPinia({ mountApp: false });
  useBootstrapStore().$patch({
    domain_strategy: domain,
    homepage_config: { enabled: true, secrets_mode: 'incoming' },
  });
  axiosMock!.onGet('/api/incoming/config').reply(200, {
    config: {
      enabled: true,
      recipients: [{ digest: 'abc', display_name: 'Support' }],
      ...settings,
    },
  });
  const wrapper = mount(page, {
    attachTo: document.body,
    global: { plugins: [pinia, createTestI18n()], provide: { api } },
  });
  await flushPromises();
  await wrapper.get('textarea').setValue('example');
  return {
    wrapper,
    api: axiosMock!,
    pinia,
    client: api,
    memo: wrapper.get<HTMLInputElement>('#incoming-memo'),
    submit: wrapper.get<HTMLButtonElement>('button[type="submit"]'),
  };
}

it('labels the sole recipient when the configured display name is blank', async () => {
  const { wrapper, submit } = await openForm(
    IncomingForm,
    { recipients: [{ digest: 'abc', display_name: '   ' }] },
    'canonical'
  );

  expect(wrapper.get('dd#incoming-recipient').text()).toBe('incoming.unnamed_recipient');
  expect(submit.element.disabled).toBe(false);
});

it('does not send the previous incoming draft on an immediate submit after input', async () => {
  const { wrapper, api } = await openForm(IncomingForm, { secret_max_length: 8 });
  const textarea = wrapper.get<HTMLTextAreaElement>('textarea').element;
  textarea.value = 'x'.repeat(9);
  textarea.dispatchEvent(new Event('input', { bubbles: true }));
  textarea.form!.requestSubmit();
  await flushPromises();
  expect(api.history.post.length).toBe(0);
});

it('keeps oversized incoming text editable and uses the incoming byte limit', async () => {
  const { wrapper, submit, api } = await openForm(IncomingForm, { secret_max_length: 6 });
  const textarea = wrapper.get<HTMLTextAreaElement>('textarea');
  await textarea.setValue('é🍎!');
  expect(textarea.element.value).toBe('é🍎!');
  expect(textarea.attributes('aria-invalid')).toBe('true');
  expect(submit.element.disabled).toBe(true);
  await wrapper.get('form').trigger('submit');
  await flushPromises();
  expect(api.history.post).toHaveLength(0);

  await textarea.setValue('é🍎');
  expect(textarea.attributes('aria-invalid')).toBeUndefined();
  expect(submit.element.disabled).toBe(false);
});

it.each([
  { name: 'direct form', page: IncomingForm },
  { name: 'branded homepage', page: BrandedHomepage },
])('requires a new recipient on the $name if the selected one is removed', async ({ page }) => {
  const { wrapper, submit, api } = await openForm(page, {});
  api.onPost('/api/incoming/secret').replyOnce(422, {
    field: 'memo',
    error_key: 'api.incoming.errors.memo_required',
    error: 'Enter a reference.',
  });
  api.onGet('/api/incoming/config').reply(200, {
    config: {
      enabled: true,
      recipients: [{ digest: 'def', display_name: 'Billing' }],
      ...ticket,
    },
  });
  const form = wrapper.get('form');
  await form.trigger('submit');
  await flushPromises();
  await wrapper.get('#incoming-memo').setValue('CASE-246');

  expect(submit.element.disabled).toBe(true);
  expect(wrapper.get('#incoming-recipient').text()).toBe('Billing');
  expect(wrapper.find('[data-testid="incoming-recipient-trigger"]').exists()).toBe(false);
  expect(JSON.parse(api.history.post[0].data).secret.recipient).toBe('abc');
  await form.trigger('submit');
  await flushPromises();
  expect(api.history.post).toHaveLength(1);

  await wrapper.get('[data-testid="confirm-recipient"]').trigger('click');
  expect(wrapper.find('[data-testid="confirm-recipient"]').exists()).toBe(false);
  expect(submit.element.disabled).toBe(false);
  api.onPost('/api/incoming/secret').reply(200, {
    success: true,
    message: 'Submitted',
    record: {
      receipt: { identifier: 'receipt', key: 'receipt' },
      secret: { identifier: 'example', key: 'example' },
    },
  });
  await form.trigger('submit');
  await flushPromises();
  expect(api.history.post).toHaveLength(2);
  expect(JSON.parse(api.history.post[1].data).secret).toMatchObject({
    recipient: 'def',
    memo: 'CASE-246',
    secret: 'example',
  });
});

describe.each([
  { name: 'direct form', page: IncomingForm },
  { name: 'branded homepage', page: BrandedHomepage },
])('rejected draft on the $name', ({ page }) => {
  const removed = {
    field: 'recipient', error_key: 'api.incoming.errors.invalid_recipient', error: 'Choose again.',
  };
  const billing = { digest: 'def', display_name: 'Billing' };

  const changedLifetime = {
    field: 'expected_ttl',
    error_key: 'api.incoming.errors.lifetime_changed',
    error: 'The expiry changed. Submit again to confirm.',
  };

  it.each([[300, 86400], [86400, 300]])(
    'keeps the draft until the sender confirms a change from %i to %i seconds',
    async (shown, current) => {
      const { wrapper, api, memo, submit } = await openForm(page, { default_ttl: shown });
      await memo.setValue('CASE-246');
      api.onPost('/api/incoming/secret').replyOnce(422, changedLifetime);
      api.onGet('/api/incoming/config').reply(200, {
        config: { enabled: true, default_ttl: current, recipients: [{ digest: 'abc', display_name: 'Support' }] },
      });

      await submit.trigger('click');
      await flushPromises();
      expect(JSON.parse(api.history.post[0].data).secret.expected_ttl).toBe(shown);
      expect(api.history.post).toHaveLength(1);
      expect(wrapper.get('[data-testid="incoming-submission-error"]').text()).toBe(changedLifetime.error);
      expect(wrapper.get('textarea').element.value).toBe('example');
      expect(memo.element.value).toBe('CASE-246');
      expect(submit.element.disabled).toBe(false);

      api.onPost('/api/incoming/secret').reply(200, {
        success: true,
        message: 'Submitted',
        record: {
          receipt: { identifier: 'receipt', key: 'receipt' },
          secret: { identifier: 'example', key: 'example' },
        },
      });
      await submit.trigger('click');
      await flushPromises();
      expect(api.history.post).toHaveLength(2);
      expect(JSON.parse(api.history.post[1].data).secret).toMatchObject({
        recipient: 'abc', memo: 'CASE-246', secret: 'example', expected_ttl: current,
      });
    }
  );

  it('requires a visible lifetime after a failed refresh and never resends on retry', async () => {
    const { wrapper, api, submit } = await openForm(page, { default_ttl: 300 });
    api.onPost('/api/incoming/secret').replyOnce(422, changedLifetime);
    api.onGet('/api/incoming/config').networkError();
    await submit.trigger('click');
    await flushPromises();
    expect(submit.element.disabled).toBe(true);
    const retry = '[data-testid="incoming-retry-settings"]';
    const settings = { enabled: true, recipients: [{ digest: 'abc', display_name: 'Support' }] };
    api.onGet('/api/incoming/config').reply(200, { config: settings });
    await wrapper.get(retry).trigger('click');
    await flushPromises();
    expect(submit.element.disabled).toBe(true);
    api.onGet('/api/incoming/config').reply(200, { config: { ...settings, default_ttl: 86400 } });
    await wrapper.get(retry).trigger('click');
    await flushPromises();
    expect(wrapper.get('[data-testid="incoming-submission-error"]').text()).toBe(changedLifetime.error);
    expect(submit.element.disabled).toBe(false);
    expect(api.history.post).toHaveLength(1);
  });

  const changes = [
    { rejection: removed, recipient: billing },
    {
      rejection: {
        field: 'passphrase', error_key: 'api.secrets.errors.passphrase_required', error: 'Required.',
      },
      recipient: { digest: 'abc', display_name: 'Support' },
    },
  ];

  it.each(changes)('keeps the draft and requires correction after a $rejection.field rejection', async ({ rejection, recipient }) => {
    const { wrapper, memo, submit, api } = await openForm(page, {});
    await memo.setValue('CASE-246');
    const needsPassphrase = rejection.field === 'passphrase';
    api.onPost('/api/incoming/secret').replyOnce(422, rejection);
    api.onGet('/api/incoming/config').reply(200, {
      config: { enabled: true, recipients: [recipient], passphrase_input_required: needsPassphrase },
    });
    const form = wrapper.get('form');
    submit.element.focus();
    await form.trigger('submit');
    dropFocus();
    await flushPromises();
    expect(api.history.get).toHaveLength(2);
    expect(wrapper.get('textarea').element.value).toBe('example');
    expect(memo.element.value).toBe('CASE-246');
    expect(wrapper.get('#incoming-recipient').text()).toBe(recipient.display_name);
    expect(submit.element.disabled).toBe(true);
    const correction = needsPassphrase ? 'incoming-passphrase-input' : 'confirm-recipient';
    expect(document.activeElement).toBe(wrapper.get(`[data-testid="${correction}"]`).element);
    const alert = '[data-testid="incoming-submission-error"]';
    expect(wrapper.get(alert).text()).toBe(rejection.error);
    submit.element.click();
    await flushPromises();
    expect(api.history.post).toHaveLength(1);

    const phrase = crypto.randomUUID() + 'aA1!';
    if (needsPassphrase) {
      await wrapper.get('[data-testid="incoming-passphrase-input"]').setValue(phrase);
    } else {
      await wrapper.get('[data-testid="confirm-recipient"]').trigger('click');
    }
    expect(submit.element.disabled).toBe(false);
    expect(wrapper.find(alert).exists()).toBe(false);
    api.onPost('/api/incoming/secret').reply(200, {
      success: true, message: 'Submitted',
      record: {
        receipt: { identifier: 'receipt', key: 'receipt' },
        secret: { identifier: 'example', key: 'example' },
      },
    });
    await form.trigger('submit');
    await flushPromises();
    expect(api.history.post).toHaveLength(2);
    const sent = JSON.parse(api.history.post[1].data).secret;
    expect(sent).toMatchObject({ recipient: recipient.digest, memo: 'CASE-246', secret: 'example' });
    expect(sent.passphrase === (needsPassphrase ? phrase : undefined)).toBe(true);
  });

  it.each(changes)('keeps the reload option after Clear Form fails to refresh a rejected $rejection.field', async ({ rejection, recipient }) => {
    const { wrapper, memo, submit, api } = await openForm(page, {});
    await memo.setValue('CASE-246');
    api.onPost('/api/incoming/secret').replyOnce(422, rejection);
    api.onGet('/api/incoming/config').networkError();
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    await wrapper.get('[data-testid="incoming-form-reset"]').trigger('click');
    await flushPromises();

    expect(api.history.get).toHaveLength(3);
    const content = wrapper.get('textarea');
    expect(content.element.value).toBe('');
    expect(memo.element.value).toBe('');
    await content.setValue('new draft');
    await memo.setValue('CASE-247');
    expect(submit.element.disabled).toBe(true);
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(api.history.post).toHaveLength(1);

    const needsPassphrase = rejection.field === 'passphrase';
    api.onGet('/api/incoming/config').reply(200, {
      config: { enabled: true, recipients: [recipient], passphrase_input_required: needsPassphrase },
    });
    await wrapper.get('[data-testid="incoming-retry-settings"]').trigger('click');
    await flushPromises();
    expect(wrapper.find('[data-testid="incoming-retry-settings"]').exists()).toBe(false);
    expect(content.element.value).toBe('new draft');
    expect(memo.element.value).toBe('CASE-247');
    expect(submit.element.disabled).toBe(true);
    if (needsPassphrase) {
      await wrapper.get('[data-testid="incoming-passphrase-input"]').setValue(crypto.randomUUID() + 'aA1!');
    } else {
      await wrapper.get('[data-testid="confirm-recipient"]').trigger('click');
    }
    expect(submit.element.disabled).toBe(false);
    expect(api.history.post).toHaveLength(1);
  });

  it.each(changes)('lets the sender send again when the reloaded settings accept a rejected $rejection.field', async ({ rejection }) => {
    const { wrapper, submit, api } = await openForm(page, {});
    api.onPost('/api/incoming/secret').replyOnce(422, rejection);
    api.onGet('/api/incoming/config').networkError();
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(submit.element.disabled).toBe(true);

    api.onGet('/api/incoming/config').reply(200, {
      config: { enabled: true, recipients: [{ digest: 'abc', display_name: 'Support' }] },
    });
    const retry = wrapper.get<HTMLButtonElement>('[data-testid="incoming-retry-settings"]');
    retry.element.focus();
    await retry.trigger('click');
    dropFocus();
    await flushPromises();
    expect(wrapper.find('[data-testid="incoming-submission-error"]').exists()).toBe(false);
    expect(submit.element.disabled).toBe(false);
    expect(document.activeElement).toBe(wrapper.get('textarea').element);
    expect(api.history.post).toHaveLength(1);
  });

  it('retries a failed settings read without resending the rejected draft', async () => {
    const { wrapper, memo, submit, api } = await openForm(page, {});
    await memo.setValue('CASE-246');
    api.onPost('/api/incoming/secret').replyOnce(422, removed);
    api.onGet('/api/incoming/config').networkError();
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(submit.element.disabled).toBe(true);
    api.onGet('/api/incoming/config').reply(200, { config: { enabled: true, recipients: [billing] } });
    await wrapper.get('[data-testid="incoming-retry-settings"]').trigger('click');
    await flushPromises();
    expect(wrapper.get('#incoming-recipient').text()).toBe('Billing');
    expect(wrapper.get('textarea').element.value).toBe('example');
    expect(memo.element.value).toBe('CASE-246');
    expect(submit.element.disabled).toBe(true);
    expect(api.history.post).toHaveLength(1);
  });

  it.each([
    { reason: 'no replacement', status: 200, data: { config: { enabled: true, recipients: [] } }, rejection: removed },
    { reason: 'disabled', status: 200, data: { config: { enabled: false, recipients: [] } } },
    { reason: 'no recipients', status: 200, data: { config: { enabled: true, recipients: [] } } },
    {
      reason: 'blocked',
      status: 403,
      data: { entitlement: 'incoming_secrets', error: 'Unavailable' },
    },
  ])('lets the sender copy or discard the draft when delivery is $reason', async ({ status, data, rejection }) => {
    const { wrapper, api, submit, memo } = await openForm(page, {});
    if (rejection) await memo.setValue('CASE-246');
    api.onPost('/api/incoming/secret').replyOnce(422, rejection ?? {
      field: 'memo', error_key: 'api.incoming.errors.memo_required', error: 'Enter a reference.',
    });
    api.onGet('/api/incoming/config').reply(status, data);
    submit.element.focus();
    await wrapper.get('form').trigger('submit');
    dropFocus();
    await flushPromises();

    const draft = wrapper.find<HTMLTextAreaElement>('textarea[readonly]');
    expect(draft.exists()).toBe(true);
    expect(draft.element.value).toBe('example');
    expect(document.activeElement).toBe(draft.element);
    const reference = wrapper.find<HTMLInputElement>('input[readonly]');
    expect(reference.exists()).toBe(!!rejection);
    if (rejection) {
      expect(reference.element.value).toBe('CASE-246');
      expect(reference.element.labels?.[0].textContent).toContain('incoming.memo_label');
    }
    expect(wrapper.text()).toContain('incoming.unsent_draft');
    expect(wrapper.find('[data-testid="incoming-form"], #incoming-recipient, #incoming-memo').exists()).toBe(false);
    expect(wrapper.find('input[type="password"]').exists()).toBe(false);
    expect(wrapper.text()).not.toContain('incoming.upgrade_required_title');

    await wrapper.get('[data-testid="incoming-discard-draft"]').trigger('click');
    await flushPromises();
    expect(wrapper.find('textarea, input[readonly], [data-testid="incoming-form"]').exists()).toBe(false);
    expect(api.history.get).toHaveLength(2);
    expect(api.history.post).toHaveLength(1);
  });
});

it.each([
  { field: 'memo', error_key: 'api.incoming.errors.memo_required', error: 'Enter a reference.' },
  { field: 'recipient', error_key: 'api.incoming.errors.invalid_recipient', error: 'Choose again.' },
  { field: 'passphrase', error_key: 'api.secrets.errors.passphrase_required', error: 'Required.' },
])('ignores a late $field rejection while drafting on another page', async (rejection) => {
  const { wrapper, api, pinia, client } = await openForm(BrandedHomepage, {});
  const notices = useNotificationsStore();
  let rejectPrevious!: () => void;
  api.onPost('/api/incoming/secret').replyOnce(() => new Promise((resolve) => {
    rejectPrevious = () => resolve([422, rejection]);
  }));
  await wrapper.get('form').trigger('submit');
  await vi.waitFor(() => expect(api.history.post).toHaveLength(1));
  wrapper.unmount();

  const current = mount(IncomingForm, {
    attachTo: document.body,
    global: { plugins: [pinia, createTestI18n()], provide: { api: client } },
  });
  await flushPromises();
  await current.get('textarea').setValue('second draft');
  api.onGet('/api/incoming/config').reply(200, { config: { enabled: true, recipients: [] } });
  rejectPrevious();
  await flushPromises();

  expect(api.history.get).toHaveLength(2);
  expect(current.get('textarea').element.value).toBe('second draft');
  expect(current.get<HTMLInputElement>('#incoming-memo').element.required).toBe(false);
  expect(notices.message).toBe('incoming.previous_submission_rejected');
  expect(notices.severity).toBe('error');
});

describe('Clear Form on a custom domain', () => {
  it.each([
    { name: 'direct form', page: IncomingForm, recipients: [] },
    {
      name: 'branded homepage',
      page: BrandedHomepage,
      recipients: [{ digest: 'abc', display_name: 'Support' }],
    },
  ])('waits for settings before accepting a new draft on the $name', async ({ page, recipients }) => {
    const { wrapper, api, memo, submit } = await openForm(page, {
      ...ticket,
      passphrase_input_required: true,
    });
    await memo.setValue('CASE-246');
    let reply!: (response: [number, unknown]) => void;
    const pending = new Promise<[number, unknown]>((resolve) => { reply = resolve; });
    api.onGet('/api/incoming/config').reply(() => pending);

    const reset = wrapper.get<HTMLButtonElement>('[data-testid="incoming-form-reset"]');
    await reset.trigger('click');
    await flushPromises();
    const content = wrapper.get('textarea').element;
    expect(content.value).toBe('');
    expect(memo.element.value).toBe('');
    expect(content.disabled).toBe(true);
    expect(memo.element.disabled).toBe(true);
    expect(wrapper.get<HTMLInputElement>('input[type="password"]').element.disabled).toBe(true);
    expect(wrapper.get('#incoming-recipient').text()).toBe('Support');
    expect(wrapper.find('button#incoming-recipient').exists()).toBe(false);
    expect(submit.element.disabled).toBe(true);
    expect(reset.element.disabled).toBe(true);
    expect(reset.text()).toBe('incoming.loading_config');

    reply([200, { config: { enabled: false, recipients } }]);
    await flushPromises();
    expect(wrapper.find('textarea').exists()).toBe(false);
    expect(api.history.post).toHaveLength(0);
  });

  it('clears the automatic choice when the refreshed form offers several recipients', async () => {
    const { wrapper, api, submit } = await openForm(IncomingForm, {});
    api.onGet('/api/incoming/config').reply(200, {
      config: {
        enabled: true,
        recipients: [
          { digest: 'abc', display_name: 'Support' },
          { digest: 'def', display_name: 'Billing' },
        ],
      },
    });
    await wrapper.get('[data-testid="incoming-form-reset"]').trigger('click');
    await flushPromises();

    await wrapper.get('textarea').setValue('new draft');
    expect(submit.element.disabled).toBe(true);
    await wrapper.get('button#incoming-recipient').trigger('click');
    await wrapper.get('[role="option"]').trigger('click');
    expect(submit.element.disabled).toBe(false);
  });

  it('bounds the wait for settings and reopens the empty form on timeout', async () => {
    const { wrapper, api } = await openForm(IncomingForm, {});
    api.onGet('/api/incoming/config').timeoutOnce();
    await wrapper.get('[data-testid="incoming-form-reset"]').trigger('click');
    await flushPromises();

    expect(api.history.get.at(-1)?.timeout).toBe(10_000);
    expect(wrapper.get('textarea').element.disabled).toBe(false);
    expect(wrapper.get('textarea').element.value).toBe('');
  });

  it.each([200, 503])('allows a fresh draft after the settings request returns %i', async (status) => {
    const { wrapper, api, submit } = await openForm(IncomingForm, {});
    api.onGet('/api/incoming/config').reply(status, {
      config: { enabled: true, recipients: [{ digest: 'def', display_name: 'Billing' }], ...ticket },
    });
    const reset = wrapper.get<HTMLButtonElement>('[data-testid="incoming-form-reset"]');
    reset.element.focus();
    await reset.trigger('click');
    dropFocus();
    await flushPromises();

    expect(document.activeElement).toBe(reset.element);
    expect(reset.element.disabled).toBe(false);
    expect(wrapper.get('textarea').element.disabled).toBe(false);
    const memo = wrapper.get<HTMLInputElement>('#incoming-memo');
    expect(memo.element.disabled).toBe(false);
    expect(memo.element.required).toBe(status === 200);
    expect(wrapper.get('#incoming-recipient').text()).toBe(status === 200 ? 'Billing' : 'Support');
    await wrapper.get('textarea').setValue('new draft');
    await memo.setValue('CASE-247');
    expect(submit.element.disabled).toBe(false);
  });
});

describe('Incoming memo', () => {
  it.each([
    { name: 'direct form', page: IncomingForm },
    { name: 'branded homepage', page: BrandedHomepage },
  ])('puts the required field first on the $name and keeps the notice visible', async ({ page }) => {
    const { memo, submit, wrapper } = await openForm(page, ticket);
    expect(wrapper.get('dd#incoming-recipient').text()).toBe('Support');
    expect(wrapper.find('[data-testid="incoming-recipient-trigger"]').exists()).toBe(false);
    const fields = wrapper.findAll('#incoming-recipient, #incoming-memo, textarea');
    expect(fields[1].element).toBe(memo.element);
    expect(memo.element.required).toBe(true);
    expect(memo.element.labels?.[0]?.textContent).toContain('Ticket number');
    expect(memo.element.labels?.[0]?.textContent).toContain('*');
    expect(memo.attributes('aria-label')).toBeUndefined();
    expect(memo.element.placeholder).toBe(ticket.memo_prompt);
    expect(memo.attributes('maxlength')).toBeUndefined();
    expect(submit.element.disabled).toBe(true);
    expect(wrapper.find('#memo-error').exists()).toBe(false);
    for (const value of [' \u00a0\u0085', '<i></i>', '<br>', '&lt;b&gt;&lt;/b&gt;']) {
      await memo.setValue(value);
      expect(submit.element.disabled).toBe(true);
      expect(memo.attributes('aria-invalid')).toBe('true');
      expect(memo.attributes('aria-describedby')).toContain('memo-error');
      expect(memo.attributes('aria-describedby')).toContain('memo-notice');
      expect(wrapper.get('#memo-notice').text()).toBe('incoming.memo_notice');
    }
    await memo.setValue('CASE-246');
    expect(submit.element.disabled).toBe(false);
    expect(wrapper.find('#memo-error').exists()).toBe(false);
    expect(wrapper.get('#memo-notice').text()).toBe('incoming.memo_notice');
    await wrapper.get('[data-testid="incoming-form-reset"]').trigger('click');
    expect(memo.element.value).toBe('');
    expect(memo.element.required).toBe(true);
    expect(wrapper.find('#memo-error').exists()).toBe(false);
  });

  it('keeps optional translated defaults after the secret and counts Unicode code points', async () => {
    const { memo, submit, wrapper } = await openForm(IncomingForm, {
      memo_required: false, memo_label: null, memo_prompt: null,
    });
    expect(wrapper.findAll('#incoming-memo, textarea')[1].element).toBe(memo.element);
    expect(memo.element.required).toBe(false);
    expect(memo.element.labels?.[0]?.textContent?.trim()).toBe('incoming.memo_label');
    expect(memo.element.placeholder).toBe('incoming.memo_placeholder');
    expect(memo.attributes('aria-describedby')).toContain('memo-notice');
    expect(submit.element.disabled).toBe(false);
    await memo.setValue('🙂'.repeat(51));
    expect(wrapper.get('#memo-counter').text()).toBe('51 / 50');
    expect(submit.element.disabled).toBe(true);
    await memo.setValue('🙂'.repeat(50));
    expect(wrapper.get('#memo-counter').text()).toBe('50 / 50');
    expect(submit.element.disabled).toBe(false);
  });

  it.each(['custom', 'canonical'] as const)(
    'asks for plain text on a %s domain when a memo contains markup the server would strip',
    async (domain) => {
      const { memo, submit, wrapper } = await openForm(
        IncomingForm,
        { memo_required: false },
        domain
      );
      // Each of these reaches the server shorter than typed, or empty.
      for (const value of ['<CASE-246>', 'a<br>b', 'Tom &lt;tom@example.com&gt;', 'a&nbsp;b']) {
        await memo.setValue(value);
        expect(wrapper.get('#memo-error').text()).toBe('incoming.validation_reference_plain_text');
        expect(memo.attributes('aria-invalid')).toBe('true');
        expect(memo.attributes('aria-describedby')).toContain('memo-error');
        // The memo is optional: an error does not mark it as required.
        expect(memo.element.labels?.[0]?.textContent).not.toContain('*');
        expect(submit.element.disabled).toBe(true);
      }
      // Brackets and ampersands that form no tag or character reference stay.
      for (const value of ['CASE-246', 'R&D < 5', '<3 hearts', '']) {
        await memo.setValue(value);
        expect(wrapper.find('#memo-error').exists()).toBe(false);
        expect(submit.element.disabled).toBe(false);
      }
    }
  );

  it('retains input and shows a field error when the requirement changes before submission', async () => {
    const { wrapper, submit, api } = await openForm(IncomingForm, {});
    api.onPost('/api/incoming/secret').reply(422, {
      field: 'memo', error_key: 'api.incoming.errors.memo_required', error: 'Enter a reference.',
    });
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(wrapper.get('#memo-error').text()).toBe('Enter a reference.');
    expect(wrapper.get('textarea').element.value).toBe('example');
    expect(submit.element.disabled).toBe(true);
    await wrapper.get('#incoming-memo').setValue('CASE-246');
    expect(submit.element.disabled).toBe(false);
  });

  it('reports a failed retry after the sender corrects a rejected reference', async () => {
    const logs = captureAppLogs();
    const { wrapper, api } = await openForm(IncomingForm, {});
    api.onPost('/api/incoming/secret').replyOnce(422, {
      field: 'memo', error: 'Enter a reference.',
    });
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(wrapper.get('#memo-error').text()).toBe('Enter a reference.');
    expect(wrapper.find('[data-testid="incoming-submission-error"]').exists()).toBe(false);

    await wrapper.get('#incoming-memo').setValue('CASE-246');
    api.onPost('/api/incoming/secret').replyOnce(503);
    await wrapper.get('form').trigger('submit');
    await flushPromises();

    expect(api.history.post).toHaveLength(2);
    expect(logs.error).toHaveBeenCalledTimes(1);
    expect(wrapper.find('#memo-error').exists()).toBe(false);
    expect(wrapper.get('[data-testid="incoming-submission-error"]').text()).toBeTruthy();
  });

  // The control the sender used cannot take the focus back in these cases: the
  // submit button stays disabled until the memo is corrected, and a memo that
  // became required is another input, first in the form.
  it.each([
    { from: 'button[type="submit"]', settings: ticket, error_key: 'memo_invalid' },
    { from: 'button[type="submit"]', settings: {}, error_key: 'memo_required' },
    { from: '#incoming-memo', settings: {}, error_key: 'memo_required' },
  ])(
    'moves the focus from $from to the memo the server refused ($error_key)',
    async ({ from, settings, error_key }) => {
      const { wrapper, memo, api } = await openForm(IncomingForm, settings);
      let refuse!: () => void;
      api.onPost('/api/incoming/secret').reply(
        () =>
          new Promise((resolve) => {
            refuse = () =>
              resolve([
                422,
                { field: 'memo', error_key: `api.incoming.errors.${error_key}`, error: 'Refused.' },
              ]);
          })
      );
      await memo.setValue('Example case');
      wrapper.get<HTMLElement>(from).element.focus();
      await wrapper.get('form').trigger('submit');
      await vi.waitFor(() => expect(api.history.post).toHaveLength(1));
      dropFocus();

      refuse();
      await flushPromises();

      expect(wrapper.get('#memo-error').text()).toBe('Refused.');
      expect(document.activeElement).toBe(wrapper.get('#incoming-memo').element);
    }
  );

  it('reads the settings again after a requirement rejection and when the form is cleared', async () => {
    const { wrapper, api } = await openForm(IncomingForm, {});
    const settings = (memo: Record<string, unknown>) => ({
      config: { enabled: true, recipients: [{ digest: 'abc', display_name: 'Support' }], ...memo },
    });
    api.onPost('/api/incoming/secret').reply(422, {
      field: 'memo', error_key: 'api.incoming.errors.memo_required', error: 'Enter a reference.',
    });
    api.onGet('/api/incoming/config').reply(200, settings(ticket));
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    const memo = wrapper.get<HTMLInputElement>('#incoming-memo');
    expect(memo.element.required).toBe(true);
    expect(memo.element.labels?.[0]?.textContent).toContain('Ticket number');
    expect(memo.element.placeholder).toBe(ticket.memo_prompt);
    expect(wrapper.get('#memo-error').text()).toBe('Enter a reference.');
    expect(wrapper.get('textarea').element.value).toBe('example');

    // The owner lifts the requirement. A cleared form starts from the
    // current settings, not from the earlier rejection.
    api.onGet('/api/incoming/config').reply(200, settings({}));
    await wrapper.get('[data-testid="incoming-form-reset"]').trigger('click');
    await flushPromises();
    expect(wrapper.get<HTMLInputElement>('#incoming-memo').element.required).toBe(false);
    expect(wrapper.find('#memo-error').exists()).toBe(false);
  });

  it('keeps requiring the memo when the settings cannot be read after a rejection', async () => {
    const { wrapper, submit, api } = await openForm(IncomingForm, {});
    api.onPost('/api/incoming/secret').reply(422, {
      field: 'memo', error_key: 'api.incoming.errors.memo_required', error: 'Enter a reference.',
    });
    api.onGet('/api/incoming/config').networkError();
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(api.history.get.at(-1)?.timeout).toBe(10_000);
    const memo = wrapper.get<HTMLInputElement>('#incoming-memo');
    expect(memo.element.required).toBe(true);
    expect(wrapper.get('textarea').element.value).toBe('example');
    await wrapper.get('[data-testid="incoming-form-reset"]').trigger('click');
    await flushPromises();
    expect(wrapper.find('[data-testid="incoming-config-error"]').exists()).toBe(false);
    expect(wrapper.get<HTMLInputElement>('#incoming-memo').element.required).toBe(true);
    expect(submit.element.disabled).toBe(true);
  });

  it('keeps the main site memo optional with the native limit and no domain copy', async () => {
    const { memo, submit, wrapper } = await openForm(IncomingForm, ticket, 'canonical');
    // The visible label names the field; the placeholder must not replace it.
    expect(memo.attributes('aria-label')).toBeUndefined();
    expect(memo.element.labels?.[0]?.textContent?.trim()).toBe('incoming.memo_label');
    expect(memo.element.required).toBe(false);
    expect(memo.element.maxLength).toBe(50);
    expect(memo.element.placeholder).toBe('incoming.memo_placeholder');
    expect(wrapper.find('#memo-notice').exists()).toBe(false);
    expect(wrapper.find('#memo-counter').exists()).toBe(false);
    expect(submit.element.disabled).toBe(false);
  });

  it('keeps a server rejection visible on blur until the sender edits the reference', async () => {
    const { wrapper, memo, submit, api } = await openForm(IncomingForm, ticket);
    api.onPost('/api/incoming/secret').reply(422, {
      field: 'memo', error_key: 'api.incoming.errors.memo_invalid', error: 'Use plain text.',
    });
    await memo.setValue('Example case');
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    await memo.trigger('blur');
    expect(wrapper.get('#memo-error').text()).toBe('Use plain text.');
    expect(submit.element.disabled).toBe(true);
    await memo.setValue('CASE-246');
    expect(wrapper.find('#memo-error').exists()).toBe(false);
    expect(submit.element.disabled).toBe(false);
  });

  it.each(['custom', 'canonical'] as const)(
    'confirms submission on a %s domain without promising delivery',
    async (domain) => {
      await setupTestPinia();
      useBootstrapStore().$patch({ domain_strategy: domain, display_domain: 'share.example.org' });
      document.title = 'Secret Sent Successfully - share.example.org';
      const wrapper = mount(IncomingSuccess, { global: { plugins: [createTestI18n()] } });
      expect(wrapper.get('h1').text()).toBe('incoming.submitted_title');
      expect(wrapper.text()).toContain('incoming.submitted_description');
      expect(wrapper.text()).not.toContain('incoming.success_description');
      expect(document.title).toBe('incoming.submitted_title - share.example.org');
    }
  );

  it.each([
    [undefined, true],
    [false, false],
  ])(
    'offers the receipt on the confirmation page with ui.capabilities.receipt %s: %s',
    async (receipt, offered) => {
      await setupTestPinia();
      useBootstrapStore().$patch({ ui: { enabled: true, capabilities: { receipt } } });
      // The tip needs its message: without one, the link inside it is not rendered.
      const i18n = createTestI18n();
      const messages = i18n.global as unknown as {
        setLocaleMessage: (locale: string, message: unknown) => void;
      };
      messages.setLocaleMessage('en', {
        incoming: { end_of_experience_suggestion: 'Save your {receipt}.' },
      });
      const wrapper = mount(IncomingSuccess, { global: { plugins: [i18n] } });

      expect(wrapper.find('button[title="Open receipt in new window"]').exists()).toBe(offered);
      expect(wrapper.find('a[href="/receipt/example"]').exists()).toBe(offered);
      expect(wrapper.text().includes('Save your')).toBe(offered);
      // This line sends the sender to the receipt for the status of the secret.
      expect(wrapper.text().includes('incoming.submitted_description')).toBe(offered);
      expect(wrapper.get('[data-testid="incoming-reference-id"]').text()).toBe('example');
      expect(wrapper.find('[data-testid="incoming-copy-reference-btn"]').exists()).toBe(true);
    }
  );

  it('titles the confirmation route without promising delivery', () => {
    const route = incomingRoutes.find((candidate) => candidate.name === 'IncomingSuccess');
    expect(route?.meta?.title).toBe('Secret submitted');
  });
});
