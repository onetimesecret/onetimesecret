// src/tests/shared/components/navigation/ScopeSwitcher.spec.ts

/**
 * Unit tests for the featurized <ScopeSwitcher> engine.
 *
 * These exercise the engine's contract in isolation (independent of the
 * Organization/Domain adapters) against the REAL @headlessui/vue Menu:
 *   - it renders normalized items and reflects current/disabled state
 *   - `select` is emitted AND the dropdown closes
 *   - the gear button emits `open-settings`, stops row selection, and closes
 *     (the exact interaction that used to regress in the copy-pasted switchers)
 *   - disabled rows neither select nor navigate
 *   - `canManage` gates the divider + footer region
 *   - the header/visual/badge/footer slots render adapter content
 *
 * Only OIcon is stubbed; HeadlessUI is real so open/close is genuinely tested.
 */

import { flushPromises, mount, VueWrapper } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { h, nextTick } from 'vue';
import ScopeSwitcher from '@/shared/components/navigation/ScopeSwitcher.vue';
import type { ScopeSwitcherItem } from '@/shared/components/navigation/scopeSwitcher';

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: {
    name: 'OIcon',
    template: '<span class="o-icon" :data-icon="name" />',
    props: ['collection', 'name', 'class', 'ariaLabel'],
  },
}));

const items: ScopeSwitcherItem[] = [
  { id: 'a', label: 'Alpha', isCurrent: true, hasSettings: true },
  { id: 'b', label: 'Beta', isCurrent: false, hasSettings: true },
  { id: 'c', label: 'Canonical', isCurrent: false, disabled: true, disabledReason: 'no settings' },
];

const baseProps = {
  items,
  header: 'MY SCOPES',
  triggerAriaLabel: 'Switch scope',
  lockedTitle: 'Locked',
  settingsLabel: 'Scope settings',
  testid: 'scope-switcher',
  itemTestid: 'scope-item',
};

const dropdown = (w: VueWrapper) => w.find('[data-testid="scope-switcher-dropdown"]');

async function openMenu(w: VueWrapper) {
  await w.get('[data-testid="scope-switcher-trigger"]').trigger('click');
  await nextTick();
  await flushPromises();
  expect(dropdown(w).exists()).toBe(true);
}

describe('ScopeSwitcher engine', () => {
  let wrapper: VueWrapper;

  afterEach(() => {
    if (wrapper) wrapper.unmount();
  });

  it('renders a row per item with the id-based test id', async () => {
    wrapper = mount(ScopeSwitcher, { props: baseProps, attachTo: document.body });
    await openMenu(wrapper);

    expect(wrapper.get('[data-testid="scope-item-a"]').text()).toContain('Alpha');
    expect(wrapper.get('[data-testid="scope-item-b"]').text()).toContain('Beta');
    expect(wrapper.find('[data-testid="scope-item-c"]').exists()).toBe(true);
  });

  it('marks only the current row with aria-current', async () => {
    wrapper = mount(ScopeSwitcher, { props: baseProps, attachTo: document.body });
    await openMenu(wrapper);

    // The checkmark is aria-hidden, so aria-current is the only way assistive
    // tech learns which scope is active.
    expect(wrapper.get('[data-testid="scope-item-a"]').attributes('aria-current')).toBe('true');
    expect(wrapper.get('[data-testid="scope-item-b"]').attributes('aria-current')).toBeUndefined();
    expect(wrapper.get('[data-testid="scope-item-c"]').attributes('aria-current')).toBeUndefined();
  });

  it('emits select and closes the dropdown when a row is clicked', async () => {
    wrapper = mount(ScopeSwitcher, { props: baseProps, attachTo: document.body });
    await openMenu(wrapper);

    await wrapper.get('[data-testid="scope-item-b"]').trigger('click');
    await nextTick();
    await flushPromises();

    expect(wrapper.emitted('select')?.[0]).toEqual(['b']);
    expect(dropdown(wrapper).exists()).toBe(false);
  });

  it('emits open-settings, does not select, and closes when the gear is clicked', async () => {
    wrapper = mount(ScopeSwitcher, { props: baseProps, attachTo: document.body });
    await openMenu(wrapper);

    await wrapper.get('[aria-label="Scope settings – Beta"]').trigger('click');
    await nextTick();
    await flushPromises();

    expect(wrapper.emitted('open-settings')?.[0]).toEqual(['b']);
    expect(wrapper.emitted('select')).toBeUndefined();
    expect(dropdown(wrapper).exists()).toBe(false);
  });

  it('reaches each settings action with the arrow keys and opens only the chosen one', async () => {
    wrapper = mount(ScopeSwitcher, { props: baseProps, attachTo: document.body });
    await openMenu(wrapper);
    const menu = dropdown(wrapper);
    const activeItem = () => document.getElementById(menu.attributes('aria-activedescendant')!);

    for (const label of ['Alpha', 'Beta']) {
      await menu.trigger('keydown', { key: 'ArrowDown' });
      expect(activeItem()?.textContent).toContain(label);
      await menu.trigger('keydown', { key: 'ArrowDown' });
      expect(activeItem()?.getAttribute('aria-label')).toBe(`Scope settings – ${label}`);
    }

    await menu.trigger('keydown', { key: 'Enter' });
    await flushPromises();
    expect(wrapper.emitted('open-settings')).toEqual([['b']]);
    expect(wrapper.emitted('select')).toBeUndefined();
    expect(dropdown(wrapper).exists()).toBe(false);
  });

  it('does not emit select for a disabled row', async () => {
    wrapper = mount(ScopeSwitcher, { props: baseProps, attachTo: document.body });
    await openMenu(wrapper);

    const disabledRow = wrapper.get('[data-testid="scope-item-c"]');
    // aria-disabled alone still lets a pointer click take focus from the menu.
    expect(disabledRow.element.matches(':disabled')).toBe(true);
    await disabledRow.trigger('click');
    await nextTick();
    await flushPromises();

    expect(wrapper.emitted('select')).toBeUndefined();
  });

  it('hides the divider + footer region unless canManage is true', async () => {
    wrapper = mount(ScopeSwitcher, {
      props: baseProps,
      slots: { footer: () => h('div', { 'data-testid': 'ftr' }, 'Manage') },
      attachTo: document.body,
    });
    await openMenu(wrapper);
    expect(wrapper.find('[data-testid="ftr"]').exists()).toBe(false);

    wrapper.unmount();

    wrapper = mount(ScopeSwitcher, {
      props: { ...baseProps, canManage: true },
      slots: { footer: () => h('div', { 'data-testid': 'ftr' }, 'Manage') },
      attachTo: document.body,
    });
    await openMenu(wrapper);
    expect(wrapper.find('[data-testid="ftr"]').exists()).toBe(true);
  });

  it('renders trigger, item-visual, and badge slot content', async () => {
    wrapper = mount(ScopeSwitcher, {
      props: baseProps,
      slots: {
        trigger: () => h('span', { 'data-testid': 'trigger-visual' }, 'TRIG'),
        'item-visual': (p: { item: ScopeSwitcherItem }) =>
          h('span', { class: 'ivis' }, p.item.id),
        'item-badge': (p: { item: ScopeSwitcherItem }) =>
          p.item.id === 'a' ? h('span', { 'data-testid': 'badge-a' }, 'PAID') : null,
      },
      attachTo: document.body,
    });

    expect(wrapper.get('[data-testid="scope-switcher-trigger"]').text()).toContain('TRIG');

    await openMenu(wrapper);
    expect(wrapper.findAll('.ivis').length).toBe(items.length);
    expect(wrapper.find('[data-testid="badge-a"]').exists()).toBe(true);
  });

  it('disables the trigger when locked', () => {
    wrapper = mount(ScopeSwitcher, {
      props: { ...baseProps, locked: true },
      attachTo: document.body,
    });
    const trigger = wrapper.get('[data-testid="scope-switcher-trigger"]');
    expect((trigger.element as HTMLButtonElement).disabled).toBe(true);
    expect(trigger.attributes('title')).toBe('Locked');
  });
});

// The dropdown starts at the trigger's left edge and is as wide as its
// labels. In a narrow window it would leave the screen, so the engine moves
// it to keep 8 px on each side while it is open. jsdom does no layout: the
// sizes the engine reads are set here.
describe('ScopeSwitcher dropdown position', () => {
  let wrapper: VueWrapper | undefined;
  let viewportWidth: number;
  let triggerLeft: number;
  const PANEL_WIDTH = 240;

  beforeEach(() => {
    vi.spyOn(document.documentElement, 'clientWidth', 'get').mockImplementation(
      () => viewportWidth
    );
    vi.spyOn(HTMLElement.prototype, 'offsetWidth', 'get').mockImplementation(() => PANEL_WIDTH);
    vi.spyOn(HTMLElement.prototype, 'getBoundingClientRect').mockImplementation(
      () => ({ left: triggerLeft }) as DOMRect
    );
  });

  afterEach(() => {
    wrapper?.unmount();
    wrapper = undefined;
    vi.restoreAllMocks();
  });

  function layout(width: number, left: number) {
    viewportWidth = width;
    triggerLeft = left;
  }

  // The position is set from the transition's hooks, which the default stub
  // for <transition> never calls.
  async function openAt(width: number, left: number) {
    layout(width, left);
    wrapper = mount(ScopeSwitcher, {
      props: baseProps,
      attachTo: document.body,
      global: { stubs: { transition: false } },
    });
    await openMenu(wrapper);
    return dropdown(wrapper).element as HTMLElement;
  }

  async function resizeTo(width: number, left: number) {
    layout(width, left);
    window.dispatchEvent(new Event('resize'));
    await new Promise((resolve) => requestAnimationFrame(resolve));
  }

  // Where the dropdown's edges are, from the offset the engine set.
  const edges = (panel: HTMLElement) => {
    const left = triggerLeft + parseFloat(panel.style.left);
    return { left, right: left + PANEL_WIDTH };
  };

  it('lines up with the trigger where there is room', async () => {
    const panel = await openAt(1100, 300);

    expect(panel.style.left).toBe('0px');
  });

  it('moves left when its right edge would leave the window', async () => {
    const panel = await openAt(320, 120);

    expect(edges(panel)).toEqual({ left: 72, right: 312 });
  });

  it('moves right when the trigger is against the left edge', async () => {
    const panel = await openAt(320, 2);

    expect(edges(panel).left).toBe(8);
  });

  it('is never wider than the window, whatever its usual width limits', async () => {
    const panel = await openAt(200, 20);

    expect(panel.style.minWidth).toBe('184px');
    expect(panel.style.maxWidth).toBe('min(20rem, 184px)');
  });

  it('follows the window from 320 px to 1100 px and back', async () => {
    const panel = await openAt(320, 120);

    await resizeTo(1100, 300);
    expect(panel.style.left).toBe('0px');

    await resizeTo(320, 120);
    expect(edges(panel)).toEqual({ left: 72, right: 312 });
  });

  it('stops following the window once it closes', async () => {
    const panel = await openAt(320, 120);

    await wrapper!.get('[data-testid="scope-switcher-trigger"]').trigger('click');
    await vi.waitFor(() => expect(dropdown(wrapper!).exists()).toBe(false));
    const { left } = panel.style;

    await resizeTo(1100, 300);
    expect(panel.style.left).toBe(left);
  });

  it('stops following the window when it is unmounted while open', async () => {
    const panel = await openAt(320, 120);
    const { left } = panel.style;

    wrapper!.unmount();
    wrapper = undefined;

    await resizeTo(1100, 300);
    expect(panel.style.left).toBe(left);
  });

  it('keeps following the window when it is reopened', async () => {
    await openAt(320, 120);
    const trigger = wrapper!.get('[data-testid="scope-switcher-trigger"]');
    await trigger.trigger('click');
    await openMenu(wrapper!);
    const panels = wrapper!.findAll('[data-testid="scope-switcher-dropdown"]');
    const panel = panels[panels.length - 1].element as HTMLElement;

    await resizeTo(1100, 300);
    expect(panel.style.left).toBe('0px');
  });
});
