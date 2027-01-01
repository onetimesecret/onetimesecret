// src/tests/apps/workspace/components/organizations/SharingPolicyForm.spec.ts

import SharingPolicyForm from '@/apps/workspace/components/organizations/SharingPolicyForm.vue';
import type { SharingPolicy } from '@/schemas/contracts/sharing-policy';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useOrganizationStore } from '@/shared/stores/organizationStore';
import { createTestingPinia } from '@pinia/testing';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { createTestI18n } from '@tests/setup';
import { afterEach, describe, expect, it, vi } from 'vitest';

enableAutoUnmount(afterEach);

// The server substitutes this policy when the stored one cannot be read.
const strictest: SharingPolicy = {
  recipient_email_mode: 'disabled',
  recipient_email_domains: [],
  passphrase_required: true,
  max_ttl: 60,
};

function mountForm(invalid?: boolean) {
  const pinia = createTestingPinia({ createSpy: vi.fn });
  const wrapper = mount(SharingPolicyForm, {
    props: { extid: 'on1abc', policy: strictest, ...(invalid === undefined ? {} : { invalid }) },
    global: { plugins: [createTestI18n(), pinia] },
  });
  const store = useOrganizationStore();
  vi.mocked(store.updateSharingPolicy).mockResolvedValue({ extid: 'on1abc' } as never);
  return { wrapper, store };
}

describe('SharingPolicyForm with an unreadable stored policy', () => {
  it('shows the invalid-policy notice and lets the owner save the shown policy', async () => {
    const { wrapper, store } = mountForm(true);
    expect(wrapper.find('[data-testid="sharing-policy-invalid"]').exists()).toBe(true);
    expect(wrapper.text()).not.toContain('web.organizations.sharing_policy.unsaved_changes');

    await wrapper.find('form').trigger('submit');
    await flushPromises();

    expect(store.updateSharingPolicy).toHaveBeenCalledWith('on1abc', strictest, null);
  });

  it('hides the notice and skips an unchanged save for a readable policy', async () => {
    const { wrapper, store } = mountForm();
    expect(wrapper.find('[data-testid="sharing-policy-invalid"]').exists()).toBe(false);

    await wrapper.find('form').trigger('submit');
    await flushPromises();

    expect(store.updateSharingPolicy).not.toHaveBeenCalled();
  });
});

describe('SharingPolicyForm save feedback', () => {
  const success = 'web.organizations.update_success';
  const unsaved = 'web.organizations.sharing_policy.unsaved_changes';

  it('confirms the normalized result until the next edit, even if that edit is undone', async () => {
    const { wrapper, store } = mountForm();
    const policy: SharingPolicy = {
      ...strictest,
      recipient_email_mode: 'restricted',
      recipient_email_domains: ['sample.test'],
    };
    vi.mocked(store.updateSharingPolicy).mockResolvedValueOnce({ sharing_policy: policy } as never);
    await wrapper.get('select').setValue('restricted');
    const domains = wrapper.get<HTMLTextAreaElement>('textarea');
    await domains.setValue('SAMPLE.TEST');
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    await wrapper.setProps({ policy });
    expect(domains.element.value).toBe('sample.test');
    expect(wrapper.text()).toContain(success);
    expect(wrapper.text()).not.toContain(unsaved);

    await domains.setValue('sample.test\nnew.test');
    expect(wrapper.text()).not.toContain(success);
    expect(wrapper.get('[role="status"]').text()).toBe(unsaved);
    await domains.setValue('sample.test');
    expect(wrapper.text()).not.toContain(success);
    expect(wrapper.text()).not.toContain(unsaved);
    expect(store.updateSharingPolicy).toHaveBeenCalledOnce();
  });

  it('announces the wait separately from sending the save', async () => {
    const { wrapper, store } = mountForm();
    let finish!: () => void;
    vi.mocked(store.updateSharingPolicy).mockReturnValueOnce(
      new Promise(resolve => { finish = () => resolve({ extid: 'on1abc' } as never); })
    );
    vi.mocked(store.hasQueuedSharingSave).mockReturnValue(true);
    await wrapper.get('input[type="number"]').setValue('300');
    await wrapper.get('form').trigger('submit');
    const button = wrapper.get<HTMLButtonElement>('button[type="submit"]');
    expect(button.element.disabled).toBe(true);
    expect(button.text()).toBe('web.COMMON.save_changes');
    expect(wrapper.get('[role="status"]').text()).toBe('web.organizations.sharing_policy.waiting_for_save');
    expect(store.hasQueuedSharingSave).toHaveBeenCalledWith('on1abc');
    finish();
    await flushPromises();
    expect(wrapper.text()).not.toContain('web.organizations.sharing_policy.waiting_for_save');
  });

  it('warns before reloading a rejected lifetime edit until it is undone', async () => {
    const { wrapper, store } = mountForm();
    const canReload = () => window.dispatchEvent(new Event('beforeunload', { cancelable: true }));
    vi.mocked(store.updateSharingPolicy).mockRejectedValueOnce(new Error('Rejected'));
    const lifetime = wrapper.get('input[type="number"]');
    expect(canReload()).toBe(true);
    await lifetime.setValue('300');
    expect(canReload()).toBe(false);
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(canReload()).toBe(false);
    await lifetime.setValue('60');
    expect(canReload()).toBe(true);
  });

  it('clears a failure if a later refresh confirms the same draft', async () => {
    const { wrapper, store } = mountForm();
    vi.mocked(store.updateSharingPolicy).mockRejectedValueOnce(new Error('Rejected'));
    await wrapper.get('input[type="number"]').setValue('900');
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(wrapper.text()).toContain('web.COMMON.error');

    await wrapper.setProps({ policy: { ...strictest, max_ttl: 900 } });
    expect(wrapper.text()).not.toContain('web.COMMON.error');
    expect(wrapper.text()).not.toContain(unsaved);
  });

  it.each(['60', '1200'])('clears a failed save after changing the lifetime to %s', async (value) => {
    const { wrapper, store } = mountForm();
    vi.mocked(store.updateSharingPolicy).mockRejectedValueOnce(new Error('Rejected'));
    const lifetime = wrapper.get('input[type="number"]');
    await lifetime.setValue('900');
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(wrapper.text()).toContain('web.COMMON.error');

    await lifetime.setValue(value);
    expect(wrapper.text()).not.toContain('web.COMMON.error');
    expect(wrapper.text().includes(unsaved)).toBe(value !== '60');
    const save = wrapper.get<HTMLButtonElement>('button[type="submit"]');
    expect(save.element.disabled).toBe(value === '60');
    expect(store.updateSharingPolicy).toHaveBeenCalledOnce();
  });
});

describe('SharingPolicyForm recipient domains', () => {
  const listed: SharingPolicy = {
    ...strictest,
    recipient_email_mode: 'restricted',
    recipient_email_domains: ['sample.test'],
  };

  it('submits the policy the owner edited and shows both confirmed changes', async () => {
    const { wrapper, store } = mountForm();
    const original = { ...listed, max_ttl: 3600 };
    await wrapper.setProps({ policy: original });
    const saved = { ...original, max_ttl: 2700, recipient_email_domains: ['sample.test', 'review.test'] };
    vi.mocked(store.updateSharingPolicy).mockResolvedValueOnce({ sharing_policy: saved } as never);

    await wrapper.get('input[type="number"]').setValue('2700');
    await wrapper.get('form').trigger('submit');
    await flushPromises();

    expect(store.updateSharingPolicy).toHaveBeenCalledWith('on1abc', { ...original, max_ttl: 2700 }, original);
    expect(wrapper.get<HTMLTextAreaElement>('textarea').element.value).toBe('sample.test\nreview.test');
    expect(wrapper.get<HTMLInputElement>('input[type="number"]').element.value).toBe('2700');
  });

  it('keeps the original comparison when a refresh arrives during an edit', async () => {
    const { wrapper, store } = mountForm();
    await wrapper.setProps({ policy: listed });
    await wrapper.get('input[type="number"]').setValue('2700');
    await wrapper.setProps({ policy: { ...listed, max_ttl: 7200 } });
    await wrapper.get('form').trigger('submit');
    expect(store.updateSharingPolicy).toHaveBeenCalledWith('on1abc', { ...listed, max_ttl: 2700 }, listed);
  });

  it.each(['disabled', 'unrestricted'] as const)(
    'saves %s with the confirmed list even after an unfinished edit',
    async (mode) => {
      const { wrapper, store } = mountForm();
      await wrapper.setProps({ policy: listed });
      await wrapper.get('textarea').setValue('sample.test\nnot-finished');
      await wrapper.get('select').setValue(mode);
      expect(wrapper.find('textarea').exists()).toBe(false);

      await wrapper.get('form').trigger('submit');
      await flushPromises();

      expect(store.updateSharingPolicy).toHaveBeenCalledWith('on1abc', {
        ...listed,
        recipient_email_mode: mode,
      }, listed);
    }
  );

  it('keeps a hidden edit for a return to listed mode without enabling Save', async () => {
    const { wrapper, store } = mountForm();
    const select = wrapper.get('select');
    await select.setValue('restricted');
    await wrapper.get('textarea').setValue('new.test');
    await select.setValue('disabled');

    expect(wrapper.get<HTMLButtonElement>('button[type="submit"]').element.disabled).toBe(true);
    await wrapper.get('form').trigger('submit');
    expect(store.updateSharingPolicy).not.toHaveBeenCalled();

    await select.setValue('restricted');
    expect(wrapper.get<HTMLTextAreaElement>('textarea').element.value).toBe('new.test');
    await wrapper.get('form').trigger('submit');
    expect(store.updateSharingPolicy).toHaveBeenCalledWith('on1abc', {
      ...listed,
      recipient_email_domains: ['new.test'],
    }, strictest);
  });

  it('keeps the original list for conflict detection when a mode change hides it', async () => {
    const { wrapper, store } = mountForm();
    await wrapper.setProps({ policy: listed });
    await wrapper.get('select').setValue('disabled');
    await wrapper.setProps({
      policy: { ...listed, recipient_email_domains: ['sample.test', 'review.test'] },
    });
    await wrapper.get('form').trigger('submit');

    expect(store.updateSharingPolicy).toHaveBeenCalledWith('on1abc', {
      ...listed,
      recipient_email_mode: 'disabled',
    }, listed);
  });

  it('uses the latest confirmed list when another field is being edited', async () => {
    const { wrapper, store } = mountForm();
    await wrapper.get('input[type="number"]').setValue('900');
    const updated = { ...strictest, recipient_email_domains: ['updated.test'] };
    await wrapper.setProps({ policy: updated });

    await wrapper.get('form').trigger('submit');
    expect(store.updateSharingPolicy).toHaveBeenCalledWith('on1abc', { ...updated, max_ttl: 900 }, updated);
  });
});

describe('SharingPolicyForm lifetime limit', () => {
  // What the hint has to describe: a blank field is saved as no limit.
  it('saves a blank lifetime field as max_ttl null, clearing the organization limit', async () => {
    const { wrapper, store } = mountForm();
    const lifetime = wrapper.get<HTMLInputElement>('input[type="number"]');
    expect(lifetime.element.value).toBe('60');

    await lifetime.setValue('');
    await wrapper.find('form').trigger('submit');
    await flushPromises();

    expect(store.updateSharingPolicy).toHaveBeenCalledWith('on1abc', { ...strictest, max_ttl: null }, strictest);
    expect(wrapper.get(`#${lifetime.attributes('aria-describedby')}`).text()).toBe(
      'web.organizations.sharing_policy.ttl_hint'
    );
  });
});

describe('SharingPolicyForm when the installation already requires a passphrase', () => {
  const open: SharingPolicy = {
    recipient_email_mode: 'unrestricted',
    recipient_email_domains: [],
    passphrase_required: false,
    max_ttl: null,
  };
  const checkbox = '[data-testid="sharing-policy-passphrase"]';
  const note = '[data-testid="sharing-policy-passphrase-inherited"]';

  function mountOpen(instanceRequires: boolean) {
    const pinia = createTestingPinia({ createSpy: vi.fn });
    useBootstrapStore().$patch({
      secret_options: {
        default_ttl: 3600,
        ttl_options: [3600],
        passphrase: { required: instanceRequires, minimum_length: 4, maximum_length: 128 },
      },
    });
    const wrapper = mount(SharingPolicyForm, {
      props: { extid: 'on1abc', policy: open },
      global: { plugins: [createTestI18n(), pinia] },
    });
    const store = useOrganizationStore();
    vi.mocked(store.updateSharingPolicy).mockResolvedValue({ extid: 'on1abc' } as never);
    return { wrapper, store };
  }

  it('shows the box checked and disabled, with a note tied to it', () => {
    const { wrapper } = mountOpen(true);
    const box = wrapper.get<HTMLInputElement>(checkbox);

    expect(box.element.checked).toBe(true);
    expect(box.element.disabled).toBe(true);
    // The test i18n renders keys.
    expect(wrapper.get(note).text()).toBe(
      'web.organizations.sharing_policy.passphrase_required_by_instance'
    );
    expect(box.attributes('aria-describedby')).toBe(wrapper.get(note).attributes('id'));
  });

  it('does not write the inherited requirement into the organization policy', async () => {
    const { wrapper, store } = mountOpen(true);

    // Nothing of the organization's own changed, so there is nothing to save.
    await wrapper.find('form').trigger('submit');
    await flushPromises();
    expect(store.updateSharingPolicy).not.toHaveBeenCalled();

    // Saving another field keeps the stored passphrase_required: false.
    await wrapper.get('input[type="number"]').setValue(3600);
    await wrapper.find('form').trigger('submit');
    await flushPromises();
    expect(store.updateSharingPolicy).toHaveBeenCalledWith('on1abc', { ...open, max_ttl: 3600 }, open);
  });

  it('leaves the box editable, with no note, when the installation does not require one', async () => {
    const { wrapper, store } = mountOpen(false);
    const box = wrapper.get<HTMLInputElement>(checkbox);

    expect(box.element.checked).toBe(false);
    expect(box.element.disabled).toBe(false);
    expect(wrapper.find(note).exists()).toBe(false);

    await box.setValue(true);
    await wrapper.find('form').trigger('submit');
    await flushPromises();
    expect(store.updateSharingPolicy).toHaveBeenCalledWith('on1abc', {
      ...open,
      passphrase_required: true,
    }, open);
  });
});
