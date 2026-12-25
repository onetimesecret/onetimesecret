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

    it('keeps a signed-in reference editable until it can be saved as plain text', async () => {
      const { wrapper, input, onUpdateMemo } = await openMemo();
      await wrapper.setProps({ record: { ...record, source: 'api' } });
      const typed = 'Follow up <CASE-246>';
      await input.setValue(typed);
      await input.trigger('keydown', { key: 'Enter' });

      expect(onUpdateMemo).not.toHaveBeenCalled();
      expect(document.activeElement).toBe(input.element);
      expect(input.element.value).toBe(typed);
      const warning = wrapper.get('[role="alert"]');
      expect(warning.text()).toBe('incoming.validation_reference_plain_text');
      expect(input.attributes('aria-invalid')).toBe('true');
      expect(input.attributes('aria-describedby')).toBe(warning.attributes('id'));

      await input.setValue('Follow up CASE-246, R&D < 5');
      expect(wrapper.find('[role="alert"]').exists()).toBe(false);
      expect(input.attributes('aria-describedby')).toBeUndefined();
      await input.trigger('keydown', { key: 'Enter' });
      expect(onUpdateMemo.mock.calls).toEqual([[record.id, 'Follow up CASE-246, R&D < 5']]);
      expect(document.activeElement).toBe(wrapper.get(memoButton).element);
    });

    it('leaves focus outside on invalid blur and allows Escape to discard the edit', async () => {
      const { wrapper, input, onUpdateMemo } = await openMemo();
      await wrapper.setProps({ record: { ...record, source: 'api' } });
      await input.setValue('R&amp;D');
      outside.focus();
      await wrapper.vm.$nextTick();

      expect(onUpdateMemo).not.toHaveBeenCalled();
      expect(document.activeElement).toBe(outside);
      expect(wrapper.get<HTMLInputElement>(memoInput).element.value).toBe('R&amp;D');
      expect(wrapper.get('[role="alert"]').isVisible()).toBe(true);

      input.element.focus();
      await input.trigger('keydown', { key: 'Escape' });
      expect(wrapper.find('[role="alert"]').exists()).toBe(false);
      expect(wrapper.get(memoButton).text()).toContain('original memo');
      expect(onUpdateMemo).not.toHaveBeenCalled();
    });

    it('keeps literal references in guest memos', async () => {
      const { input, onUpdateMemo } = await openMemo();
      await input.setValue('Follow up <CASE-246>');
      await input.trigger('keydown', { key: 'Enter' });
      expect(onUpdateMemo.mock.calls).toEqual([[record.id, 'Follow up <CASE-246>']]);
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

    // A failed save puts the input back in place of the memo button. After
    // Enter the button has focus; removing it would leave focus on the page
    // body, and a keyboard user would have to find the row again.
    it('moves focus into the reopened editor when the save fails with focus on the memo button', async () => {
      const { wrapper, input } = await openMemo();
      await input.trigger('keydown', { key: 'Enter' });
      await wrapper.vm.$nextTick();
      expect(document.activeElement).toBe(wrapper.get(memoButton).element);

      await wrapper.setProps({ record: { ...record, failedMemo: 'changed memo' } });
      await wrapper.vm.$nextTick();

      const reopened = wrapper.get<HTMLInputElement>(memoInput);
      expect(reopened.element.value).toBe('changed memo');
      expect(document.activeElement).toBe(reopened.element);
    });

    it('leaves focus where it is when the save fails with focus outside the row', async () => {
      const { wrapper } = await openMemo();
      outside.focus();
      await wrapper.vm.$nextTick();
      expect(wrapper.find(memoInput).exists()).toBe(false);

      await wrapper.setProps({ record: { ...record, failedMemo: 'changed memo' } });
      await wrapper.vm.$nextTick();

      expect(wrapper.get<HTMLInputElement>(memoInput).element.value).toBe('changed memo');
      expect(document.activeElement).toBe(outside);
    });
  }
);
