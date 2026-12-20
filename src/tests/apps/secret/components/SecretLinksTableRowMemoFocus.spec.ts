import SecretLinksTableRow from '@/apps/secret/components/SecretLinksTableRow.vue';
import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { enableAutoUnmount, mount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.mock('vue-router', () => ({
  useRouter: vi.fn(() => ({ push: vi.fn() })),
}));

enableAutoUnmount(afterEach);

const record: RecentSecretRecord = {
  id: 'memo-receipt',
  extid: 'memo-receipt',
  shortid: 'memo-short',
  secretExtid: 'memo-secret',
  hasPassphrase: false,
  ttl: 3600,
  createdAt: new Date(),
  isPreviewed: false,
  isRevealed: false,
  isBurned: false,
  isExpired: false,
  isDestroyed: false,
  source: 'local',
  originalRecord: {} as RecentSecretRecord['originalRecord'],
  memo: 'original memo',
};

const memoButton = 'button[class~="group/memo"]';
const memoInput = 'input[maxlength="100"]';

describe.each(['console', 'ledger', 'slotmachine', 'timeline'] as const)(
  '%s memo editor keyboard focus',
  (variant) => {
    let host: HTMLElement;
    let outside: HTMLButtonElement;

    beforeEach(() => {
      host = document.createElement('div');
      outside = document.createElement('button');
      outside.textContent = 'Outside the editor';
      host.append(outside);
      document.body.append(host);
      vi.stubGlobal('IntersectionObserver', class {
        observe() {}
        disconnect() {}
      });
    });

    afterEach(() => {
      host.remove();
      vi.unstubAllGlobals();
    });

    async function openMemo(onUpdateMemo = vi.fn()) {
      const wrapper = mount(SecretLinksTableRow, {
        attachTo: host,
        props: { record, index: 1, variant, 'onUpdate:memo': onUpdateMemo },
        global: {
          plugins: [
            createTestI18n(),
            createTestingPinia({
              createSpy: vi.fn,
              initialState: { bootstrap: { site_host: 'onetimesecret.com' } },
            }),
          ],
          stubs: { RouterLink: true, OIcon: true, Transition: false },
        },
      });
      await vi.dynamicImportSettled();
      await wrapper.get(memoButton).trigger('click');
      const input = wrapper.get<HTMLInputElement>(memoInput);
      await input.setValue('  changed memo  ');
      expect(document.activeElement).toBe(input.element);
      return { wrapper, input, onUpdateMemo };
    }

    it.each(['Enter', 'Escape'])('returns focus to the memo button after %s', async (key) => {
      const { wrapper, input, onUpdateMemo } = await openMemo();
      await input.trigger('keydown', { key });
      await wrapper.vm.$nextTick();

      expect(wrapper.find(memoInput).exists()).toBe(false);
      expect(onUpdateMemo.mock.calls).toEqual(key === 'Enter' ? [[record.id, 'changed memo']] : []);
      expect(document.activeElement?.tagName).toBe('BUTTON');
      expect(document.activeElement).toBe(wrapper.get(memoButton).element);
    });

    it('keeps the outside focus destination when blur saves the memo', async () => {
      const { wrapper, onUpdateMemo } = await openMemo();
      outside.focus();
      await wrapper.vm.$nextTick();

      expect(wrapper.find(memoInput).exists()).toBe(false);
      expect(onUpdateMemo).toHaveBeenCalledExactlyOnceWith(record.id, 'changed memo');
      expect(document.activeElement).toBe(outside);
    });

    it('keeps focus moved synchronously by the save listener', async () => {
      const onUpdateMemo = vi.fn().mockImplementationOnce(() => outside.focus());
      const { wrapper, input } = await openMemo(onUpdateMemo);
      await input.trigger('keydown', { key: 'Enter' });
      await wrapper.vm.$nextTick();

      expect(wrapper.find(memoInput).exists()).toBe(false);
      expect(onUpdateMemo).toHaveBeenCalledWith(record.id, 'changed memo');
      expect(document.activeElement).toBe(outside);
    });
  }
);
