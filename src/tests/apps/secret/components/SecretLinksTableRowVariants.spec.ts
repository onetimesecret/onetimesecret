// src/tests/apps/secret/components/SecretLinksTableRowVariants.spec.ts
//
// RISK-2026-08-14-M10 (QA): the Timeline, Ledger and SlotMachine row variants
// get the same in-memory-only secret identifier as the Console variant
// (covered in SecretLinksTableRowConsole.spec.ts). A guest record restored
// from sessionStorage has no secretExtid: the row must not build a
// /secret/undefined link or offer a copy that does nothing, and must still
// link to the receipt page, which shows the share link.

import SecretLinksTableRow from '@/apps/secret/components/SecretLinksTableRow.vue';
import SecretLinksTableRowConsole from '@/apps/secret/components/SecretLinksTableRowConsole.vue';
import SecretLinksTableRowLedger from '@/apps/secret/components/SecretLinksTableRowLedger.vue';
import SecretLinksTableRowSlotMachine from '@/apps/secret/components/SecretLinksTableRowSlotMachine.vue';
import SecretLinksTableRowTimeline from '@/apps/secret/components/SecretLinksTableRowTimeline.vue';
import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { mount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { defineComponent, h, ref, type Component } from 'vue';
import { useRouter } from 'vue-router';

vi.mock('vue-router', () => ({
  useRouter: vi.fn(() => ({ push: vi.fn() })),
}));

const RouterLinkStub = {
  name: 'RouterLink',
  props: ['to'],
  template: '<a :href="to" data-test-id="router-link"><slot /></a>',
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

const variants: Array<[string, Component]> = [
  ['Timeline', SecretLinksTableRowTimeline],
  ['Ledger', SecretLinksTableRowLedger],
  ['SlotMachine', SecretLinksTableRowSlotMachine],
];

describe.each(variants)('SecretLinksTableRow%s share link (M10)', (_name, Row) => {
  let writeText: ReturnType<typeof vi.fn>;

  function mountRow(
    record: RecentSecretRecord,
    bootstrap = { site_host: 'onetimesecret.com', site_ssl: true, domains_enabled: true }
  ) {
    return mount(Row, {
      props: { record, index: 1, isLast: true },
      global: {
        plugins: [
          createTestI18n(),
          createTestingPinia({
            createSpy: vi.fn,
            initialState: { bootstrap },
          }),
        ],
        stubs: { RouterLink: RouterLinkStub, OIcon: OIconStub, Transition: false },
      },
    });
  }

  /** The copy-to-clipboard button, found by its i18n title (the test i18n renders keys). */
  function copyButton(wrapper: ReturnType<typeof mountRow>) {
    return wrapper
      .findAll('button')
      .find((b) => b.attributes('title') === 'web.LABELS.copy_to_clipboard');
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
    vi.unstubAllGlobals();
  });

  it('offers open and copy for a record created on this page', async () => {
    const wrapper = mountRow(createRecord());

    const open = wrapper.find('a[target="_blank"]');
    expect(open.attributes('href')).toBe('https://onetimesecret.com/secret/secret-extid-1');

    const copy = copyButton(wrapper);
    expect(copy).toBeDefined();
    await copy!.trigger('click');
    expect(writeText).toHaveBeenCalledWith('https://onetimesecret.com/secret/secret-extid-1');
  });

  it.each([
    ['localhost:3000', false, undefined, 'http://localhost:3000'],
    ['site.example:8443', true, 'old.example', 'https://site.example:8443'],
  ] as const)('uses %s with domains off', async (site, ssl, domain, origin) => {
    const wrapper = mountRow(createRecord({ shareDomain: domain }), {
      site_host: site,
      site_ssl: ssl,
      domains_enabled: false,
    });
    const link = `${origin}/secret/secret-extid-1`;
    expect(wrapper.get('a[target="_blank"]').attributes('href')).toBe(link);
    await copyButton(wrapper)!.trigger('click');
    expect(writeText).toHaveBeenCalledWith(link);
  });

  it('builds the link on the share domain when there is one', () => {
    const wrapper = mountRow(createRecord({ shareDomain: 'secrets.example.com' }));

    expect(wrapper.find('a[target="_blank"]').attributes('href')).toBe(
      'https://secrets.example.com/secret/secret-extid-1'
    );
  });

  it('drops open and copy for a record restored without a secret identifier', () => {
    const wrapper = mountRow(createRecord({ secretExtid: undefined }));

    expect(wrapper.find('a[target="_blank"]').exists()).toBe(false);
    expect(copyButton(wrapper)).toBeUndefined();
    expect(wrapper.html()).not.toContain('/secret/');
    expect(writeText).not.toHaveBeenCalled();
  });

  it('still links to the receipt page for a restored record', () => {
    const wrapper = mountRow(createRecord({ secretExtid: undefined }));

    const receiptLinks = wrapper
      .findAll('[data-test-id="router-link"]')
      .map((link) => link.attributes('href'));
    expect(receiptLinks).toContain('/receipt/receipt-extid-1');
  });
});

// The receipt list sends no usable identifier for another member's receipt, or
// for any receipt while impersonating. No row may then offer a link or a memo
// edit that cannot work.
describe.each<[string, Component]>([...variants, ['Console', SecretLinksTableRowConsole]])(
  'SecretLinksTableRow%s with withheld identifiers',
  (_name, Row) => {
    const push = vi.fn();

    function mountRow(overrides: Partial<RecentSecretRecord>) {
      return mount(Row, {
        props: {
          record: createRecord({ source: 'api', memo: 'a memo', ...overrides }),
          index: 1,
          isLast: true,
        },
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
    }

    beforeEach(() => {
      push.mockClear();
      vi.mocked(useRouter).mockReturnValue({ push } as unknown as ReturnType<typeof useRouter>);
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

    it('shows the row without links, actions or a memo editor', async () => {
      const wrapper = mountRow({ extid: undefined, secretExtid: undefined });

      expect(wrapper.text()).toContain('a memo');
      expect(wrapper.find('time').exists()).toBe(true);
      expect(wrapper.findAll('a')).toHaveLength(0);

      const buttons = wrapper.findAll('button');
      expect(buttons).toHaveLength(1);
      expect(buttons[0].attributes('disabled')).toBeDefined();
      await buttons[0].trigger('click');
      expect(wrapper.find('input').exists()).toBe(false);

      await wrapper.get('li').trigger('click');
      expect(push).not.toHaveBeenCalled();
    });

    it('keeps the receipt link and memo editor when only the secret is withheld', () => {
      const wrapper = mountRow({ secretExtid: undefined });

      expect(wrapper.find('a[href="/receipt/receipt-extid-1"]').exists()).toBe(true);
      expect(wrapper.get('button').attributes('disabled')).toBeUndefined();
      expect(wrapper.html()).not.toContain('/secret/');
    });
  }
);

// ui.capabilities.receipt off: the receipt route redirects to Not Found, and
// this list is where the creator gets the link. A click that misses the copy
// button must not take them away from it.
describe.each<[string, Component]>([...variants, ['Console', SecretLinksTableRowConsole]])(
  'SecretLinksTableRow%s with the receipt page turned off',
  (_name, Row) => {
    const push = vi.fn();

    function mountRow(overrides: Partial<RecentSecretRecord> = {}) {
      return mount(Row, {
        props: { record: createRecord({ memo: 'a memo', ...overrides }), index: 1, isLast: true },
        global: {
          plugins: [
            createTestI18n(),
            createTestingPinia({
              createSpy: vi.fn,
              initialState: {
                bootstrap: {
                  site_host: 'onetimesecret.com',
                  ui: { enabled: true, capabilities: { receipt: false } },
                },
              },
            }),
          ],
          stubs: { RouterLink: RouterLinkStub, OIcon: OIconStub, Transition: false },
        },
      });
    }

    beforeEach(() => {
      push.mockClear();
      vi.mocked(useRouter).mockReturnValue({ push } as unknown as ReturnType<typeof useRouter>);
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

    it('offers the secret link and nothing that opens the receipt', async () => {
      const wrapper = mountRow();

      expect(wrapper.findAll('a').map((link) => link.attributes('href'))).toEqual([
        'https://onetimesecret.com/secret/secret-extid-1',
      ]);
      expect(wrapper.find('button[title="web.LABELS.copy_to_clipboard"]').exists()).toBe(true);
      await wrapper.get('li').trigger('click');
      expect(push).not.toHaveBeenCalled();
    });

    it('shows a record restored after a reload without a link', () => {
      const wrapper = mountRow({ secretExtid: undefined });

      expect(wrapper.findAll('a')).toHaveLength(0);
      expect(wrapper.text()).toContain('a memo');
    });
  }
);

describe('SecretLinksTableRow memo blur forwarding', () => {
  let host: HTMLElement;

  beforeEach(() => {
    host = document.createElement('div');
    document.body.appendChild(host);
    vi.stubGlobal(
      'IntersectionObserver',
      class {
        observe() {}
        disconnect() {}
      }
    );
  });

  afterEach(() => {
    host.remove();
    vi.unstubAllGlobals();
  });

  async function openMemo() {
    const record = createRecord({ memo: 'original memo' });
    const onUpdateMemo = vi.fn();
    const showRow = ref(true);
    const Fixture = defineComponent({
      setup() {
        return () => h('div', showRow.value
          ? [h(SecretLinksTableRow, { record, index: 1, 'onUpdate:memo': onUpdateMemo })]
          : []);
      },
    });
    const wrapper = mount(Fixture, {
      attachTo: host,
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
    await vi.dynamicImportSettled();
    await wrapper.get('button[class~="group/memo"]').trigger('click');
    const editor = wrapper.get<HTMLInputElement>('input[maxlength="100"]');
    await editor.setValue('  edited memo  ');
    expect(document.activeElement).toBe(editor.element);
    return { wrapper, input: editor.element, record, onUpdateMemo, showRow };
  }

  it('does not forward blur when the focused row is being removed', async () => {
    const { wrapper, input, onUpdateMemo, showRow } = await openMemo();
    // wrapper.element is typed any; without a DOM type the spy below loses
    // removeChild's signature and its argument is unknown.
    const parent: HTMLElement = wrapper.element;
    const removeChild = parent.removeChild.bind(parent);
    const removalBlur = vi.fn();
    const removal = vi.spyOn(parent, 'removeChild').mockImplementation((node) => {
      if (node.contains(input) && document.activeElement === input) {
        // Model a browser that blurs the focused input during DOM removal.
        input.dispatchEvent(new FocusEvent('blur'));
        removalBlur();
      }
      return removeChild(node);
    });

    try {
      showRow.value = false;
      await wrapper.vm.$nextTick();
    } finally {
      removal.mockRestore();
      wrapper.unmount();
    }

    expect(removalBlur).toHaveBeenCalledTimes(1);
    expect(onUpdateMemo).not.toHaveBeenCalled();
  });

  it('continues to forward blur while the row is mounted', async () => {
    const { wrapper, input, record, onUpdateMemo } = await openMemo();
    input.blur();
    await wrapper.vm.$nextTick();
    wrapper.unmount();

    expect(onUpdateMemo).toHaveBeenCalledExactlyOnceWith(record.id, 'edited memo');
  });
});
