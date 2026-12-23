// src/tests/composables/useMenuViewportFit.spec.ts
//
// jsdom does no layout and has neither ResizeObserver nor
// IntersectionObserver, so the sizes the composable reads are set here and
// the observers are fakes that a test fires itself. The specs of the two
// menus that use it (LanguageToggle, ScopeSwitcher) cover each menu's own
// edge, and e2e/i18n/footer-language-menu.spec.ts checks real layout.

import { clampPanelLeft, useMenuViewportFit } from '@/shared/composables/useMenuViewportFit';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { effectScope, nextTick, shallowRef, type EffectScope } from 'vue';

describe('clampPanelLeft', () => {
  it.each([
    ['keeps the preferred edge where the panel fits', 300, 240, 1100, 300],
    ['moves left to keep the inset on the right', 120, 240, 320, 72],
    ['moves right to keep the inset on the left', -44, 224, 320, 8],
    ['fits a panel exactly as wide as the space between the insets', 50, 304, 320, 8],
    ['keeps the left edge of a panel that is too wide', 50, 400, 320, 8],
  ])('%s', (_name, preferred, panel, viewport, expected) => {
    expect(clampPanelLeft(preferred, panel, viewport)).toBe(expected);
  });
});

class FakeResizeObserver {
  static active: FakeResizeObserver[] = [];
  targets: Element[] = [];
  constructor(private callback: () => void) {
    FakeResizeObserver.active.push(this);
  }
  observe(target: Element) {
    this.targets.push(target);
  }
  unobserve() {}
  disconnect() {
    FakeResizeObserver.active = FakeResizeObserver.active.filter((observer) => observer !== this);
  }
  static resize(target: Element) {
    [...this.active].forEach((observer) => {
      if (observer.targets.includes(target)) observer.callback();
    });
  }
}

class FakeIntersectionObserver {
  static active: FakeIntersectionObserver[] = [];
  static created = 0;
  target: Element | null = null;
  constructor(
    private callback: (entries: Partial<IntersectionObserverEntry>[]) => void,
    public options: IntersectionObserverInit
  ) {
    FakeIntersectionObserver.active.push(this);
    FakeIntersectionObserver.created += 1;
  }
  observe(target: Element) {
    this.target = target;
  }
  disconnect() {
    FakeIntersectionObserver.active = FakeIntersectionObserver.active.filter(
      (observer) => observer !== this
    );
  }
  static report() {
    [...this.active].forEach((observer) =>
      observer.callback([{ boundingClientRect: observer.target!.getBoundingClientRect() }])
    );
  }
}

describe('useMenuViewportFit', () => {
  let scope: EffectScope;
  let anchor: HTMLElement;
  let panel: HTMLElement;
  let viewportWidth: number;
  let anchorRect: { left: number; right: number };
  let panelWidth: number;

  beforeEach(() => {
    FakeResizeObserver.active = [];
    FakeIntersectionObserver.active = [];
    FakeIntersectionObserver.created = 0;
    vi.stubGlobal('ResizeObserver', FakeResizeObserver);
    vi.stubGlobal('IntersectionObserver', FakeIntersectionObserver);

    anchor = document.createElement('div');
    panel = document.createElement('div');
    anchor.appendChild(panel);
    document.body.appendChild(anchor);

    viewportWidth = 1100;
    anchorRect = { left: 600, right: 700 };
    panelWidth = 224;
    vi.spyOn(document.documentElement, 'clientWidth', 'get').mockImplementation(
      () => viewportWidth
    );
    vi.spyOn(panel, 'offsetWidth', 'get').mockImplementation(() => panelWidth);
    vi.spyOn(anchor, 'getBoundingClientRect').mockImplementation(() => anchorRect as DOMRect);

    scope = effectScope();
  });

  afterEach(() => {
    scope.stop();
    anchor.remove();
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  async function open(options: Parameters<typeof useMenuViewportFit>[1]) {
    const target = shallowRef<HTMLElement | null>(null);
    scope.run(() => useMenuViewportFit(target, options));
    target.value = panel;
    await nextTick();
    return target;
  }

  it('sets the offset from the left edge of the trigger', async () => {
    viewportWidth = 320;
    anchorRect = { left: 120, right: 220 };
    await open({ align: 'start' });

    // 320 - 8 - 224 = 88
    expect(panel.style.left).toBe('-32px');
    expect(panel.style.right).toBe('');
  });

  it('sets the offset from the right edge of the trigger', async () => {
    viewportWidth = 320;
    anchorRect = { left: 140, right: 180 };
    await open({ align: 'end' });

    // The panel spans 8 to 232.
    expect(panel.style.right).toBe('-52px');
    expect(panel.style.left).toBe('');
  });

  it('limits the width to the window', async () => {
    viewportWidth = 320;
    await open({ align: 'end' });

    expect(panel.style.maxWidth).toBe('304px');
    expect(panel.style.minWidth).toBe('');
  });

  it('applies the width limits of the menu within the window', async () => {
    viewportWidth = 200;
    await open({ align: 'start', minWidth: 220, maxWidth: '20rem' });

    expect(panel.style.minWidth).toBe('184px');
    expect(panel.style.maxWidth).toBe('min(20rem, 184px)');
  });

  it.each([
    ['the window', () => document.documentElement],
    ['the panel', () => panel],
    ['the trigger', () => anchor],
  ])('follows a change in the size of %s', async (_name, target) => {
    await open({ align: 'end' });
    expect(panel.style.right).toBe('0px');

    viewportWidth = 320;
    anchorRect = { left: 140, right: 180 };
    FakeResizeObserver.resize(target());

    expect(panel.style.right).toBe('-52px');
  });

  // A logo that loads, or a control that appears next to the trigger, moves
  // it without changing its size, so no ResizeObserver on it reports that.
  it('follows a trigger that moves without changing size', async () => {
    viewportWidth = 320;
    anchorRect = { left: 200, right: 300 };
    await open({ align: 'end' });
    expect(panel.style.right).toBe('0px');

    anchorRect = { left: 80, right: 180 };
    FakeIntersectionObserver.report();
    expect(panel.style.right).toBe('-52px');

    // It watches the new position from then on.
    anchorRect = { left: 200, right: 300 };
    FakeIntersectionObserver.report();
    expect(panel.style.right).toBe('0px');
  });

  it('watches the area the trigger is in, whatever its height', async () => {
    await open({ align: 'end' });

    const [observer] = FakeIntersectionObserver.active;
    expect(observer.target).toBe(anchor);
    expect(observer.options.threshold).toBe(1);
    // 600 px to the left of the trigger, 1100 - 700 to its right.
    expect(observer.options.rootMargin).toMatch(/ -400px .* -600px$/);
  });

  it('does no work while nothing changes', async () => {
    const frame = vi.spyOn(window, 'requestAnimationFrame');
    await open({ align: 'end' });
    const created = FakeIntersectionObserver.created;
    const measured = vi.mocked(anchor.getBoundingClientRect).mock.calls.length;

    await new Promise((resolve) => setTimeout(resolve, 50));
    expect(frame).not.toHaveBeenCalled();
    expect(anchor.getBoundingClientRect).toHaveBeenCalledTimes(measured);

    // Both observers report once when they start, with nothing changed.
    FakeIntersectionObserver.report();
    FakeResizeObserver.resize(anchor);
    expect(FakeIntersectionObserver.created).toBe(created);
  });

  it('stops when the panel closes', async () => {
    const target = await open({ align: 'end' });

    target.value = null;
    await nextTick();

    expect(FakeResizeObserver.active).toHaveLength(0);
    expect(FakeIntersectionObserver.active).toHaveLength(0);
    viewportWidth = 320;
    anchorRect = { left: 140, right: 180 };
    window.dispatchEvent(new Event('resize'));
    expect(panel.style.right).toBe('0px');
  });

  it('stops when the component is unmounted while the panel is open', async () => {
    await open({ align: 'end' });

    scope.stop();

    expect(FakeResizeObserver.active).toHaveLength(0);
    expect(FakeIntersectionObserver.active).toHaveLength(0);
  });

  it('follows the window in a browser without the observers', async () => {
    vi.stubGlobal('ResizeObserver', undefined);
    vi.stubGlobal('IntersectionObserver', undefined);
    await open({ align: 'end' });

    viewportWidth = 320;
    anchorRect = { left: 140, right: 180 };
    window.dispatchEvent(new Event('resize'));

    expect(panel.style.right).toBe('-52px');
  });
});
