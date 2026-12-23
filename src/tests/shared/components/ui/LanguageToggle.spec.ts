// src/tests/shared/components/ui/LanguageToggle.spec.ts
//
// LanguageToggle while a switch is loading (F20). The visitor's latest choice
// is the pending locale, if any, else the active one: it decides whether a
// pick is a new choice, whether "reset to default" is offered, and the name
// in the menu header. While nl loads the page is still English, and picking
// English again must supersede the pending switch, not be ignored as "already
// active".
//
// useLanguage is replaced with plain refs so each state can be set directly;
// the store's side of a superseded switch is in the languageStore specs.
//
// The keyboard and placement suites below cover what the Playwright specs
// e2e/i18n/footer-language-menu-keyboard.spec.ts and
// e2e/i18n/footer-language-menu.spec.ts check in a browser. Those run in
// container-e2e, which a merge request pipeline only offers as a manual
// job, so these are the tests that run before a merge. The browser specs
// keep what jsdom cannot show: Tab order and real layout.

import { flushPromises, mount, type VueWrapper } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';

const language = vi.hoisted(() => ({
  currentLocale: null as unknown as { value: string },
  pendingLocale: null as unknown as { value: string | null },
  updateLanguage: null as unknown as ReturnType<typeof vi.fn>,
}));

vi.mock('@/shared/composables/useLanguage', () => ({
  useLanguage: () => ({
    currentLocale: language.currentLocale,
    pendingLocale: language.pendingLocale,
    supportedLocalesWithNames: ref({ en: 'English', nl: 'Nederlands', bg: 'Български' }),
    updateLanguage: language.updateLanguage,
    initializeLanguage: vi.fn(),
  }),
}));

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: { name: 'OIcon', template: '<span class="o-icon" />' },
}));

import LanguageToggle from '@/shared/components/ui/LanguageToggle.vue';
import { createTestI18n } from '@tests/setup';
import { expectNoA11yViolations } from '@tests/support/axe';

describe('LanguageToggle while a switch loads (F20)', () => {
  let wrapper: VueWrapper | undefined;

  beforeEach(() => {
    language.currentLocale = ref('en');
    language.pendingLocale = ref(null);
    language.updateLanguage = vi.fn(async () => undefined);
  });

  afterEach(() => {
    wrapper?.unmount();
    wrapper = undefined;
  });

  async function openMenu() {
    wrapper = mount(LanguageToggle, { global: { plugins: [createTestI18n()] } });
    await wrapper.find('[data-testid="language-toggle"]').trigger('click');
    return wrapper;
  }

  const item = (code: string) => wrapper!.find(`[role="menuitemradio"][lang="${code}"]`);
  // With pass-through i18n the reset button's title is its key.
  const resetButton = () => wrapper!.find('button[title="web.layout.reset_to_default_language"]');
  const menuHeader = () => wrapper!.find('[role="presentation"]');

  it('ignores a pick of the active locale when nothing is loading', async () => {
    await openMenu();

    await item('en').trigger('click');

    expect(language.updateLanguage).not.toHaveBeenCalled();
  });

  it('treats a pick of the active locale as a new choice while another one loads', async () => {
    language.pendingLocale.value = 'nl';
    await openMenu();

    await item('en').trigger('click');

    expect(language.updateLanguage).toHaveBeenCalledWith('en');
  });

  it('ignores a second pick of the locale that is loading', async () => {
    language.pendingLocale.value = 'nl';
    await openMenu();

    await item('nl').trigger('click');

    expect(language.updateLanguage).not.toHaveBeenCalled();
  });

  it('names the loading locale in the header and offers to reset to the default', async () => {
    language.pendingLocale.value = 'nl';
    await openMenu();

    expect(menuHeader().text()).toContain('Nederlands');
    expect(resetButton().exists()).toBe(true);

    await resetButton().trigger('click');
    expect(language.updateLanguage).toHaveBeenCalledWith('en');
  });

  it('offers no reset with the default active and nothing loading', async () => {
    await openMenu();

    expect(menuHeader().text()).toContain('English');
    expect(resetButton().exists()).toBe(false);
  });

  // updateLanguage resolves whether the switch took effect or not.
  it('announces a switch only once its locale is active', async () => {
    await openMenu();

    await item('bg').trigger('click');
    await flushPromises();
    expect(wrapper!.emitted('localeChanged')).toBeUndefined();

    language.updateLanguage.mockImplementation(async () => {
      language.currentLocale.value = 'nl';
    });
    await wrapper!.find('[data-testid="language-toggle"]').trigger('click');
    await item('nl').trigger('click');
    await flushPromises();
    expect(wrapper!.emitted('localeChanged')).toEqual([['nl']]);
  });
});

describe('LanguageToggle keyboard use', () => {
  let wrapper: VueWrapper | undefined;

  beforeEach(() => {
    language.currentLocale = ref('en');
    language.pendingLocale = ref(null);
    language.updateLanguage = vi.fn(async () => undefined);
  });

  afterEach(() => {
    wrapper?.unmount();
    wrapper = undefined;
  });

  // Attached to the document: focus() moves document.activeElement only for
  // an element that is in it.
  function mountToggle() {
    wrapper = mount(LanguageToggle, {
      attachTo: document.body,
      global: { plugins: [createTestI18n()] },
    });
    return wrapper;
  }

  const toggle = () => wrapper!.find('[data-testid="language-toggle"]');
  const menu = () => wrapper!.find('[role="menu"]');
  const items = () =>
    wrapper!.findAll<HTMLButtonElement>('[role="menuitemradio"]').map((found) => found.element);
  const focused = () => document.activeElement;

  // A key press on whatever has focus, as a browser sends it: it bubbles to
  // the menu's handlers and can be cancelled. Returns whether a handler
  // called preventDefault.
  async function press(key: string) {
    const event = new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true });
    document.activeElement!.dispatchEvent(event);
    await flushPromises();
    return event.defaultPrevented;
  }

  async function openWith(key: string) {
    mountToggle();
    (toggle().element as HTMLElement).focus();
    return press(key);
  }

  // The toggle is a button: without preventDefault, Enter and Space would
  // also click it, which closes the menu the key just opened, and Space and
  // ArrowDown would scroll the page.
  it.each([
    ['Enter', 'Enter'],
    ['Space', ' '],
    ['ArrowDown', 'ArrowDown'],
  ])('opens the menu with %s on the toggle and cancels the key', async (_name, key) => {
    const prevented = await openWith(key);

    expect(menu().exists()).toBe(true);
    expect(toggle().attributes('aria-expanded')).toBe('true');
    expect(prevented).toBe(true);
  });

  it('keeps the menu open when the opening key is pressed again', async () => {
    await openWith('Enter');

    await press('Enter');
    await press(' ');

    expect(menu().exists()).toBe(true);
  });

  it('leaves the menu closed for a key that does not open it', async () => {
    const prevented = await openWith('a');

    expect(menu().exists()).toBe(false);
    expect(prevented).toBe(false);
  });

  it('moves focus down and up one language at a time', async () => {
    await openWith('Enter');
    const [first, second] = items();
    first.focus();

    expect(await press('ArrowDown')).toBe(true);
    expect(focused()).toBe(second);

    expect(await press('ArrowUp')).toBe(true);
    expect(focused()).toBe(first);
  });

  it('wraps from the first language to the last and back', async () => {
    await openWith('Enter');
    const all = items();
    const first = all[0];
    const last = all[all.length - 1];
    expect(all).toHaveLength(3);
    first.focus();

    await press('ArrowUp');
    expect(focused()).toBe(last);

    await press('ArrowDown');
    expect(focused()).toBe(first);
  });

  // The reset button in the header is the first item of the menu.
  it('includes the reset button in the arrow keys', async () => {
    language.currentLocale.value = 'nl';
    await openWith('Enter');
    const all = items();
    const reset = wrapper!.find('button[title="web.layout.reset_to_default_language"]')
      .element as HTMLElement;

    reset.focus();
    await press('ArrowDown');
    expect(focused()).toBe(all[0]);

    await press('ArrowUp');
    expect(focused()).toBe(reset);

    await press('ArrowUp');
    expect(focused()).toBe(all[all.length - 1]);

    await press('ArrowDown');
    expect(focused()).toBe(reset);
  });

  it('closes the menu with Escape from a language', async () => {
    await openWith('Enter');
    items()[1].focus();

    await press('Escape');

    expect(menu().exists()).toBe(false);
    expect(toggle().attributes('aria-expanded')).toBe('false');
  });

  it('closes the menu with Escape while focus is still on the toggle', async () => {
    await openWith('ArrowDown');

    await press('Escape');

    expect(menu().exists()).toBe(false);
  });

  it('navigates again after the menu is closed and reopened', async () => {
    await openWith('Enter');
    items()[0].focus();
    await press('Escape');

    (toggle().element as HTMLElement).focus();
    await press(' ');
    const all = items();
    all[0].focus();
    await press('ArrowUp');

    expect(focused()).toBe(all[all.length - 1]);
  });

  it('stops answering Escape once unmounted', async () => {
    await openWith('Enter');
    const removed = vi.spyOn(document, 'removeEventListener');

    wrapper!.unmount();
    wrapper = undefined;

    expect(removed).toHaveBeenCalledWith('keydown', expect.any(Function));
    removed.mockRestore();
  });
});

describe('LanguageToggle menu semantics (R7-13)', () => {
  let wrapper: VueWrapper | undefined;
  let host: HTMLElement;

  beforeEach(() => {
    language.currentLocale = ref('nl');
    language.pendingLocale = ref(null);
    language.updateLanguage = vi.fn(async () => undefined);

    // The page around the component. It is `relative` too, as most of the
    // app's containers are.
    host = document.createElement('div');
    host.className = 'relative';
    host.innerHTML = '<button type="button">Elsewhere</button><div data-mount></div>';
    document.body.appendChild(host);
  });

  afterEach(() => {
    wrapper?.unmount();
    wrapper = undefined;
    host.remove();
  });

  async function openMenu() {
    wrapper = mount(LanguageToggle, {
      attachTo: host.querySelector<HTMLElement>('[data-mount]')!,
      global: { plugins: [createTestI18n()] },
    });
    await wrapper.find('[data-testid="language-toggle"]').trigger('click');
    return wrapper;
  }

  const menu = () => wrapper!.find('[role="menu"]');
  const checked = () =>
    wrapper!
      .findAll('[role="menuitemradio"]')
      .map((item) => [item.attributes('lang'), item.attributes('aria-checked')]);

  it('offers the languages as a choice of one, with the active one checked', async () => {
    await openMenu();

    expect(checked()).toEqual([
      ['en', 'false'],
      ['nl', 'true'],
      ['bg', 'false'],
    ]);
    // aria-selected is not allowed on a menu item.
    expect(menu().find('[aria-selected]').exists()).toBe(false);
  });

  it('makes the reset button a menu item', async () => {
    await openMenu();

    const reset = menu().find('button[title="web.layout.reset_to_default_language"]');
    expect(reset.attributes('role')).toBe('menuitem');
  });

  it('points the toggle at the menu', async () => {
    await openMenu();

    const toggle = wrapper!.find('[data-testid="language-toggle"]');
    expect(menu().attributes('id')).toBeTruthy();
    expect(toggle.attributes('aria-controls')).toBe(menu().attributes('id'));
  });

  it('has no accessibility violations while open', async () => {
    await openMenu();

    await expectNoA11yViolations(wrapper!);
  });

  it('closes on a click elsewhere in a positioned container', async () => {
    await openMenu();
    // A second click by a visitor is a later task than the opening one, and
    // onClickOutside handles one click per task.
    await new Promise((resolve) => setTimeout(resolve));

    host.querySelector('button')!.click();
    await flushPromises();

    expect(menu().exists()).toBe(false);
  });

  it('stays open on a click inside the menu that picks nothing', async () => {
    await openMenu();

    await menu().find('[role="presentation"]').trigger('click');

    expect(menu().exists()).toBe(true);
  });
});

// The menu hangs from the toggle's right edge. In a narrow window that
// would put its left edge outside the viewport, so the component moves the
// panel to keep 8 px on each side and follows the window as it resizes.
// jsdom does no layout: the sizes the component reads are set here.
describe('LanguageToggle menu placement', () => {
  let wrapper: VueWrapper | undefined;
  let frames: FrameRequestCallback[];
  let viewportWidth: number;
  let toggleRight: number;
  const PANEL_WIDTH = 224; // w-56

  beforeEach(() => {
    language.currentLocale = ref('en');
    language.pendingLocale = ref(null);
    language.updateLanguage = vi.fn(async () => undefined);

    frames = [];
    vi.stubGlobal('requestAnimationFrame', (callback: FrameRequestCallback) => frames.push(callback));
    vi.stubGlobal('cancelAnimationFrame', (handle: number) => {
      delete frames[handle - 1];
    });
    vi.spyOn(document.documentElement, 'clientWidth', 'get').mockImplementation(
      () => viewportWidth
    );
    vi.spyOn(HTMLElement.prototype, 'offsetWidth', 'get').mockImplementation(() => PANEL_WIDTH);
    vi.spyOn(HTMLElement.prototype, 'getBoundingClientRect').mockImplementation(
      () => ({ right: toggleRight }) as DOMRect
    );
  });

  afterEach(() => {
    wrapper?.unmount();
    wrapper = undefined;
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  async function openAt(width: number, right: number) {
    viewportWidth = width;
    toggleRight = right;
    wrapper = mount(LanguageToggle, {
      attachTo: document.body,
      global: { plugins: [createTestI18n()] },
    });
    await wrapper.find('[data-testid="language-toggle"]').trigger('click');
    await flushPromises();
    return wrapper.find('[role="menu"]').element as HTMLElement;
  }

  // Runs the frame the component asked for, as the browser would.
  function nextFrame() {
    const callback = frames[frames.length - 1];
    expect(callback, 'a frame is requested while the menu is open').toBeTypeOf('function');
    callback(0);
  }

  // Where the panel's edges are, from the offset the component set.
  const edges = (panel: HTMLElement) => {
    const right = toggleRight - parseFloat(panel.style.right);
    return { left: right - PANEL_WIDTH, right };
  };

  it('aligns the menu with the toggle where there is room', async () => {
    const panel = await openAt(1100, 700);

    expect(panel.style.right).toBe('0px');
    expect(panel.style.maxWidth).toBe('1084px');
  });

  it('moves the menu right when its left edge would leave a narrow window', async () => {
    // A centred toggle at 320 px: aligned with it, the panel would start
    // at 180 - 224 = -44.
    const panel = await openAt(320, 180);

    expect(edges(panel)).toEqual({ left: 8, right: 232 });
    expect(panel.style.maxWidth).toBe('304px');
  });

  it('moves the menu left when the toggle is past the right edge', async () => {
    const panel = await openAt(320, 340);

    expect(edges(panel)).toEqual({ left: 88, right: 312 });
  });

  it('follows the window from 320 px to 1100 px and back', async () => {
    const panel = await openAt(320, 180);
    expect(edges(panel).left).toBe(8);

    viewportWidth = 1100;
    toggleRight = 700;
    nextFrame();
    expect(panel.style.right).toBe('0px');
    expect(panel.style.maxWidth).toBe('1084px');

    viewportWidth = 320;
    toggleRight = 180;
    nextFrame();
    expect(edges(panel)).toEqual({ left: 8, right: 232 });
    expect(panel.style.maxWidth).toBe('304px');
  });

  it('stops following the window once the menu closes', async () => {
    await openAt(320, 180);
    const requested = frames.length;

    await wrapper!.find('[data-testid="language-toggle"]').trigger('click');
    await flushPromises();

    expect(wrapper!.find('[role="menu"]').exists()).toBe(false);
    expect(frames[requested - 1]).toBeUndefined();
  });
});
