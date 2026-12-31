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
const memoInput = 'input[type="text"]';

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
    it('focuses the failed draft and leaves it open without retrying on blur', async () => {
      const { wrapper, input, onUpdateMemo } = await openMemo();
      await input.trigger('keydown', { key: 'Enter' });
      await wrapper.vm.$nextTick();
      expect(document.activeElement).toBe(wrapper.get(memoButton).element);

      const failed = { ...record, source: 'api' as const, failedMemo: 'changed memo' };
      await wrapper.setProps({ record: failed });
      await wrapper.vm.$nextTick();

      const reopened = wrapper.get<HTMLInputElement>(memoInput);
      expect(reopened.element.value).toBe('changed memo');
      expect(document.activeElement).toBe(reopened.element);

      // Another tab can save a new memo before this tab refreshes.
      outside.focus();
      await wrapper.vm.$nextTick();
      expect(onUpdateMemo).toHaveBeenCalledTimes(1);
      expect(document.activeElement).toBe(outside);
      expect(wrapper.get<HTMLInputElement>(memoInput).element.value).toBe('changed memo');
      const notice = wrapper.get('[role="status"][id]');
      expect(reopened.attributes('aria-describedby')).toBe(notice.attributes('id'));
      expect(notice.text()).toContain('web.receipt.memo_save_unconfirmed');
      expect(notice.text()).toContain('web.receipt.memo_save_again');
    });

    it.each(['Enter', 'Escape', 'Save', 'Cancel'])(
      'keeps a failed draft until %s if the saved memo changes',
      async (choice) => {
        const { wrapper, input, onUpdateMemo } = await openMemo();
        await input.trigger('keydown', { key: 'Enter' });
        const failed = { ...record, source: 'api' as const, failedMemo: 'changed memo' };
        await wrapper.setProps({ record: failed });
        await wrapper.vm.$nextTick();
        const reopened = wrapper.get<HTMLInputElement>(memoInput);
        expect(document.activeElement).toBe(reopened.element);

        // A background refresh brings in another tab's edit.
        await wrapper.setProps({ record: { ...failed, memo: 'newer memo' } });
        outside.focus();
        await wrapper.vm.$nextTick();
        expect(onUpdateMemo).toHaveBeenCalledTimes(1);
        expect(document.activeElement).toBe(outside);
        expect(wrapper.get<HTMLInputElement>(memoInput).element.value).toBe('changed memo');
        const notice = wrapper.get('[role="status"][id]');
        expect(notice.text()).toContain('newer memo');
        expect(reopened.attributes('aria-describedby')).toBe(notice.attributes('id'));

        if (choice === 'Save' || choice === 'Cancel') {
          const button = wrapper.findAll('button').find((el) =>
            el.text() === `web.LABELS.${choice.toLowerCase()}`
          );
          if (!button) throw new Error(`Missing ${choice} button`);
          button.element.focus();
          await button.trigger('click');
        } else {
          reopened.element.focus();
          await reopened.trigger('keydown', { key: choice });
        }
        await wrapper.vm.$nextTick();
        const replace = choice === 'Enter' || choice === 'Save';
        expect(onUpdateMemo).toHaveBeenCalledTimes(replace ? 2 : 1);
        expect(onUpdateMemo).toHaveBeenLastCalledWith(record.id, 'changed memo');
        expect(document.activeElement).toBe(wrapper.get(memoButton).element);
        if (!replace) expect(wrapper.get(memoButton).text()).toContain('newer memo');
      }
    );

    it('requires a fresh Enter to replace a memo after a refresh', async () => {
      const { wrapper, input, onUpdateMemo } = await openMemo();
      const api = { ...record, source: 'api' as const };
      await wrapper.setProps({ record: { ...api, memoRefresh: 'pending' } });
      await input.trigger('keydown', { key: 'Enter' });
      await wrapper.setProps({ record: { ...api, memo: 'other edit' } });
      await input.trigger('keydown', { key: 'Enter', repeat: true });
      expect(onUpdateMemo).not.toHaveBeenCalled();
      await input.trigger('keydown', { key: 'Enter' });
      expect(onUpdateMemo).toHaveBeenCalledExactlyOnceWith(record.id, 'changed memo');
    });

    it.each(['save', 'cancel'])('keeps focus in the editor if another read hides %s', async (choice) => {
      const { wrapper, input, onUpdateMemo } = await openMemo();
      const api = { ...record, source: 'api' as const, memo: 'other edit' };
      await wrapper.setProps({ record: api });
      const button = wrapper.findAll('button').find((el) => el.text() === `web.LABELS.${choice}`);
      if (!button) throw new Error('Missing memo decision');
      button.element.focus();
      await wrapper.setProps({ record: { ...api, memoRefresh: 'pending' } });
      expect(document.activeElement).toBe(input.element);
      await wrapper.setProps({ record: api });
      expect(document.activeElement).toBe(input.element);
      expect(onUpdateMemo).not.toHaveBeenCalled();
    });

    it.each(['undo', 'composition'])('cancels a pending Enter after %s', async (action) => {
      const { wrapper, input, onUpdateMemo } = await openMemo();
      const api = { ...record, source: 'api' as const };
      await wrapper.setProps({ record: { ...api, memoRefresh: 'pending' } });
      await input.trigger('keydown', { key: 'Enter' });
      if (action === 'undo') {
        await input.setValue('another letter');
        await input.setValue('  changed memo  ');
      } else {
        await input.trigger('compositionstart');
      }
      await wrapper.setProps({ record: api });
      expect(onUpdateMemo).not.toHaveBeenCalled();
      expect(document.activeElement).toBe(input.element);
    });

    it('returns focus after Enter only when the refresh confirms an unchanged memo', async () => {
      const { wrapper, input, onUpdateMemo } = await openMemo();
      const api = { ...record, source: 'api' as const };
      await wrapper.setProps({ record: { ...api, memoRefresh: 'pending' } });
      await input.trigger('keydown', { key: 'Enter' });
      expect(onUpdateMemo).not.toHaveBeenCalled();
      expect(document.activeElement).toBe(input.element);

      await wrapper.setProps({ record: api });
      await wrapper.vm.$nextTick();
      expect(onUpdateMemo).toHaveBeenCalledExactlyOnceWith(record.id, 'changed memo');
      expect(document.activeElement).toBe(wrapper.get(memoButton).element);
    });

    it('keeps a blurred draft for an explicit choice if the refresh fails', async () => {
      const { wrapper, input, onUpdateMemo } = await openMemo();
      const api = { ...record, source: 'api' as const };
      await wrapper.setProps({ record: { ...api, memoRefresh: 'pending' } });
      outside.focus();
      await wrapper.vm.$nextTick();
      expect(onUpdateMemo).not.toHaveBeenCalled();
      const notice = () => wrapper.get('[role="status"][id]');
      expect(notice().text()).toContain('web.receipt.memo_checking');
      expect(input.attributes('aria-describedby')).toBe(notice().attributes('id'));

      await wrapper.setProps({ record: { ...api, memoRefresh: 'failed' } });
      expect(notice().text()).toContain('web.receipt.memo_check_failed');
      expect(document.activeElement).toBe(outside);
      expect(input.element.value).toBe('  changed memo  ');
      input.element.focus();
      outside.focus();
      expect(onUpdateMemo).not.toHaveBeenCalled();
      await input.trigger('keydown', { key: 'Enter' });
      expect(onUpdateMemo).toHaveBeenCalledExactlyOnceWith(record.id, 'changed memo');
    });

    it('does not finish an earlier blur after the sender resumes editing', async () => {
      const { wrapper, input, onUpdateMemo } = await openMemo();
      const api = { ...record, source: 'api' as const };
      await wrapper.setProps({ record: { ...api, memoRefresh: 'pending' } });
      outside.focus();
      await wrapper.vm.$nextTick();
      input.element.focus();
      await wrapper.setProps({ record: api });
      expect(onUpdateMemo).not.toHaveBeenCalled();
      expect(document.activeElement).toBe(input.element);
      outside.focus();
      expect(onUpdateMemo).toHaveBeenCalledExactlyOnceWith(record.id, 'changed memo');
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
