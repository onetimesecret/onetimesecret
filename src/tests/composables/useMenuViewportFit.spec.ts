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

/**
 * Reports a target the way a browser does: when it starts, and then only when
 * the target crosses the threshold, here the whole of it being inside the root.
 */
class FakeIntersectionObserver {
  static active: FakeIntersectionObserver[] = [];
  static created = 0;
  /** The width of the window, which clientWidth rounds to a whole number. */
  static windowWidth = 0;
  target: Element | null = null;
  private wasInside: boolean | null = null;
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
  private get isInside() {
    const [, right, , left] = this.options.rootMargin!.split(' ').map(parseFloat);
    const target = this.target!.getBoundingClientRect();
    return target.left >= -left && target.right <= FakeIntersectionObserver.windowWidth + right;
  }
  static nextFrame() {
    [...this.active].forEach((observer) => {
      const { isInside } = observer;
      if (isInside === observer.wasInside) return;
      observer.wasInside = isInside;
      observer.callback([{ boundingClientRect: observer.target!.getBoundingClientRect() }]);
    });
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

    setViewportWidth(1100);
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

  /** `actual` is the width before clientWidth rounds it. */
  function setViewportWidth(width: number, actual = width) {
    viewportWidth = width;
    FakeIntersectionObserver.windowWidth = actual;
  }

  async function open(options: Parameters<typeof useMenuViewportFit>[1]) {
    const target = shallowRef<HTMLElement | null>(null);
    scope.run(() => useMenuViewportFit(target, options));
    target.value = panel;
    await nextTick();
    return target;
  }

  it('sets the offset from the left edge of the trigger', async () => {
    setViewportWidth(320);
    anchorRect = { left: 120, right: 220 };
    await open({ align: 'start' });

    // 320 - 8 - 224 = 88
    expect(panel.style.left).toBe('-32px');
    expect(panel.style.right).toBe('');
  });

  it('sets the offset from the right edge of the trigger', async () => {
    setViewportWidth(320);
    anchorRect = { left: 140, right: 180 };
    await open({ align: 'end' });

    // The panel spans 8 to 232.
    expect(panel.style.right).toBe('-52px');
    expect(panel.style.left).toBe('');
  });

  it('limits the width to the window', async () => {
    setViewportWidth(320);
    await open({ align: 'end' });

    expect(panel.style.maxWidth).toBe('304px');
    expect(panel.style.minWidth).toBe('');
  });

  it('applies the width limits of the menu within the window', async () => {
    setViewportWidth(200);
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

    setViewportWidth(320);
    anchorRect = { left: 140, right: 180 };
    FakeResizeObserver.resize(target());

    expect(panel.style.right).toBe('-52px');
  });

  // A logo that loads, or a control that appears next to the trigger, moves
  // it without changing its size, so no ResizeObserver on it reports that.
  it('follows a trigger that moves without changing size', async () => {
    setViewportWidth(320);
    anchorRect = { left: 200, right: 300 };
    await open({ align: 'end' });
    FakeIntersectionObserver.nextFrame();
    expect(panel.style.right).toBe('0px');

    anchorRect = { left: 80, right: 180 };
    FakeIntersectionObserver.nextFrame();
    expect(panel.style.right).toBe('-52px');

    // It watches the new position from then on.
    FakeIntersectionObserver.nextFrame();
    anchorRect = { left: 200, right: 300 };
    FakeIntersectionObserver.nextFrame();
    expect(panel.style.right).toBe('0px');
  });

  // At a browser zoom of 110% a window can be 351.8 px wide with a
  // clientWidth of 352.
  it('follows a trigger that moves in a window narrower than its rounded width', async () => {
    setViewportWidth(352, 351.8);
    anchorRect = { left: 41, right: 81 };
    await open({ align: 'end' });
    FakeIntersectionObserver.nextFrame();
    expect(panel.style.right).toBe('-151px');

    anchorRect = { left: 260, right: 300 };
    FakeIntersectionObserver.nextFrame();
    expect(panel.style.right).toBe('0px');
  });

  it('watches the area the trigger is in, whatever its height', async () => {
    await open({ align: 'end' });

    const [observer] = FakeIntersectionObserver.active;
    expect(observer.target).toBe(anchor);
    expect(observer.options.threshold).toBe(1);
    // 600 px to the left of the trigger, 1100 - 700 to its right, less one.
    expect(observer.options.rootMargin).toMatch(/ -399px .* -600px$/);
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
    FakeIntersectionObserver.nextFrame();
    FakeResizeObserver.resize(anchor);
    expect(FakeIntersectionObserver.created).toBe(created);
  });

  it('stops when the panel closes', async () => {
    const target = await open({ align: 'end' });

    target.value = null;
    await nextTick();

    expect(FakeResizeObserver.active).toHaveLength(0);
    expect(FakeIntersectionObserver.active).toHaveLength(0);
    setViewportWidth(320);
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

    setViewportWidth(320);
    anchorRect = { left: 140, right: 180 };
    window.dispatchEvent(new Event('resize'));

    expect(panel.style.right).toBe('-52px');
  });
});
