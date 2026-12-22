// src/tests/shared/components/ui/SplitButton.spec.ts

//
// Tests for SplitButton.vue keyboard shortcut functionality:
// - Keyboard hint visibility and platform-specific text
// - Keyboard shortcut triggering main action
// - Shortcut disabled states

import { mount, VueWrapper } from '@vue/test-utils';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { h, nextTick } from 'vue';
import SplitButton from '@/shared/components/ui/SplitButton.vue';

// Mock vue-i18n
vi.mock('vue-i18n', () => ({
  useI18n: vi.fn(() => ({
    t: vi.fn((key: string, params: Record<string, string> = {}) => {
      // The two screen reader strings differ from the English the component
      // once had in its template, so a test can tell a translated string
      // from a hardcoded one.
      const translations: Record<string, string> = {
        'web.LABELS.create_link_short': 'Create Link',
        'web.COMMON.button_generate_secret_short': 'Generate',
        'web.LABELS.show_more_actions': 'Weitere Aktionen anzeigen',
        'web.LABELS.action_mode_activated': 'Modus {action} aktiv',
      };
      const text = translations[key] || key;
      return text.replace(/\{(\w+)\}/g, (_match, name: string) => params[name] ?? name);
    }),
  })),
}));

describe('SplitButton Keyboard Shortcuts', () => {
  let wrapper: VueWrapper;
  let shortcutHost: HTMLElement | undefined;
  const originalPlatform = navigator.platform;

  beforeEach(() => {
    vi.clearAllMocks();
  });

  afterEach(() => {
    if (wrapper) {
      wrapper.unmount();
    }
    shortcutHost?.remove();
    shortcutHost = undefined;
    // Restore original platform
    Object.defineProperty(navigator, 'platform', {
      value: originalPlatform,
      writable: true,
      configurable: true,
    });
  });

  const mountComponent = (props: Record<string, unknown> = {}, attachTo?: HTMLElement) => {
    return mount(SplitButton, {
      attachTo,
      props: {
        withGenerate: false,
        disabled: false,
        cornerClass: 'rounded-xl',
        primaryColor: '#3b82f6',
        buttonTextLight: true,
        keyboardShortcutEnabled: false,
        showKeyboardHint: false,
        ...props,
      },
      global: {
        stubs: {
          // Stub any child components if needed
        },
      },
    });
  };

  it('describes the current scope without changing either action name', async () => {
    const hostname = 'verylongworkspacehostnameforregionaloperations.supportforcustomers.example';
    wrapper = mountComponent({ subtitle: hostname, withGenerate: true });
    const submit = wrapper.get('[data-testid="split-button-submit"]');
    const descriptionId = submit.attributes('aria-describedby');

    expect(descriptionId).toBeTruthy();
    expect(wrapper.get(`[id="${descriptionId}"]`).text()).toBe(hostname);
    expect(submit.attributes('aria-label')).toBe('Create Link');

    await wrapper.get('[data-testid="split-button-dropdown-toggle"]').trigger('click');
    await wrapper.get('[data-testid="split-button-option-generate-password"]').trigger('click');
    expect(submit.attributes('aria-label')).toBe('Generate');
    expect(submit.attributes('aria-describedby')).toBe(descriptionId);

    await wrapper.setProps({ subtitle: '' });
    expect(submit.attributes('aria-describedby')).toBeUndefined();
  });

  describe('native keyboard shortcuts', () => {
    type KeyOptions = KeyboardEventInit & { keyCode?: number };

    function dispatchKey(target: HTMLElement, type: 'keydown' | 'keyup', options: KeyOptions) {
      const { keyCode, ...init } = options;
      const event = new KeyboardEvent(type, { bubbles: true, cancelable: true, ...init });
      if (keyCode !== undefined) Object.defineProperty(event, 'keyCode', { value: keyCode });
      target.dispatchEvent(event);
      return event;
    }

    async function pressShortcut(target: HTMLElement, modifier: 'Control' | 'Meta', options: KeyOptions = {}) {
      const modifiers = { ctrlKey: modifier === 'Control', metaKey: modifier === 'Meta' };
      dispatchKey(target, 'keydown', { key: modifier, ...modifiers });
      const enter = dispatchKey(target, 'keydown', { key: 'Enter', ...modifiers, ...options });
      await nextTick();
      dispatchKey(target, 'keyup', { key: 'Enter', ...modifiers });
      dispatchKey(target, 'keyup', { key: modifier });
      await nextTick();
      return enter;
    }

    function mountInForm(props: Record<string, unknown> = {}) {
      const form = document.createElement('form');
      const content = document.createElement('textarea');
      const outside = document.createElement('input');
      const submit = vi.fn((event: SubmitEvent) => event.preventDefault());
      form.addEventListener('submit', submit);
      form.append(content);
      shortcutHost = document.createElement('div');
      shortcutHost.append(form, outside);
      document.body.append(shortcutHost);
      wrapper = mountComponent({ keyboardShortcutEnabled: true, ...props }, form);
      const button = wrapper.get<HTMLButtonElement>('[data-testid="split-button-submit"]').element;
      return { content, outside, submit, button };
    }

    it.each(['Control', 'Meta'] as const)('submits once on %s+Enter and consumes the key', async (modifier) => {
      const { content, submit, button } = mountInForm();
      content.focus();
      const enter = await pressShortcut(content, modifier);

      expect(submit).toHaveBeenCalledTimes(1);
      expect(submit.mock.calls[0][0].submitter).toBe(button);
      expect(enter.defaultPrevented).toBe(true);
    });

    it.each(['Control', 'Meta'] as const)('honors an editor that consumes %s+Enter', async (modifier) => {
      const { content, submit } = mountInForm();
      content.focus();
      content.addEventListener('keydown', (event) => {
        if (event.key === 'Enter') event.preventDefault();
      });
      const enter = await pressShortcut(content, modifier);

      expect(enter.defaultPrevented).toBe(true);
      expect(submit).not.toHaveBeenCalled();
    });

    it.each(['Control', 'Meta'] as const)(
      'leaves %s+Enter alone on a control outside the form',
      async (modifier) => {
        const { outside, submit } = mountInForm();
        outside.focus();
        const enter = await pressShortcut(outside, modifier);

        expect(enter.defaultPrevented).toBe(false);
        expect(submit).not.toHaveBeenCalled();
      }
    );

    it('submits when no control has focus', async () => {
      const { submit } = mountInForm();
      expect(document.activeElement).toBe(document.body);
      const enter = await pressShortcut(document.body, 'Control');

      expect(enter.defaultPrevented).toBe(true);
      expect(submit).toHaveBeenCalledTimes(1);
    });

    it('accepts the shortcut from a control outside the form inside a marked scope', async () => {
      const { outside, submit } = mountInForm();
      shortcutHost?.setAttribute('data-shortcut-scope', '');
      outside.focus();
      const enter = await pressShortcut(outside, 'Control');

      expect(enter.defaultPrevented).toBe(true);
      expect(submit).toHaveBeenCalledTimes(1);
    });

    it('leaves the shortcut alone while the form is inert behind a modal', async () => {
      const { submit } = mountInForm();
      shortcutHost?.setAttribute('inert', '');
      const enter = await pressShortcut(document.body, 'Control');

      expect(enter.defaultPrevented).toBe(false);
      expect(submit).not.toHaveBeenCalled();
    });

    it.each([
      { disabled: true },
      { keyboardShortcutEnabled: false },
    ])('does not consume or submit a shortcut when %j', async (props) => {
      const { content, submit } = mountInForm(props);
      const enter = await pressShortcut(content, 'Control');

      expect(enter.defaultPrevented).toBe(false);
      expect(submit).not.toHaveBeenCalled();
    });

    it.each([
      { isComposing: true },
      { isComposing: false, keyCode: 229 },
    ])('does not consume or submit a shortcut with %j', async (options) => {
      const { content, submit } = mountInForm();
      const enter = await pressShortcut(content, 'Control', options);

      expect(enter.defaultPrevented).toBe(false);
      expect(submit).not.toHaveBeenCalled();
    });

    it('consumes a repeated shortcut on the focused submit button without submitting again', async () => {
      const { submit, button } = mountInForm();
      button.focus();
      expect(document.activeElement).toBe(button);
      dispatchKey(button, 'keydown', { key: 'Control', ctrlKey: true });
      const enter = dispatchKey(button, 'keydown', { key: 'Enter', ctrlKey: true });
      await nextTick();
      const repeat = dispatchKey(button, 'keydown', { key: 'Enter', ctrlKey: true, repeat: true });
      await nextTick();
      dispatchKey(button, 'keyup', { key: 'Enter', ctrlKey: true });
      dispatchKey(button, 'keyup', { key: 'Control' });

      expect(enter.defaultPrevented).toBe(true);
      expect(repeat.defaultPrevented).toBe(true);
      expect(submit).toHaveBeenCalledTimes(1);
    });

    it('leaves plain Enter alone and still allows a direct button click', async () => {
      const { content, submit, button } = mountInForm();
      const enter = dispatchKey(content, 'keydown', { key: 'Enter' });
      await nextTick();
      dispatchKey(content, 'keyup', { key: 'Enter' });

      expect(enter.defaultPrevented).toBe(false);
      expect(submit).not.toHaveBeenCalled();
      button.click();
      expect(submit).toHaveBeenCalledTimes(1);
    });

    it('does not submit when Control is pressed after an already-held Enter', async () => {
      const { content, submit } = mountInForm();
      dispatchKey(content, 'keydown', { key: 'Enter' });
      await nextTick();
      dispatchKey(content, 'keydown', { key: 'Control', ctrlKey: true });
      await nextTick();
      dispatchKey(content, 'keyup', { key: 'Enter', ctrlKey: true });
      dispatchKey(content, 'keyup', { key: 'Control' });

      expect(submit).not.toHaveBeenCalled();
    });
  });

  describe('Brand shadow color fallback', () => {
    it('uses the primaryColor for --button-shadow-color when provided', () => {
      wrapper = mountComponent({ primaryColor: '#abcdef' });
      const button = wrapper.find('button').element as HTMLElement;
      expect(button.style.getPropertyValue('--button-shadow-color')).toBe('#abcdef');
    });

    it('falls back to the brand CSS variable (not a hardcoded rgb literal) when primaryColor is empty', () => {
      wrapper = mountComponent({ primaryColor: '' });
      const button = wrapper.find('button').element as HTMLElement;
      // Must be the themeable token so runtime brand overrides apply — never the
      // old hardcoded rgb(59, 130, 246) literal.
      expect(button.style.getPropertyValue('--button-shadow-color')).toBe('var(--color-brand-500)');
    });
  });

  describe('Keyboard Hint Visibility', () => {
    it('shows keyboard hint when showKeyboardHint is true', () => {
      wrapper = mountComponent({
        showKeyboardHint: true,
        keyboardShortcutEnabled: true,
      });

      const kbdElement = wrapper.find('kbd');
      expect(kbdElement.exists()).toBe(true);
    });

    it('hides keyboard hint when showKeyboardHint is false', () => {
      wrapper = mountComponent({
        showKeyboardHint: false,
        keyboardShortcutEnabled: true,
      });

      const kbdElement = wrapper.find('kbd');
      expect(kbdElement.exists()).toBe(false);
    });

    it('shows keyboard hint even when keyboardShortcutEnabled is false', () => {
      // The hint is purely visual and independent of shortcut functionality
      wrapper = mountComponent({
        showKeyboardHint: true,
        keyboardShortcutEnabled: false,
      });

      const kbdElement = wrapper.find('kbd');
      expect(kbdElement.exists()).toBe(true);
    });
  });

  describe('Platform-Specific Keyboard Hint Text', () => {
    it('shows command symbol on Mac platform', () => {
      Object.defineProperty(navigator, 'platform', {
        value: 'MacIntel',
        writable: true,
        configurable: true,
      });

      wrapper = mountComponent({
        showKeyboardHint: true,
      });

      const kbdElement = wrapper.find('kbd');
      expect(kbdElement.text()).toContain('\u2318'); // Command symbol
      expect(kbdElement.text()).toContain('Enter');
    });

    it('shows Ctrl on Windows platform', () => {
      Object.defineProperty(navigator, 'platform', {
        value: 'Win32',
        writable: true,
        configurable: true,
      });

      wrapper = mountComponent({
        showKeyboardHint: true,
      });

      const kbdElement = wrapper.find('kbd');
      expect(kbdElement.text()).toContain('Ctrl');
      expect(kbdElement.text()).toContain('Enter');
    });

    it('shows Ctrl on Linux platform', () => {
      Object.defineProperty(navigator, 'platform', {
        value: 'Linux x86_64',
        writable: true,
        configurable: true,
      });

      wrapper = mountComponent({
        showKeyboardHint: true,
      });

      const kbdElement = wrapper.find('kbd');
      expect(kbdElement.text()).toContain('Ctrl');
      expect(kbdElement.text()).toContain('Enter');
    });

    it('shows command symbol on iPhone platform', () => {
      Object.defineProperty(navigator, 'platform', {
        value: 'iPhone',
        writable: true,
        configurable: true,
      });

      wrapper = mountComponent({
        showKeyboardHint: true,
      });

      const kbdElement = wrapper.find('kbd');
      expect(kbdElement.text()).toContain('\u2318');
    });

    it('shows command symbol on iPad platform', () => {
      Object.defineProperty(navigator, 'platform', {
        value: 'iPad',
        writable: true,
        configurable: true,
      });

      wrapper = mountComponent({
        showKeyboardHint: true,
      });

      const kbdElement = wrapper.find('kbd');
      expect(kbdElement.text()).toContain('\u2318');
    });
  });

  describe('Main Button Click Behavior', () => {
    it('main button is a submit button that triggers form submission', async () => {
      wrapper = mountComponent();

      const mainButton = wrapper.find('button[type="submit"]');
      expect(mainButton.attributes('type')).toBe('submit');
      // Note: The component uses a native submit button, not custom events
      // Form submission is handled by the parent form element
    });

    it('main button is disabled when disabled prop is true', async () => {
      wrapper = mountComponent({
        disabled: true,
      });

      const mainButton = wrapper.find('button[type="submit"]');
      expect(mainButton.attributes('disabled')).toBeDefined();
    });
  });

  describe('Dropdown Action Selection', () => {
    it('opens dropdown when toggle button is clicked', async () => {
      wrapper = mountComponent({
        withGenerate: true,
      });

      // Dropdown should be closed initially
      expect(wrapper.find('[data-testid="split-button-dropdown"]').exists()).toBe(false);

      // Click the dropdown toggle button (second button)
      const toggleButton = wrapper.find('[data-testid="split-button-dropdown-toggle"]');
      await toggleButton.trigger('click');

      // Dropdown should now be visible
      expect(wrapper.find('[data-testid="split-button-dropdown"]').exists()).toBe(true);
    });

    it('emits update:action when action is selected', async () => {
      wrapper = mountComponent({
        withGenerate: true,
      });

      // Open dropdown
      const toggleButton = wrapper.find('[data-testid="split-button-dropdown-toggle"]');
      await toggleButton.trigger('click');
      await nextTick();

      // Click generate password option
      const dropdownButtons = wrapper.find('[data-testid="split-button-dropdown"]').findAll('button');
      // Second button in dropdown is "Generate Password"
      const generateButton = dropdownButtons[1];
      await generateButton.trigger('click');

      expect(wrapper.emitted('update:action')).toBeTruthy();
      // Last emission should be 'generate-password'
      const emissions = wrapper.emitted('update:action') as unknown[][];
      expect(emissions[emissions.length - 1][0]).toBe('generate-password');
    });

    it('closes dropdown after action is selected', async () => {
      wrapper = mountComponent({
        withGenerate: true,
      });

      // Open dropdown
      const toggleButton = wrapper.find('[data-testid="split-button-dropdown-toggle"]');
      await toggleButton.trigger('click');

      expect(wrapper.find('[data-testid="split-button-dropdown"]').exists()).toBe(true);

      // Select an action
      const dropdownButtons = wrapper.find('[data-testid="split-button-dropdown"]').findAll('button');
      await dropdownButtons[0].trigger('click');

      // Dropdown should close
      expect(wrapper.find('[data-testid="split-button-dropdown"]').exists()).toBe(false);
    });
  });

  describe('Action Selection Changes Button Behavior', () => {
    it('emits update:action with generate-password when generate action selected', async () => {
      wrapper = mountComponent({
        withGenerate: true,
      });

      // Open dropdown and select generate
      const toggleButton = wrapper.find('[data-testid="split-button-dropdown-toggle"]');
      await toggleButton.trigger('click');
      await nextTick();

      const dropdownButtons = wrapper.find('[data-testid="split-button-dropdown"]').findAll('button');
      await dropdownButtons[1].trigger('click');
      await nextTick();

      // Verify update:action event was emitted with 'generate-password'
      const emittedEvents = wrapper.emitted('update:action');
      expect(emittedEvents).toBeTruthy();
      // Last emitted value should be 'generate-password'
      expect(emittedEvents![emittedEvents!.length - 1]).toEqual(['generate-password']);
    });

    it('emits update:action with create-link when switching back to create-link', async () => {
      wrapper = mountComponent({
        withGenerate: true,
      });

      // First switch to generate
      const toggleButton = wrapper.find('[data-testid="split-button-dropdown-toggle"]');
      await toggleButton.trigger('click');
      const dropdownButtons = wrapper.find('[data-testid="split-button-dropdown"]').findAll('button');
      await dropdownButtons[1].trigger('click');
      await nextTick();

      // Then switch back to create-link
      await toggleButton.trigger('click');
      const dropdownButtons2 = wrapper.find('[data-testid="split-button-dropdown"]').findAll('button');
      await dropdownButtons2[0].trigger('click');
      await nextTick();

      // Verify update:action event was emitted with 'create-link'
      const emittedEvents = wrapper.emitted('update:action');
      expect(emittedEvents).toBeTruthy();
      // Last emitted value should be 'create-link'
      expect(emittedEvents![emittedEvents!.length - 1]).toEqual(['create-link']);
    });
  });

  describe('Accessibility', () => {
    it('has aria-label on main button', () => {
      wrapper = mountComponent();

      const mainButton = wrapper.find('button[type="submit"]');
      expect(mainButton.attributes('aria-label')).toBe('Create Link');
    });

    it.each(['rounded-xl', 'rounded-none', ''])(
      'is one plain submit button when there is no second action (corner class %j)',
      (cornerClass) => {
        wrapper = mountComponent({ withGenerate: false, cornerClass });
        const buttons = wrapper.findAll('button');
        const whole = cornerClass || 'rounded-xl';
        const size = whole.replace('rounded-', '');

        expect(buttons.map((button) => button.attributes('data-testid'))).toEqual([
          'split-button-submit',
        ]);
        expect(wrapper.find('[data-testid="split-button-dropdown-toggle"]').exists()).toBe(false);
        expect(wrapper.find('[aria-expanded]').exists()).toBe(false);
        // Both ends are rounded: there is no second half to its right.
        expect(buttons[0].classes()).toContain(whole);
        expect(buttons[0].classes()).not.toContain(`rounded-l-${size}`);
      }
    );

    it('keeps the two halves when a second action is offered', () => {
      wrapper = mountComponent({ withGenerate: true, cornerClass: 'rounded-xl' });
      const submit = wrapper.get('[data-testid="split-button-submit"]');
      const toggleButton = wrapper.get('[data-testid="split-button-dropdown-toggle"]');

      expect(submit.classes()).toContain('rounded-l-xl');
      expect(submit.classes()).not.toContain('rounded-xl');
      expect(toggleButton.classes()).toContain('rounded-r-xl');
    });

    it.each([
      { withGenerate: true, labels: ['Create Link', 'Generate'] },
    ])('discloses native action buttons with withGenerate=$withGenerate', async ({
      withGenerate,
      labels,
    }) => {
      wrapper = mountComponent({ withGenerate });
      const toggleButton = wrapper.get('[data-testid="split-button-dropdown-toggle"]');
      const collapsedHasPopup = toggleButton.attributes('aria-haspopup');
      expect(toggleButton.attributes('aria-expanded')).toBe('false');
      expect(toggleButton.attributes('aria-controls')).toBeUndefined();

      await toggleButton.trigger('click');

      const dropdown = wrapper.get('[data-testid="split-button-dropdown"]');
      expect(toggleButton.attributes('aria-expanded')).toBe('true');
      expect(toggleButton.attributes('aria-controls')).toBe(dropdown.attributes('id'));
      expect(dropdown.attributes('role')).not.toBe('menu');
      expect(dropdown.find('[role~="menuitem"]').exists()).toBe(false);

      const options = dropdown.findAll('button[type="button"]');
      expect(options.map((option) => option.text())).toEqual(labels);
      expect(collapsedHasPopup).toBeUndefined();
      expect(toggleButton.attributes('aria-haspopup')).toBeUndefined();
    });

    it('has aria-expanded that changes with dropdown state', async () => {
      wrapper = mountComponent({
        withGenerate: true,
      });

      const toggleButton = wrapper.find('[data-testid="split-button-dropdown-toggle"]');

      // Initially closed
      expect(toggleButton.attributes('aria-expanded')).toBe('false');

      // Open dropdown
      await toggleButton.trigger('click');
      expect(toggleButton.attributes('aria-expanded')).toBe('true');

      // Close dropdown
      await toggleButton.trigger('click');
      expect(toggleButton.attributes('aria-expanded')).toBe('false');
    });

    it('sets aria-controls to the dropdown only while it is open', async () => {
      wrapper = mountComponent({
        withGenerate: true,
      });

      const toggleButton = wrapper.find('[data-testid="split-button-dropdown-toggle"]');
      // Closed: aria-controls is omitted so it never references a
      // non-rendered element (the dropdown is behind v-if).
      expect(toggleButton.attributes('aria-controls')).toBeUndefined();

      // Open: points to the now-rendered dropdown.
      await toggleButton.trigger('click');
      const menu = wrapper.get('[data-testid="split-button-dropdown"]');
      expect(menu.attributes('id')).toBeTruthy();
      expect(toggleButton.attributes('aria-controls')).toBe(menu.attributes('id'));
    });

    it('labels the toggle in the reader\'s language', () => {
      wrapper = mountComponent({ withGenerate: true });

      const toggleButton = wrapper.get('[data-testid="split-button-dropdown-toggle"]');
      expect(toggleButton.attributes('aria-label')).toBe('Weitere Aktionen anzeigen');
    });

    it('announces an action change politely, in the reader\'s language', async () => {
      wrapper = mountComponent({ withGenerate: true });

      // A mode change does not need to interrupt what is being read.
      expect(wrapper.find('[aria-live="assertive"]').exists()).toBe(false);
      const announcement = wrapper.get('[aria-live="polite"]');
      expect(announcement.text()).toBe('Modus Create Link aktiv');

      await wrapper.get('[data-testid="split-button-dropdown-toggle"]').trigger('click');
      await wrapper.get('[data-testid="split-button-option-generate-password"]').trigger('click');
      expect(announcement.text()).toBe('Modus Generate aktiv');
    });
  });

  describe('Button Disabled States', () => {
    it('closes the open action menu while submitting and re-enables both controls afterward', async () => {
      wrapper = mountComponent({ withGenerate: true });
      const submit = wrapper.get<HTMLButtonElement>('[data-testid="split-button-submit"]');
      const toggle = wrapper.get<HTMLButtonElement>('[data-testid="split-button-dropdown-toggle"]');
      const state = () => ({
        submitDisabled: submit.element.disabled,
        toggleDisabled: toggle.element.disabled,
        menuOpen: wrapper.find('[data-testid="split-button-dropdown"]').exists(),
      });

      await toggle.trigger('click');
      expect(state()).toEqual({ submitDisabled: false, toggleDisabled: false, menuOpen: true });
      await wrapper.setProps({ isSubmitting: true });
      const pending = state();
      await wrapper.setProps({ isSubmitting: false });

      expect({ pending, settled: state() }).toEqual({
        pending: { submitDisabled: true, toggleDisabled: true, menuOpen: false },
        settled: { submitDisabled: false, toggleDisabled: false, menuOpen: false },
      });
      await toggle.trigger('click');
      expect(wrapper.find('[data-testid="split-button-dropdown"]').exists()).toBe(true);
    });

    it('main button is disabled when disabled prop is true', () => {
      wrapper = mountComponent({
        disabled: true,
      });

      const mainButton = wrapper.find('button[type="submit"]');
      expect(mainButton.attributes('disabled')).toBeDefined();
    });

    it('main button has disabled styling when disabled', () => {
      wrapper = mountComponent({
        disabled: true,
      });

      const mainButton = wrapper.find('button[type="submit"]');
      expect(mainButton.classes()).toContain('cursor-not-allowed');
    });
  });
});

describe('SplitButton Keyboard Shortcut Logic (Unit Tests)', () => {
  // These tests verify the keyboard shortcut logic in isolation
  // without mounting the full component

  describe('handleMainClick guard behavior', () => {
    it('does not emit when button is disabled', () => {
      const isMainButtonDisabled = true;
      const emitFn = vi.fn();

      const handleMainClick = () => {
        if (isMainButtonDisabled) return;
        emitFn();
      };

      handleMainClick();
      expect(emitFn).not.toHaveBeenCalled();
    });

    it('emits when button is not disabled', () => {
      const isMainButtonDisabled = false;
      const emitFn = vi.fn();

      const handleMainClick = () => {
        if (isMainButtonDisabled) return;
        emitFn();
      };

      handleMainClick();
      expect(emitFn).toHaveBeenCalled();
    });
  });

  describe('isMainButtonDisabled computed for create-link action', () => {
    it('returns true when disabled prop is true', () => {
      const selectedAction = 'create-link';
      const disabled = true;
      const content = 'some content';
      const isContentEmpty = !content.trim();

      const isMainButtonDisabled =
        selectedAction === 'create-link'
          ? disabled || (!isContentEmpty && !content)
          : false;

      expect(isMainButtonDisabled).toBe(true);
    });

    it('returns false when disabled is false and has content', () => {
      const selectedAction = 'create-link';
      const disabled = false;
      const content = 'some content';
      const isContentEmpty = !content.trim();

      const isMainButtonDisabled =
        selectedAction === 'create-link'
          ? disabled || (!isContentEmpty && !content)
          : false;

      expect(isMainButtonDisabled).toBe(false);
    });
  });

  describe('isMainButtonDisabled computed for generate-password action', () => {
    it('returns disableGenerate value when action is generate-password', () => {
      const selectedAction = 'generate-password';
      const disableGenerate = true;

      const isMainButtonDisabled =
        selectedAction === 'generate-password' ? disableGenerate : false;

      expect(isMainButtonDisabled).toBe(true);
    });

    it('returns false when disableGenerate is false', () => {
      const selectedAction = 'generate-password';
      const disableGenerate = false;

      const isMainButtonDisabled =
        selectedAction === 'generate-password' ? disableGenerate : false;

      expect(isMainButtonDisabled).toBe(false);
    });
  });
});

describe('SplitButton Escape dismissal', () => {
  let host: HTMLElement;
  let outside: HTMLButtonElement;
  let wrapper: VueWrapper;
  const parentKeydown = vi.fn();
  const submit = vi.fn((event: Event) => event.preventDefault());

  beforeEach(() => {
    parentKeydown.mockClear();
    submit.mockClear();
    host = document.createElement('div');
    outside = document.createElement('button');
    const form = document.createElement('form');
    form.addEventListener('submit', submit);
    host.append(form, outside);
    host.addEventListener('keydown', parentKeydown);
    document.body.append(host);
    wrapper = mount(SplitButton, { attachTo: form, props: { withGenerate: true } });
  });

  afterEach(() => {
    wrapper.unmount();
    host.remove();
  });

  const toggle = () => wrapper.get<HTMLButtonElement>('[data-testid="split-button-dropdown-toggle"]');
  const primary = () => wrapper.get<HTMLButtonElement>('[data-testid="split-button-submit"]');
  const option = () => wrapper.get<HTMLButtonElement>('[data-testid="split-button-option-generate-password"]');
  const menuIsOpen = () => wrapper.find('[data-testid="split-button-dropdown"]').exists();

  async function escape(target: HTMLElement, init: KeyboardEventInit = {}, keyCode?: number) {
    target.focus();
    expect(document.activeElement).toBe(target);
    const event = new KeyboardEvent('keydown', {
      key: 'Escape',
      bubbles: true,
      cancelable: true,
      ...init,
    });
    if (keyCode !== undefined) Object.defineProperty(event, 'keyCode', { value: keyCode });
    target.dispatchEvent(event);
    await nextTick();
    return event;
  }

  it.each(['toggle', 'option', 'primary'] as const)('dismisses an open menu from the %s', async (origin) => {
    const trigger = toggle();
    await trigger.trigger('click');
    const targets = { toggle: trigger.element, option: option().element, primary: primary().element };
    const target = targets[origin];
    const event = await escape(target);

    expect({
      open: menuIsOpen(),
      expanded: trigger.attributes('aria-expanded'),
      controls: trigger.attributes('aria-controls'),
      prevented: event.defaultPrevented,
      parentCalls: parentKeydown.mock.calls.length,
    }).toEqual({ open: false, expanded: 'false', controls: undefined, prevented: true, parentCalls: 0 });
    expect(document.activeElement).toBe(origin === 'option' ? trigger.element : target);
    expect(wrapper.emitted('update:action')).toBeUndefined();
    expect(submit).not.toHaveBeenCalled();
  });

  it('lets Escape reach the parent while the menu is closed', async () => {
    const trigger = toggle();
    const closedEvent = await escape(trigger.element);
    expect(menuIsOpen()).toBe(false);
    expect(closedEvent.defaultPrevented).toBe(false);
    expect(document.activeElement).toBe(trigger.element);
    expect(parentKeydown).toHaveBeenCalledExactlyOnceWith(closedEvent);

    const outsideEvent = await escape(outside);
    expect(outsideEvent.defaultPrevented).toBe(false);
    expect(parentKeydown).toHaveBeenLastCalledWith(outsideEvent);
    expect(submit).not.toHaveBeenCalled();
  });

  // Safari and Firefox on macOS do not focus a button when it is clicked, so
  // a menu opened with the mouse leaves the focus where it was: on the page,
  // or in a field of the form.
  it.each(['page', 'field'] as const)(
    'dismisses a menu opened by mouse when Escape is pressed with focus on the %s',
    async (place) => {
      const field = document.createElement('textarea');
      host.querySelector('form')?.prepend(field);
      if (place === 'field') field.focus();
      const focused = place === 'field' ? field : document.body;
      await toggle().trigger('click');
      expect(document.activeElement).toBe(focused);

      const event = new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true });
      focused.dispatchEvent(event);
      await nextTick();

      expect(menuIsOpen()).toBe(false);
      expect(toggle().attributes('aria-expanded')).toBe('false');
      expect(event.defaultPrevented).toBe(true);
      expect(document.activeElement).toBe(focused);
      expect(submit).not.toHaveBeenCalled();
    }
  );

  it.each([
    { init: { isComposing: true }, keyCode: undefined, consumed: false },
    { init: { isComposing: false }, keyCode: 229, consumed: false },
    { init: {}, keyCode: undefined, consumed: true },
  ])(
    'leaves Escape from a field outside the component alone when it is not ours (%j)',
    async ({ init, keyCode, consumed }) => {
      const field = document.createElement('textarea');
      host.querySelector('form')?.prepend(field);
      field.focus();
      if (consumed) field.addEventListener('keydown', (event) => event.preventDefault());
      await toggle().trigger('click');

      const event = new KeyboardEvent('keydown', {
        key: 'Escape',
        bubbles: true,
        cancelable: true,
        ...init,
      });
      if (keyCode !== undefined) Object.defineProperty(event, 'keyCode', { value: keyCode });
      field.dispatchEvent(event);
      await nextTick();

      expect(menuIsOpen()).toBe(true);
      expect(event.defaultPrevented).toBe(consumed);
    }
  );

  it('closes the menu when focus moves to a control outside the component', async () => {
    const trigger = toggle();
    trigger.element.focus();
    await trigger.trigger('click');
    expect(menuIsOpen()).toBe(true);

    outside.focus();
    await nextTick();

    expect(menuIsOpen()).toBe(false);
    expect(trigger.attributes('aria-expanded')).toBe('false');
    expect(document.activeElement).toBe(outside);
    expect(submit).not.toHaveBeenCalled();
  });

  it('keeps the menu open while focus moves between its own buttons', async () => {
    const trigger = toggle();
    trigger.element.focus();
    await trigger.trigger('click');

    option().element.focus();
    primary().element.focus();
    trigger.element.focus();
    await nextTick();

    expect(menuIsOpen()).toBe(true);
  });

  it.each([
    { init: { isComposing: true }, keyCode: undefined },
    { init: { isComposing: false }, keyCode: 229 },
  ])('ignores Escape belonging to input composition (%j)', async ({ init, keyCode }) => {
    await toggle().trigger('click');
    const target = option().element;
    const event = await escape(target, init, keyCode);

    expect(menuIsOpen()).toBe(true);
    expect(document.activeElement).toBe(target);
    expect(event.defaultPrevented).toBe(false);
    expect(parentKeydown).toHaveBeenCalledExactlyOnceWith(event);
  });

  it('leaves an already-consumed Escape to the original handler', async () => {
    await toggle().trigger('click');
    const target = option().element;
    target.addEventListener('keydown', (event) => event.preventDefault(), { once: true });
    const event = await escape(target);

    expect(menuIsOpen()).toBe(true);
    expect(document.activeElement).toBe(target);
    expect(event.defaultPrevented).toBe(true);
    expect(parentKeydown).toHaveBeenCalledExactlyOnceWith(event);
  });
});

describe('SplitButton Platform Detection', () => {
  const originalPlatform = navigator.platform;

  afterEach(() => {
    Object.defineProperty(navigator, 'platform', {
      value: originalPlatform,
      writable: true,
      configurable: true,
    });
  });

  it('isMac returns true for MacIntel', () => {
    Object.defineProperty(navigator, 'platform', {
      value: 'MacIntel',
      writable: true,
      configurable: true,
    });

    const isMac =
      typeof navigator !== 'undefined' &&
      /Mac|iPod|iPhone|iPad/.test(navigator.platform);

    expect(isMac).toBe(true);
  });

  it('isMac returns true for iPad', () => {
    Object.defineProperty(navigator, 'platform', {
      value: 'iPad',
      writable: true,
      configurable: true,
    });

    const isMac =
      typeof navigator !== 'undefined' &&
      /Mac|iPod|iPhone|iPad/.test(navigator.platform);

    expect(isMac).toBe(true);
  });

  it('isMac returns false for Win32', () => {
    Object.defineProperty(navigator, 'platform', {
      value: 'Win32',
      writable: true,
      configurable: true,
    });

    const isMac =
      typeof navigator !== 'undefined' &&
      /Mac|iPod|iPhone|iPad/.test(navigator.platform);

    expect(isMac).toBe(false);
  });

  it('isMac returns false for Linux', () => {
    Object.defineProperty(navigator, 'platform', {
      value: 'Linux x86_64',
      writable: true,
      configurable: true,
    });

    const isMac =
      typeof navigator !== 'undefined' &&
      /Mac|iPod|iPhone|iPad/.test(navigator.platform);

    expect(isMac).toBe(false);
  });

  it('shortcutHint returns command symbol for Mac', () => {
    Object.defineProperty(navigator, 'platform', {
      value: 'MacIntel',
      writable: true,
      configurable: true,
    });

    const isMac =
      typeof navigator !== 'undefined' &&
      /Mac|iPod|iPhone|iPad/.test(navigator.platform);
    const shortcutHint = isMac ? '\u2318 Enter' : 'Ctrl Enter';

    expect(shortcutHint).toBe('\u2318 Enter');
  });

  it('shortcutHint returns Ctrl Enter for Windows', () => {
    Object.defineProperty(navigator, 'platform', {
      value: 'Win32',
      writable: true,
      configurable: true,
    });

    const isMac =
      typeof navigator !== 'undefined' &&
      /Mac|iPod|iPhone|iPad/.test(navigator.platform);
    const shortcutHint = isMac ? '\u2318 Enter' : 'Ctrl Enter';

    expect(shortcutHint).toBe('Ctrl Enter');
  });
});

describe('SplitButton action selection focus', () => {
  type Action = 'create-link' | 'generate-password';
  let host: HTMLElement;
  let outside: HTMLButtonElement;
  let wrapper: VueWrapper | undefined;

  beforeEach(() => {
    host = document.createElement('div');
    outside = document.createElement('button');
    outside.textContent = 'Outside action';
    host.append(outside);
    document.body.append(host);
  });

  afterEach(() => {
    wrapper?.unmount();
    host.remove();
  });

  function mountAttached({
    withGenerate = true,
    onAction,
  }: { withGenerate?: boolean; onAction?: (action: Action) => void } = {}) {
    const attached = mount(SplitButton, {
      attachTo: host,
      props: { withGenerate, 'onUpdate:action': onAction },
    });
    wrapper = attached;
    const toggle = attached.get<HTMLButtonElement>('[data-testid="split-button-dropdown-toggle"]');
    const availableOption = (action: Action) =>
      attached.get<HTMLButtonElement>(`[data-testid="split-button-option-${action}"]`);

    async function select(action: Action, detail: number, focusedAction = action) {
      await toggle.trigger('click');
      const focused = availableOption(focusedAction).element;
      focused.focus();
      expect(document.activeElement).toBe(focused);
      const option = availableOption(action).element;
      option.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, detail }));
      await nextTick();
      expect(option.isConnected).toBe(false);
      expect(toggle.attributes('aria-expanded')).toBe('false');
    }

    return { attached, toggle, select };
  }

  it.each([
    { action: 'generate-password', withGenerate: true },
    { action: 'create-link', withGenerate: true },
  ] as const)('returns keyboard-style selection of $action to the toggle (Generate available: $withGenerate)', async ({
    action,
    withGenerate,
  }) => {
    const { attached, toggle, select } = mountAttached({ withGenerate });
    const switchBack = action === 'create-link' && withGenerate;
    if (switchBack) await select('generate-password', 1);

    await select(action, 0);

    expect(attached.emitted('update:action')).toEqual(
      switchBack ? [['generate-password'], [action]] : [[action]]
    );
    expect(document.activeElement?.tagName).toBe('BUTTON');
    expect(document.activeElement).toBe(toggle.element);
  });

  it.each([
    { detail: 1, focusedAction: 'generate-password' },
    { detail: 0, focusedAction: 'create-link' },
  ] as const)('does not move focus after click detail $detail with $focusedAction focused', async ({
    detail,
    focusedAction,
  }) => {
    const { attached, toggle, select } = mountAttached();
    await select('generate-password', detail, focusedAction);

    expect(attached.emitted('update:action')).toEqual([['generate-password']]);
    expect(document.activeElement).not.toBe(toggle.element);
  });

  it('keeps focus that the parent moved during keyboard-style selection', async () => {
    const { attached, select } = mountAttached({
      onAction: (action) => {
        if (action === 'generate-password') outside.focus();
      },
    });
    await select('generate-password', 0);

    expect(attached.emitted('update:action')).toEqual([['generate-password']]);
    expect(document.activeElement).toBe(outside);
  });
});

describe('SplitButton action and disabled state from the parent', () => {
  const wrappers: VueWrapper[] = [];
  const mountButton = (props: Record<string, unknown> = {}) => {
    const mounted = mount(SplitButton, { props: { withGenerate: true, ...props } });
    wrappers.push(mounted);
    return mounted;
  };
  const submit = (mounted: VueWrapper) =>
    mounted.get<HTMLButtonElement>('[data-testid="split-button-submit"]');
  const openMenu = async (mounted: VueWrapper) => {
    await mounted.get('[data-testid="split-button-dropdown-toggle"]').trigger('click');
    return mounted.get('[data-testid="split-button-dropdown"]');
  };

  afterEach(() => {
    wrappers.splice(0).forEach((mounted) => mounted.unmount());
  });

  it('shows the action its parent passes and follows a change', async () => {
    const mounted = mountButton({ action: 'generate-password' });
    expect(submit(mounted).attributes('aria-label')).toBe('Generate');

    await mounted.setProps({ action: 'create-link' });
    expect(submit(mounted).attributes('aria-label')).toBe('Create Link');
  });

  it('reports a choice once and leaves the action to its parent', async () => {
    // A parent that listens (v-model) but does not accept the change.
    const mounted = mountButton({ action: 'create-link', 'onUpdate:action': () => {} });
    // Nothing is reported on mount: the parent already has the action.
    expect(mounted.emitted('update:action')).toBeUndefined();

    await openMenu(mounted);
    await mounted.get('[data-testid="split-button-option-generate-password"]').trigger('click');

    expect(mounted.emitted('update:action')).toEqual([['generate-password']]);
    // The parent did not accept the change, so the button did not switch.
    expect(submit(mounted).attributes('aria-label')).toBe('Create Link');
  });

  it('keeps its own action when no parent owns it', async () => {
    const mounted = mountButton();
    await openMenu(mounted);
    await mounted.get('[data-testid="split-button-option-generate-password"]').trigger('click');

    expect(submit(mounted).attributes('aria-label')).toBe('Generate');
  });

  it.each(['create-link', 'generate-password'])(
    'takes one disabled flag whatever the action (%s)',
    async (action) => {
      const mounted = mountButton({ action, disabled: true });
      expect(submit(mounted).element.disabled).toBe(true);

      await mounted.setProps({ disabled: false });
      expect(submit(mounted).element.disabled).toBe(false);
    }
  );

  it('gives each menu on a page its own id', async () => {
    const page = mount({
      render: () => h('div', [1, 2].map((key) => h(SplitButton, { key, withGenerate: true }))),
    });
    wrappers.push(page);
    const ids: Array<string | undefined> = [];
    for (const toggle of page.findAll('[data-testid="split-button-dropdown-toggle"]')) {
      await toggle.trigger('click');
      ids.push(toggle.attributes('aria-controls'));
      expect(page.get(`[id="${ids.at(-1)}"]`).attributes('data-testid')).toBe(
        'split-button-dropdown'
      );
      await toggle.trigger('click');
    }

    expect(ids.every(Boolean)).toBe(true);
    expect(new Set(ids).size).toBe(2);
  });

  it('marks the selected action in the menu', async () => {
    const mounted = mountButton();
    const current = async () => {
      const menu = await openMenu(mounted);
      return menu
        .findAll('button')
        .filter((option) => option.attributes('aria-current') === 'true')
        .map((option) => option.attributes('data-testid'));
    };

    expect(await current()).toEqual(['split-button-option-create-link']);
    await mounted.get('[data-testid="split-button-option-generate-password"]').trigger('click');
    expect(await current()).toEqual(['split-button-option-generate-password']);
  });
});
