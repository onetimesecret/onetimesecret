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

  it('lets the draft text set the reading direction', () => {
    const { wrapper } = mountForm();
    expect(wrapper.get('textarea').attributes('dir')).toBe('auto');
  });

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

  it('gives the action buttons no English-only names or descriptions', async () => {
    const { wrapper, chooseAction } = mountForm();
    const group = wrapper.get('[data-testid="split-button-submit"]').element.parentElement!;
    const check = () => {
      expect(group.getAttribute('role')).toBe('group');
      // The submit button names itself; nothing is put on the wrapper.
      expect(group.getAttribute('aria-label')).toBeNull();
      expect(group.getAttribute('aria-describedby')).toBeNull();
      expect(wrapper.find('#create-link-desc').exists()).toBe(false);
      expect(wrapper.find('#generate-password-desc').exists()).toBe(false);
      // The test i18n renders keys, so a label that is a key came from the locale.
      expect(
        wrapper.get('[data-testid="split-button-dropdown-toggle"]').attributes('aria-label')
      ).toBe('web.LABELS.show_more_actions');
    };

    check();
    await chooseAction('generate-password');
    check();
  });

  const note = '[data-testid="generate-draft-note"]';
  const submitButton = (wrapper: ReturnType<typeof mountForm>['wrapper']) =>
    wrapper.get<HTMLButtonElement>('[data-testid="split-button-submit"]').element;

  it('says why Generate is off while a draft is hidden, and only then', async () => {
    const { wrapper, chooseAction } = mountForm();
    const textarea = wrapper.get<HTMLTextAreaElement>('textarea');

    await chooseAction('generate-password');
    expect(wrapper.find(note).exists()).toBe(false);

    await chooseAction('create-link');
    await textarea.setValue('synthetic draft');
    expect(wrapper.find(note).exists()).toBe(false);

    await chooseAction('generate-password');
    expect(wrapper.get(note).isVisible()).toBe(true);
    // The test i18n renders keys.
    expect(wrapper.get(note).text()).toContain('web.homepage.generate_draft_note');
    expect(submitButton(wrapper).disabled).toBe(true);
  });

  it('goes back to the draft from the note', async () => {
    const { wrapper, chooseAction } = mountForm();
    const textarea = wrapper.get<HTMLTextAreaElement>('textarea');
    await textarea.setValue('synthetic draft');
    await chooseAction('generate-password');

    await wrapper.get('[data-testid="generate-draft-back"]').trigger('click');
    await nextTick();

    expect(textarea.isVisible()).toBe(true);
    expect(textarea.element.value).toBe('synthetic draft');
    expect(document.activeElement).toBe(textarea.element);
    expect(wrapper.find(note).exists()).toBe(false);
    expect(submitButton(wrapper).disabled).toBe(false);
    submitButton(wrapper).click();
    await nextTick();
    expect(submit).toHaveBeenCalledExactlyOnceWith('conceal');
  });

  it('clears the draft from the note, after which Generate works', async () => {
    const { wrapper, chooseAction } = mountForm();
    const textarea = wrapper.get<HTMLTextAreaElement>('textarea');
    await textarea.setValue('synthetic draft');
    await chooseAction('generate-password');

    await wrapper.get('[data-testid="generate-draft-clear"]').trigger('click');
    await nextTick();

    expect(wrapper.find(note).exists()).toBe(false);
    expect(textarea.element.value).toBe('');
    expect(textarea.isVisible()).toBe(false);
    // The button that was clicked is gone; focus goes to the panel's heading.
    expect(document.activeElement?.id).toBe('generatedPasswordHeader');
    expect(submitButton(wrapper).disabled).toBe(false);
    submitButton(wrapper).click();
    await nextTick();
    expect(submit).toHaveBeenCalledExactlyOnceWith('generate');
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
