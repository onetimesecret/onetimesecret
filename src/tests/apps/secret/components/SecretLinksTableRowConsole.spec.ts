// src/tests/apps/secret/components/SecretLinksTableRowConsole.spec.ts
//
// RISK-2026-08-14-M10: a guest's secret identifier is kept in memory only, so
// a record restored from sessionStorage after a reload has none. The row then
// offers the receipt page (which shows the share link) instead of building a
// broken /secret/undefined link.

import SecretLinksTable from '@/apps/secret/components/SecretLinksTable.vue';
import SecretReceiptTable from '@/apps/secret/components/SecretReceiptTable.vue';
import SecretLinksTableRowConsole from '@/apps/secret/components/SecretLinksTableRowConsole.vue';
import SecretLinksTableRowLedger from '@/apps/secret/components/SecretLinksTableRowLedger.vue';
import SecretLinksTableRowSlotMachine from '@/apps/secret/components/SecretLinksTableRowSlotMachine.vue';
import SecretLinksTableRowTimeline from '@/apps/secret/components/SecretLinksTableRowTimeline.vue';
import SecretReceiptTableItem from '@/apps/secret/components/SecretReceiptTableItem.vue';
import { ReceiptState, type ReceiptList } from '@/schemas/shapes/v3/receipt';
import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { createTestingPinia } from '@pinia/testing';
import { createRealI18n, createTestI18n } from '@tests/setup';
import { captureConsole } from '@tests/utils/appLogs';
import { flushPromises, mount } from '@vue/test-utils';
import { readFileSync } from 'fs';
import { resolve } from 'path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { Component } from 'vue';

vi.mock('vue-router', () => ({
  matchedRouteKey: Symbol(),
  useRouter: vi.fn(() => ({ push: vi.fn() })),
}));

const RouterLinkStub = {
  name: 'RouterLink',
  props: ['to'],
  template: '<a :href="to"><slot /></a>',
};

const OIconStub = { name: 'OIcon', template: '<span class="icon-stub" />' };

function createRecord(overrides: Partial<RecentSecretRecord> = {}): RecentSecretRecord {
  return {
    id: 'rec-1',
    extid: 'receipt-extid-1',
    shortid: 'sec12345',
    secretExtid: 'secret-extid-1',
    hasPassphrase: false,
    ttl: 3600,
    createdAt: new Date(),
    shareDomain: undefined,
    isPreviewed: false,
    isRevealed: false,
    isBurned: false,
    isExpired: false,
    isDestroyed: false,
    source: 'local',
    originalRecord: {} as RecentSecretRecord['originalRecord'],
    ...overrides,
  };
}

/** A /recent row's receipt with the same share link as createRecord(). */
function createReceipt(overrides: Partial<ReceiptList> = {}): ReceiptList {
  const now = new Date();
  return {
    identifier: 'receipt-extid-1',
    key: 'receipt-extid-1',
    shortid: 'rcpt1234',
    state: ReceiptState.NEW,
    created: now,
    updated: now,
    shared: null,
    previewed: null,
    revealed: null,
    burned: null,
    secret_ttl: 3600,
    receipt_ttl: 7200,
    lifespan: 3600,
    secret_shortid: 'sec12345',
    secret_identifier: 'secret-extid-1',
    recipients: null,
    share_domain: null,
    has_passphrase: false,
    is_previewed: false,
    is_revealed: false,
    is_burned: false,
    is_destroyed: false,
    is_expired: false,
    is_orphaned: false,
    memo: null,
    show_recipients: false,
    ...overrides,
  };
}

function mountRow(
  record: RecentSecretRecord,
  component = SecretLinksTableRowConsole,
  onUpdateMemo?: (id: string, memo: string) => void,
  i18n = createTestI18n()
) {
  return mount(component, {
    props: { record, index: 1, isLast: true, 'onUpdate:memo': onUpdateMemo },
    global: {
      plugins: [
        i18n,
        createTestingPinia({
          createSpy: vi.fn,
          initialState: { bootstrap: { site_host: 'onetimesecret.com' } },
        }),
      ],
      stubs: { RouterLink: RouterLinkStub, OIcon: OIconStub, Transition: false },
    },
  });
}

describe.each(['console', 'ledger', 'slotmachine', 'timeline'] as const)(
  '%s row memo input composition',
  (variant) => {
    beforeEach(() => {
      vi.stubGlobal(
        'IntersectionObserver',
        class {
          observe() {}
          disconnect() {}
        }
      );
    });

    afterEach(() => vi.unstubAllGlobals());

    it.each([
      { key: 'Enter', isComposing: true, keyCode: 0 },
      { key: 'Escape', isComposing: true, keyCode: 0 },
      { key: 'Enter', isComposing: false, keyCode: 229 },
    ])('lets the input method handle $key (composing=$isComposing, code=$keyCode)', async ({
      key,
      isComposing,
      keyCode,
    }) => {
      const { default: Row } = await import('@/apps/secret/components/SecretLinksTableRow.vue');
      const record = createRecord({ memo: 'original memo' });
      const wrapper = mount(Row, {
        props: { record, index: 1, isLast: true, variant },
        global: {
          plugins: [
            createTestI18n(),
            createTestingPinia({
              createSpy: vi.fn,
              initialState: { bootstrap: { site_host: 'onetimesecret.com' } },
            }),
          ],
          stubs: { RouterLink: RouterLinkStub, OIcon: OIconStub, Transition: false },
        },
      });

      try {
        await vi.dynamicImportSettled();
        await wrapper.get('button[class~="group/memo"]').trigger('click');
        const selector = 'input[type="text"]';
        const editor = wrapper.get<HTMLInputElement>(selector);
        await editor.setValue('memo');
        editor.element.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
        editor.element.value = 'memo 日本';
        editor.element.dispatchEvent(
          new InputEvent('input', {
            bubbles: true,
            data: '日本',
            isComposing: true,
            inputType: 'insertCompositionText',
          })
        );

        const finishComposition = () => editor.element.dispatchEvent(
          new CompositionEvent('compositionend', { bubbles: true, data: '日本' })
        );
        // The legacy boundary event arrives after compositionend.
        if (!isComposing) finishComposition();
        const composingKey = new KeyboardEvent('keydown', {
          key,
          isComposing,
          bubbles: true,
          cancelable: true,
        });
        if (keyCode === 229) Object.defineProperty(composingKey, 'keyCode', { value: keyCode });
        editor.element.dispatchEvent(composingKey);
        await wrapper.vm.$nextTick();

        expect({
          open: wrapper.find(selector).exists(),
          saves: wrapper.emitted('update:memo'),
          prevented: composingKey.defaultPrevented,
        }).toEqual({ open: true, saves: undefined, prevented: false });
        expect(editor.element.value).toBe('memo 日本');

        if (isComposing) finishComposition();
        const ordinaryKey = new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true });
        editor.element.dispatchEvent(ordinaryKey);
        await wrapper.vm.$nextTick();

        expect(ordinaryKey.defaultPrevented).toBe(key === 'Enter');
        expect(wrapper.find(selector).exists()).toBe(false);
        expect(wrapper.emitted('update:memo')).toEqual(
          key === 'Enter' ? [[record.id, 'memo 日本']] : undefined
        );
      } finally {
        wrapper.unmount();
      }
    });
  }
);

describe('SecretLinksTableRowConsole share link (M10)', () => {
  let writeText: ReturnType<typeof vi.fn>;

  beforeEach(() => {
    vi.stubGlobal(
      'IntersectionObserver',
      class {
        observe() {}
        disconnect() {}
      }
    );
    writeText = vi.fn().mockResolvedValue(undefined);
    Object.defineProperty(navigator, 'clipboard', { value: { writeText }, configurable: true });
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it('hides the receipt watermark while the editor is open below the receipt details', async () => {
    const wrapper = mountRow(createRecord({ shortid: 'j8ma', memo: 'Handoff' }));
    const button = 'button[class~="group/memo"]';
    expect(wrapper.text()).toContain('j8ma');
    await wrapper.get(button).trigger('click');

    const input = wrapper.get('input[type="text"]');
    const time = wrapper.get('time').element;
    expect(time.compareDocumentPosition(input.element) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(wrapper.text()).not.toContain('j8ma');
    await input.trigger('keydown', { key: 'Escape' });
    expect(wrapper.text()).toContain('j8ma');
    wrapper.unmount();
  });

  it('offers copy and open when the secret identifier is in memory', async () => {
    const wrapper = mountRow(createRecord());

    const open = wrapper.find('a[target="_blank"]');
    expect(open.attributes('href')).toBe('https://onetimesecret.com/secret/secret-extid-1');
    expect(wrapper.find('[data-test-id="receipt-fallback"]').exists()).toBe(false);

    const copy = wrapper.findAll('button').find((b) => b.text().includes('COPY'));
    await copy!.trigger('click');
    expect(writeText).toHaveBeenCalledWith('https://onetimesecret.com/secret/secret-extid-1');
  });

  it('translates the expiry and age of an existing guest row when the language changes', async () => {
    const messages = (locale: string) =>
      JSON.parse(readFileSync(resolve('generated/locales', `${locale}.json`), 'utf8'));
    const i18n = createRealI18n({ en: messages('en'), fr_FR: messages('fr_FR') });
    const record = createRecord({ ttl: 604800, createdAt: new Date(Date.now() - 120_000) });
    const wrapper = mountRow(record, SecretLinksTableRowConsole, undefined, i18n);

    try {
      expect(wrapper.text()).toContain('Expires in 7 days');
      expect(wrapper.text()).toContain('2 minutes ago');
      wrapper.vm.$i18n.locale = 'fr_FR';
      await wrapper.vm.$nextTick();
      expect(wrapper.text()).toContain('Expire dans 7 jours');
      expect(wrapper.text()).toContain('il y a 2 minutes');
      await wrapper.setProps({ record: { ...record, ttl: 3600 } });
      expect(wrapper.text()).toContain('Expire dans 1 heure');
      await wrapper.setProps({ record: { ...record, ttl: 60 } });
      expect(wrapper.text()).toContain('Expire dans 1 minute');
      await wrapper.setProps({ record: { ...record, ttl: 2 } });
      expect(wrapper.text()).toContain('Expire dans 2 secondes');
      wrapper.vm.$i18n.locale = 'en';
      await wrapper.setProps({ record: { ...record, ttl: 60 } });
      expect(wrapper.text()).toContain('Expires in 1 minute');
    } finally {
      wrapper.unmount();
    }
  });

  it('labels the original duration on a six-day-old API receipt as its lifespan', async () => {
    const messages = (locale: string) =>
      JSON.parse(readFileSync(resolve('generated/locales', `${locale}.json`), 'utf8'));
    const createdAt = new Date(Date.now() - 6 * 86400_000);
    const record = createRecord({ source: 'api', ttl: 604800, createdAt });
    const i18n = createRealI18n({ en: messages('en'), fr_FR: messages('fr_FR') });
    const wrapper = mountRow(record, SecretLinksTableRowConsole, undefined, i18n);
    try {
      expect(wrapper.text()).toContain('Lifespan: 7 days');
      expect(wrapper.text()).not.toContain('Expires in 7 days');
      wrapper.vm.$i18n.locale = 'fr_FR';
      await wrapper.vm.$nextTick();
      expect(wrapper.text()).toContain('Durée de vie: 7 jours');
    } finally {
      wrapper.unmount();
    }
  });

  it.each([
    { label: 'viewed:', flags: { isRevealed: true }, ttl: 7200 },
    { label: 'destroyed:', flags: { isBurned: true }, ttl: 7200 },
    { label: 'viewed:', flags: { isRevealed: true }, ttl: -1 },
    { label: 'destroyed:', flags: { isBurned: true }, ttl: 0 },
    { label: 'web.STATUS.expired:', flags: { isExpired: true }, ttl: 3600 },
  ])(
    'shows the event time beside $label after a refresh (TTL $ttl)',
    async ({ label, flags, ttl }) => {
      const createdAt = new Date(Date.now() - 3_720_000);
      const terminalAt = new Date(createdAt.getTime() + 3_600_000);
      const active = createRecord({ source: 'api', createdAt });
      const wrapper = mountRow(active);
      try {
        expect(wrapper.get('time').attributes('datetime')).toBe(createdAt.toISOString());
        await wrapper.setProps({
          record: { ...active, ...flags, ttl, isDestroyed: true, terminalAt },
        });
        expect(wrapper.text()).toContain(label);
        expect(wrapper.get('time').attributes('datetime')).toBe(terminalAt.toISOString());
        expect(wrapper.get('time').text()).toBe('2 minutes ago');
        wrapper.vm.$i18n.locale = 'fr_FR';
        await wrapper.vm.$nextTick();
        expect(wrapper.get('time').text()).toBe('il y a 2 minutes');
      } finally {
        wrapper.unmount();
      }
    }
  );

  it.each(['local', 'api'] as const)('omits a missing %s reveal time', (source) => {
    const wrapper = mountRow(createRecord({ source, isRevealed: true, isDestroyed: true }));
    expect(wrapper.text()).toContain('REVEALED');
    expect(wrapper.text()).not.toContain('viewed:');
    expect(wrapper.find('time').exists()).toBe(false);
    wrapper.unmount();
  });

  it('replaces the last seconds and both share actions with the guest expiry time', async () => {
    const record = createRecord({ ttl: 1 });
    const english = JSON.parse(
      readFileSync(resolve(process.cwd(), 'generated/locales/en.json'), 'utf-8')
    );
    const i18n = createRealI18n({ en: english });
    const wrapper = mountRow(record, SecretLinksTableRowConsole, undefined, i18n);
    expect(wrapper.text()).toContain('1 second');
    expect(wrapper.find('a[target="_blank"]').exists()).toBe(true);
    expect(wrapper.text()).toContain('[ COPY ]');

    const expiredAt = new Date(record.createdAt.getTime() + 60_000);
    await wrapper.setProps({
      record: { ...record, ttl: 0, isExpired: true, isDestroyed: true, terminalAt: expiredAt },
    });
    expect(wrapper.find('a[target="_blank"]').exists()).toBe(false);
    expect(wrapper.text()).not.toContain('[ COPY ]');
    expect(wrapper.text()).toContain('EXPIRED');
    expect(wrapper.get('time').attributes('datetime')).toBe(expiredAt.toISOString());
    wrapper.unmount();
  });

  it('links to the receipt instead when the record has no secret identifier', () => {
    const wrapper = mountRow(createRecord({ secretExtid: undefined }));

    const fallback = wrapper.find('[data-test-id="receipt-fallback"]');
    expect(fallback.exists()).toBe(true);
    expect(fallback.attributes('href')).toBe('/receipt/receipt-extid-1');
    expect(wrapper.find('a[target="_blank"]').exists()).toBe(false);
    expect(wrapper.html()).not.toContain('/secret/undefined');
    expect(wrapper.findAll('button').some((b) => b.text().includes('COPY'))).toBe(false);
  });
});

// Every row that copies a share link (the four homepage variants and the
// /recent row) goes through useShareLinkCopy: a refused copy is shown to the
// user, a successful one reaches a screen reader, and the reset timer is gone
// with the row.
describe.each([
  ['Console', SecretLinksTableRowConsole],
  ['Ledger', SecretLinksTableRowLedger],
  ['SlotMachine', SecretLinksTableRowSlotMachine],
  ['Timeline', SecretLinksTableRowTimeline],
  ['SecretReceiptTableItem', SecretReceiptTableItem],
] as const)('%s copy button', (name, component) => {
  let writeText: ReturnType<typeof vi.fn>;

  function mountCopyRow() {
    const props: Record<string, unknown> =
      name === 'SecretReceiptTableItem'
        ? { secretReceipt: createReceipt(), index: 1, isLast: true }
        : { record: createRecord(), index: 1, isLast: true };
    const wrapper = mount(component as Component, {
      props,
      global: {
        plugins: [
          createTestI18n(),
          createTestingPinia({
            createSpy: vi.fn,
            initialState: { bootstrap: { site_host: 'onetimesecret.com' } },
          }),
        ],
        stubs: { RouterLink: RouterLinkStub, OIcon: OIconStub, Transition: false },
      },
    });
    const copy = wrapper
      .findAll('button')
      .find((b) => b.attributes('title') === 'web.LABELS.copy_to_clipboard')!;
    return { wrapper, copy, notifications: useNotificationsStore() };
  }

  beforeEach(() => {
    vi.stubGlobal(
      'IntersectionObserver',
      class {
        observe() {}
        disconnect() {}
      }
    );
    writeText = vi.fn().mockResolvedValue(undefined);
    Object.defineProperty(navigator, 'clipboard', { value: { writeText }, configurable: true });
  });

  afterEach(() => {
    vi.clearAllTimers();
    vi.useRealTimers();
    vi.unstubAllGlobals();
  });

  it('announces a successful copy in a status element', async () => {
    const { wrapper, copy, notifications } = mountCopyRow();
    const status = wrapper.get('[role="status"]');
    expect(status.attributes('role')).toBe('status');
    expect(status.classes()).toContain('sr-only');
    expect(status.text()).toBe('');

    await copy.trigger('click');
    await flushPromises();

    expect(writeText).toHaveBeenCalledExactlyOnceWith(
      'https://onetimesecret.com/secret/secret-extid-1'
    );
    expect(status.text()).toBe('web.COMMON.copied_to_clipboard');
    expect(wrapper.emitted('copy')).toHaveLength(1);
    expect(notifications.show).not.toHaveBeenCalled();
    wrapper.unmount();
  });

  it('shows a message when the copy is refused', async () => {
    const errors = captureConsole('error');
    writeText.mockRejectedValueOnce(new DOMException('denied', 'NotAllowedError'));
    const { wrapper, copy, notifications } = mountCopyRow();

    await copy.trigger('click');
    await flushPromises();

    expect(notifications.show).toHaveBeenCalledExactlyOnceWith(
      'web.receipt.copy_link_failed',
      'error',
      'top'
    );
    expect(wrapper.get('[role="status"]').text()).toBe('');
    expect(wrapper.emitted('copy')).toBeUndefined();
    expect(errors).toHaveBeenCalledOnce();
    wrapper.unmount();
  });

  it('clears the previous success while retrying and after a denial', async () => {
    const errors = captureConsole('error');
    const { wrapper, copy, notifications } = mountCopyRow();
    const status = wrapper.get('[role="status"]');
    await copy.trigger('click');
    await flushPromises();
    expect(status.text()).toBe('web.COMMON.copied_to_clipboard');

    let deny!: () => void;
    writeText.mockReturnValueOnce(
      new Promise<void>((_, reject) => {
        deny = () => reject(new DOMException('denied', 'NotAllowedError'));
      })
    );
    await copy.trigger('click');
    expect(status.text()).toBe('');
    deny();
    await flushPromises();

    expect(status.text()).toBe('');
    expect(wrapper.emitted('copy')).toHaveLength(1);
    expect(notifications.show).toHaveBeenCalledExactlyOnceWith(
      'web.receipt.copy_link_failed',
      'error',
      'top'
    );
    expect(errors).toHaveBeenCalledOnce();
    wrapper.unmount();
  });

  it('leaves no timer behind when the row is removed after a copy', async () => {
    const { wrapper, copy } = mountCopyRow();
    // Exclude unrelated timers from test app startup.
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });

    await copy.trigger('click');
    await flushPromises();
    expect(vi.getTimerCount()).toBe(1);

    wrapper.unmount();

    expect(vi.getTimerCount()).toBe(0);
  });
});

describe.each(['dashboard', 'recent'])('%s receipt list copy feedback', (page) => {
  const writeText = vi.fn<() => Promise<void>>();

  beforeEach(() => {
    writeText.mockReset().mockResolvedValue(undefined);
    vi.stubGlobal('navigator', { clipboard: { writeText } });
    vi.stubGlobal(
      'IntersectionObserver',
      class {
        observe() {}
        disconnect() {}
      }
    );
  });

  afterEach(() => {
    vi.useRealTimers();
    vi.unstubAllGlobals();
  });

  function mountList() {
    const global = {
      plugins: [
        createTestI18n(),
        createTestingPinia({
          createSpy: vi.fn,
          initialState: { bootstrap: { site_host: 'onetimesecret.com' } },
        }),
      ],
      stubs: {
        SecretLinksTableRow: SecretLinksTableRowConsole,
        RouterLink: RouterLinkStub,
        OIcon: OIconStub,
        Transition: false,
      },
    };
    const ids = ['a', 'b'];
    const wrapper =
      page === 'dashboard'
        ? mount(SecretLinksTable, {
            global,
            props: { records: ids.map((id) => createRecord({ id, extid: id, secretExtid: id })) },
          })
        : mount(SecretReceiptTable, {
            global,
            props: {
              pendingReceipts: ids.map((id) =>
                createReceipt({ identifier: id, secret_identifier: id })
              ),
              revealedReceipts: [],
              isLoading: false,
            },
          });
    const buttons = wrapper.findAll('button[title="web.LABELS.copy_to_clipboard"]');
    expect(buttons).toHaveLength(2);
    const copy = async (index: number) => {
      await buttons[index].trigger('click');
      await flushPromises();
    };
    const indicators = () => buttons.map((button) => button.text().includes('COPIED'));
    const statuses = () => wrapper.findAll('li [role="status"]').map((status) => status.text());
    return { wrapper, copy, indicators, statuses, notifications: useNotificationsStore() };
  }

  it('confirms only the next row for a full two seconds', async () => {
    const { wrapper, copy, indicators, statuses } = mountList();
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    await copy(0);
    expect(indicators()).toEqual([true, false]);
    await vi.advanceTimersByTimeAsync(155);
    await copy(1);
    expect(writeText).toHaveBeenCalledTimes(2);
    expect(indicators()).toEqual([false, true]);
    expect(statuses()).toEqual(['', 'web.COMMON.copied_to_clipboard']);
    await vi.advanceTimersByTimeAsync(1845);
    expect(indicators()).toEqual([false, true]);
    await vi.advanceTimersByTimeAsync(155);
    expect(statuses()).toEqual(['', '']);
    wrapper.unmount();
  });

  it('clears the first confirmation even if the next row is refused', async () => {
    const errors = captureConsole('error');
    const { wrapper, copy, indicators, statuses, notifications } = mountList();
    await copy(0);
    writeText.mockRejectedValueOnce(new DOMException('denied', 'NotAllowedError'));
    await copy(1);
    expect(indicators()).toEqual([false, false]);
    expect(statuses()).toEqual(['', '']);
    expect(notifications.show).toHaveBeenCalledExactlyOnceWith(
      'web.receipt.copy_link_failed',
      'error',
      'top'
    );
    expect(errors).toHaveBeenCalledOnce();
    wrapper.unmount();
  });

  it('ignores an earlier denial after a different row succeeds', async () => {
    const errors = captureConsole('error');
    const { wrapper, copy, indicators, statuses, notifications } = mountList();
    let deny!: () => void;
    writeText.mockReturnValueOnce(
      new Promise<void>((_, reject) => {
        deny = () => reject(new DOMException('denied', 'NotAllowedError'));
      })
    );
    await copy(0);
    await copy(1);
    deny();
    await flushPromises();
    expect(errors).toHaveBeenCalledOnce();
    expect(notifications.show).not.toHaveBeenCalled();
    expect(indicators()).toEqual([false, true]);
    expect(statuses()).toEqual(['', 'web.COMMON.copied_to_clipboard']);
    wrapper.unmount();
  });

  it('retires an uncertain confirmation if an older write succeeds last', async () => {
    const { wrapper, copy, indicators, statuses } = mountList();
    let finish!: () => void;
    writeText.mockReturnValueOnce(
      new Promise<void>((resolve) => {
        finish = resolve;
      })
    );
    await copy(0);
    await copy(1);
    expect(indicators()).toEqual([false, true]);
    finish();
    await flushPromises();
    expect(indicators()).toEqual([false, false]);
    expect(statuses()).toEqual(['', '']);
    wrapper.unmount();
  });
});

// The padlock explanation is the one SecretReceiptTableItem shows on /recent
// (EncryptionBadge): dismissible with Escape, placed against the row header
// and free to wrap.
describe('SecretLinksTableRowConsole encryption hint', () => {
  const badgeSelector = '[role="img"][tabindex="0"]';
  const hintSelector = `${badgeSelector} > div`;

  beforeEach(() => {
    vi.stubGlobal(
      'IntersectionObserver',
      class {
        observe() {}
        disconnect() {}
      }
    );
  });

  afterEach(() => vi.unstubAllGlobals());

  it.each(['focus', 'mouseenter'])('dismisses the hint after %s on Escape', async (event) => {
    const wrapper = mountRow(createRecord({ hasPassphrase: true }));
    try {
      const badge = wrapper.get(badgeSelector);
      await badge.trigger(event);
      expect(wrapper.get(hintSelector).text()).toContain('web.LABELS.passphrase_protected');

      window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', isComposing: true }));
      await wrapper.vm.$nextTick();
      expect(wrapper.find(hintSelector).exists()).toBe(true);

      window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }));
      await vi.waitFor(() => expect(wrapper.find(hintSelector).exists()).toBe(false));
      expect(badge.attributes('aria-label')).toContain('web.LABELS.passphrase_protected');
    } finally {
      wrapper.unmount();
    }
  });

  it('aligns the hint with the row header and lets long labels wrap', async () => {
    const wrapper = mountRow(createRecord());
    try {
      await wrapper.get(badgeSelector).trigger('focus');
      const classes = wrapper.get(hintSelector).classes();

      expect(classes).toEqual(expect.arrayContaining(['start-0', 'w-max', 'max-w-full']));
      expect(classes).not.toContain('whitespace-nowrap');
      expect(classes).not.toContain('-top-8');
      // The badge is not the containing block; the header line is.
      expect(wrapper.get(badgeSelector).classes()).not.toContain('relative');
    } finally {
      wrapper.unmount();
    }
  });

  it('hides the hint when the pointer leaves the header, unless the padlock has focus', async () => {
    const host = document.createElement('div');
    document.body.append(host);
    const wrapper = mount(SecretLinksTableRowConsole, {
      attachTo: host,
      props: { record: createRecord(), index: 1, isLast: true },
      global: {
        plugins: [
          createTestI18n(),
          createTestingPinia({
            createSpy: vi.fn,
            initialState: { bootstrap: { site_host: 'onetimesecret.com' } },
          }),
        ],
        stubs: { RouterLink: RouterLinkStub, OIcon: OIconStub, Transition: false },
      },
    });
    try {
      const badge = wrapper.get<HTMLElement>(badgeSelector);
      const header = badge.element.parentElement!;

      await badge.trigger('mouseenter');
      expect(wrapper.find(hintSelector).exists()).toBe(true);
      header.dispatchEvent(new MouseEvent('mouseleave'));
      await vi.waitFor(() => expect(wrapper.find(hintSelector).exists()).toBe(false));

      badge.element.focus();
      await wrapper.vm.$nextTick();
      expect(wrapper.find(hintSelector).exists()).toBe(true);
      header.dispatchEvent(new MouseEvent('mouseleave'));
      await wrapper.vm.$nextTick();
      expect(wrapper.find(hintSelector).exists()).toBe(true);
    } finally {
      wrapper.unmount();
      host.remove();
    }
  });
});

describe.each([
  ['Console', SecretLinksTableRowConsole],
  ['Ledger', SecretLinksTableRowLedger],
  ['SlotMachine', SecretLinksTableRowSlotMachine],
  ['Timeline', SecretLinksTableRowTimeline],
] as const)('%s row memo editor', (_name, component) => {
  const memoButton = 'button[class~="group/memo"]';
  const memoInput = 'input[type="text"]';

  beforeEach(() => {
    vi.stubGlobal(
      'IntersectionObserver',
      class {
        observe() {}
        disconnect() {}
      }
    );
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it('emits once when the Enter save listener triggers blur synchronously', async () => {
    const record = createRecord({ memo: 'existing memo' });
    const onUpdateMemo = vi.fn<(id: string, memo: string) => void>();
    const wrapper = mountRow(record, component, onUpdateMemo);
    await wrapper.get(memoButton).trigger('click');
    const input = wrapper.get<HTMLInputElement>(memoInput);
    await input.setValue('  changed memo  ');

    // Deliver blur while the Enter handler is still calling its listeners.
    onUpdateMemo.mockImplementationOnce(() => {
      input.element.dispatchEvent(new FocusEvent('blur'));
    });
    await input.trigger('keydown', { key: 'Enter' });

    expect(onUpdateMemo.mock.calls).toEqual([[record.id, 'changed memo']]);
    expect(wrapper.find(memoInput).exists()).toBe(false);
    wrapper.unmount();
  });

  it('cancels with Escape, ignores unchanged text, and saves the next edit on blur', async () => {
    const record = createRecord({ memo: 'existing memo' });
    const wrapper = mountRow(record, component);
    await wrapper.get(memoButton).trigger('click');
    const canceled = wrapper.get<HTMLInputElement>(memoInput);
    await canceled.setValue('discard this draft');
    const finishCancel = canceled.trigger('keydown', { key: 'Escape' });
    canceled.element.dispatchEvent(new FocusEvent('blur'));
    await finishCancel;
    expect(wrapper.emitted('update:memo')).toBeUndefined();

    await wrapper.get(memoButton).trigger('click');
    const unchanged = wrapper.get<HTMLInputElement>(memoInput);
    expect(unchanged.element.value).toBe('existing memo');
    await unchanged.setValue('  existing memo  ');
    await unchanged.trigger('keydown', { key: 'Enter' });
    expect(wrapper.emitted('update:memo')).toBeUndefined();

    await wrapper.get(memoButton).trigger('click');
    const edited = wrapper.get<HTMLInputElement>(memoInput);
    await edited.setValue('  the next memo  ');
    await edited.trigger('blur');

    expect(wrapper.emitted('update:memo')).toEqual([[record.id, 'the next memo']]);
    expect(wrapper.find(memoInput).exists()).toBe(false);
    wrapper.unmount();
  });

  it('opens with the submitted memo and can restore the accepted value before acknowledgement', async () => {
    const record = createRecord({ memo: 'accepted memo', pendingMemo: 'submitted memo' });
    const wrapper = mountRow(record, component);
    await wrapper.get(memoButton).trigger('click');
    const input = wrapper.get<HTMLInputElement>(memoInput);
    const openedWith = input.element.value;
    await input.setValue('  accepted memo  ');
    await input.trigger('keydown', { key: 'Enter' });

    const saves = wrapper.emitted('update:memo');
    wrapper.unmount();
    expect({ openedWith, saves }).toEqual({
      openedWith: 'submitted memo',
      saves: [[record.id, 'accepted memo']],
    });
  });

  it('keeps an untouched pending clear in the editor when the accepted value changes', async () => {
    const record = createRecord({ memo: 'accepted memo', pendingMemo: '' });
    const wrapper = mountRow(record, component);
    await wrapper.get(memoButton).trigger('click');
    const input = wrapper.get<HTMLInputElement>(memoInput);
    const openedWith = input.element.value;

    await wrapper.setProps({ record: createRecord({ memo: 'server memo' }) });
    const valueAfterSettlement = input.element.value;
    await input.trigger('blur');
    await wrapper.get(memoButton).trigger('click');
    const next = wrapper.get<HTMLInputElement>(memoInput);
    const nextValue = next.element.value;
    await next.setValue('already accepted');
    await wrapper.setProps({ record: createRecord({ memo: 'already accepted' }) });
    await next.trigger('keydown', { key: 'Enter' });

    const saves = wrapper.emitted('update:memo');
    wrapper.unmount();
    expect({ openedWith, valueAfterSettlement, saves, nextValue }).toEqual({
      openedWith: '',
      valueAfterSettlement: '',
      saves: undefined,
      nextValue: 'server memo',
    });
  });

  it('shows the submitted memo with a saving note until the save settles', async () => {
    const saving = '[data-testid="memo-saving"]';
    const wrapper = mountRow(
      createRecord({ memo: 'accepted memo', pendingMemo: 'submitted memo' }),
      component
    );

    const pendingText = wrapper.get(memoButton).text();
    expect(pendingText).toContain('submitted memo');
    expect(pendingText).not.toContain('accepted memo');
    expect(wrapper.get(saving).text()).toBe('web.LABELS.saving');

    // Saved: the store drops the pending text and the record carries the memo.
    await wrapper.setProps({ record: createRecord({ memo: 'submitted memo' }) });
    expect(wrapper.get(memoButton).text()).toContain('submitted memo');
    expect(wrapper.find(saving).exists()).toBe(false);
    wrapper.unmount();
  });

  it('shows the short id, not the old memo, while a cleared memo is being saved', () => {
    const wrapper = mountRow(createRecord({ memo: 'accepted memo', pendingMemo: '' }), component);

    const text = wrapper.get(memoButton).text();
    expect(text).not.toContain('accepted memo');
    expect(text).toContain('sec12345'.slice(0, 4));
    expect(wrapper.find('[data-testid="memo-saving"]').exists()).toBe(true);
    wrapper.unmount();
  });

  it('shows no saving note for a memo that is not being saved', () => {
    const wrapper = mountRow(createRecord({ memo: 'accepted memo' }), component);

    expect(wrapper.get(memoButton).text()).toContain('accepted memo');
    expect(wrapper.find('[data-testid="memo-saving"]').exists()).toBe(false);
    wrapper.unmount();
  });

  it('puts the typed text back in the memo input when its save fails', async () => {
    const wrapper = mountRow(
      createRecord({ memo: 'accepted memo', pendingMemo: 'typed memo' }),
      component
    );
    expect(wrapper.find(memoInput).exists()).toBe(false);

    // Failed: the store drops the pending text and keeps what was typed.
    await wrapper.setProps({
      record: createRecord({ memo: 'accepted memo', failedMemo: 'typed memo' }),
    });

    expect((wrapper.get(memoInput).element as HTMLInputElement).value).toBe('typed memo');
    expect(wrapper.find('[data-testid="memo-saving"]').exists()).toBe(false);
    wrapper.unmount();
  });

  it('gives the memo input an accessible name', async () => {
    const wrapper = mountRow(createRecord({ memo: 'accepted memo' }), component);
    await wrapper.get(memoButton).trigger('click');

    // The placeholder is not a name: it is gone once the input has text.
    const input = wrapper.get<HTMLInputElement>(memoInput).element;
    expect(input.labels?.[0]?.textContent?.trim()).toBe('web.LABELS.edit_memo');
    wrapper.unmount();
  });
});
