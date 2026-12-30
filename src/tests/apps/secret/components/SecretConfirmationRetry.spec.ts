import { createTestingPinia } from '@pinia/testing';
import { mount } from '@vue/test-utils';
import { describe, expect, it } from 'vitest';
import { createTestI18n } from '@tests/setup';
import Branded from '@/apps/secret/components/branded/SecretConfirmationForm.vue';
import Canonical from '@/apps/secret/components/canonical/SecretConfirmationForm.vue';

describe.each([
  ['canonical', Canonical],
  ['branded', Branded],
] as const)('%s passphrase retry', (_, Form) => {
  it('returns to the invalid field on each failure unless focus moved away', async () => {
    const wrapper = mount(Form, {
      attachTo: document.body,
      props: {
        secretIdentifier: 'example',
        domainId: 'example',
        record: { has_passphrase: true } as never,
        details: null,
        isSubmitting: false,
        error: '',
      },
      global: {
        plugins: [createTestI18n(), createTestingPinia()],
        stubs: {
          BaseSecretDisplay: { template: '<div><slot name="action-button" /></div>' },
          NeedHelpModal: true,
        },
      },
    });
    const elsewhere = document.body.appendChild(document.createElement('button'));
    try {
      const input = wrapper.get('input[name="passphrase"]');
      const submit = wrapper.get('button[type="submit"]');
      (submit.element as HTMLButtonElement).focus();
      await wrapper.setProps({ error: 'Service unavailable', errorCode: 500 });
      expect(wrapper.get('[role="alert"]').text()).toBe('Service unavailable');
      expect(document.activeElement).not.toBe(input.element);
      expect(input.attributes('aria-invalid')).toBeUndefined();
      expect(input.attributes('aria-errormessage')).toBeUndefined();

      for (const errorCode of [422, '422']) {
        (submit.element as HTMLButtonElement).focus();
        await wrapper.setProps({ isSubmitting: true, error: '', errorCode: null });
        await wrapper.setProps({ isSubmitting: false, error: 'Incorrect passphrase', errorCode });
        expect(document.activeElement).toBe(input.element);
        expect(input.attributes('aria-invalid')).toBe('true');
        expect(input.attributes('aria-errormessage')).toBe(
          wrapper.get('[role="alert"]').attributes('id')
        );
      }
      await wrapper.setProps({ isSubmitting: true, error: '', errorCode: null });
      elsewhere.focus();
      await wrapper.setProps({
        isSubmitting: false,
        error: 'Incorrect passphrase',
        errorCode: 422,
      });
      expect(document.activeElement).toBe(elsewhere);
    } finally {
      wrapper.unmount();
      elsewhere.remove();
    }
  });
});
