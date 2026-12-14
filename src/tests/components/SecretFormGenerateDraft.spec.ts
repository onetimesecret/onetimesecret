import SecretForm from '@/apps/secret/components/form/SecretForm.vue';
import WorkspaceSecretForm from '@/apps/workspace/components/forms/WorkspaceSecretForm.vue';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { enableAutoUnmount, mount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { nextTick, reactive, ref, type Component } from 'vue';

const submit = vi.fn();

vi.mock('@/shared/composables/useDomainContext', () => ({
  useDomainContext: () => ({
    currentContext: ref({ domain: '', displayName: '', isCanonical: true }),
    isContextActive: ref(false),
    hasMultipleContexts: ref(false),
  }),
}));

vi.mock('@/shared/composables/useSecretConcealer', () => ({
  useSecretConcealer: () => {
    const form = reactive<Record<string, unknown>>({
      secret: '',
      passphrase: '',
      ttl: 3600,
      share_domain: '',
      recipient: '',
      display_type: 'text',
    });
    return {
      form,
      validation: { errors: new Map() },
      operations: {
        updateField: (field: string, value: unknown) => { form[field] = value; },
        reset: vi.fn(),
      },
      isSubmitting: ref(false),
      submit,
    };
  },
}));

vi.mock('vue-router', () => ({
  useRouter: () => ({ push: vi.fn() }),
}));

enableAutoUnmount(afterEach);

const forms: [string, Component, Record<string, unknown>][] = [
  ['WorkspaceSecretForm', WorkspaceSecretForm, {}],
  ['SecretForm', SecretForm, { withGenerate: true }],
];

describe.each(forms)('%s Generate draft guard', (_name, component, props) => {
  beforeEach(() => {
    submit.mockClear();
  });

  function mountForm() {
    const wrapper = mount(component, {
      attachTo: document.body,
      props,
      global: {
        plugins: [
          createTestI18n(),
          createTestingPinia({
            createSpy: vi.fn,
            initialState: { bootstrap: { secret_options: { default_ttl: 3600, ttl_options: [3600] } } },
          }),
        ],
        stubs: { OIcon: true, RouterLink: true },
      },
    });

    async function chooseAction(action: 'create-link' | 'generate-password') {
      await wrapper.get('[data-testid="split-button-dropdown-toggle"]').trigger('click');
      const option = wrapper.get<HTMLButtonElement>(`[data-testid="split-button-option-${action}"]`);
      expect(option.element.disabled).toBe(false);
      option.element.click();
      await nextTick();
    }

    return { wrapper, chooseAction };
  }

  it('keeps a typed draft while switching modes and blocks direct Generate submit', async () => {
    const { wrapper, chooseAction } = mountForm();
    const textarea = wrapper.get<HTMLTextAreaElement>('textarea');
    await textarea.setValue('synthetic draft');

    await chooseAction('generate-password');
    const draftIsHidden = !textarea.isVisible();
    const generateIsDisabled = wrapper.get<HTMLButtonElement>('[data-testid="split-button-submit"]').element.disabled;
    await wrapper.get('form').trigger('submit');
    const attemptedSubmits = [...submit.mock.calls];

    await chooseAction('create-link');
    expect(textarea.isVisible()).toBe(true);
    expect(textarea.element.value).toBe('synthetic draft');
    expect({ draftIsHidden, generateIsDisabled, attemptedSubmits }).toEqual({
      draftIsHidden: true,
      generateIsDisabled: true,
      attemptedSubmits: [],
    });
  });

  it.each(['', '  '])('can submit Generate after clearing the draft to %j', async (content) => {
    const { wrapper, chooseAction } = mountForm();
    const textarea = wrapper.get<HTMLTextAreaElement>('textarea');
    await textarea.setValue('synthetic draft');
    await textarea.setValue(content);

    await chooseAction('generate-password');
    const button = wrapper.get<HTMLButtonElement>('[data-testid="split-button-submit"]').element;
    expect(button.disabled).toBe(false);
    button.click();
    await nextTick();

    expect(submit).toHaveBeenCalledExactlyOnceWith('generate');
  });
});
