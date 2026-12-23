// src/shared/composables/useMenuViewportFit.ts

import { watch, type Ref } from 'vue';

/** The space, in pixels, kept between an open menu and the window's sides. */
const VIEWPORT_INSET = 8;

export interface MenuViewportFitOptions {
  /** The side of the trigger the panel lines up with where there is room. */
  align: 'start' | 'end';
  /** The panel's usual minimum width in pixels. */
  minWidth?: number;
  /** The panel's usual maximum width, as a CSS length. */
  maxWidth?: string;
}

/**
 * The left edge, in viewport pixels, for a panel that would start at
 * `preferredLeft`: moved just enough to keep the inset on both sides. A panel
 * too wide for that keeps its left edge in view.
 */
export function clampPanelLeft(
  preferredLeft: number,
  panelWidth: number,
  viewportWidth: number
): number {
  const furthestLeft = viewportWidth - VIEWPORT_INSET - panelWidth;
  return Math.max(VIEWPORT_INSET, Math.min(preferredLeft, furthestLeft));
}

/**
 * Calls `onMove` once `anchor` is no longer at the horizontal position it was
 * measured at. A ResizeObserver does not report an element that moves without
 * changing size. An IntersectionObserver whose root is cropped to the
 * measured position does: the anchor then leaves that area.
 */
function watchForMove(
  anchor: HTMLElement,
  position: { left: number; right: number; viewportWidth: number },
  onMove: () => void
): () => void {
  if (typeof IntersectionObserver === 'undefined') return () => {};

  const fromLeft = Math.floor(position.left);
  // clientWidth is a whole number and can be up to half a pixel more than the
  // window has, at a browser zoom of 110% for example. Without a spare pixel
  // the anchor would start partly outside the area, and the observer would
  // not report that it moved.
  const fromRight = Math.floor(position.viewportWidth - position.right) - 1;
  const observer = new IntersectionObserver(onMove, {
    rootMargin: `100% ${-fromRight}px 100% ${-fromLeft}px`,
    threshold: 1,
  });
  observer.observe(anchor);
  return () => observer.disconnect();
}

/**
 * useMenuViewportFit - keep an open dropdown panel between the sides of the
 * window.
 *
 * The panel is absolutely positioned in its parent, which also contains the
 * trigger, and lines up with one side of it. In a narrow window that puts
 * part of the panel off screen. This sets the panel's `left` or `right` and
 * its width limits when it opens, and again when the window, the panel or the
 * trigger changes size or the trigger moves. Nothing runs in between.
 *
 * useMenuPlacement decides whether a menu opens above or below its trigger.
 *
 * @param panel - the open panel, or null while the menu is closed
 */
export function useMenuViewportFit(
  panel: Readonly<Ref<HTMLElement | null>>,
  { align, minWidth, maxWidth }: MenuViewportFitOptions
): void {
  watch(
    panel,
    (element, _previous, onCleanup) => {
      const anchor = element?.parentElement;
      if (!element || !anchor) return;

      const viewport = element.ownerDocument.documentElement;
      let measured = { left: NaN, right: NaN, viewportWidth: NaN };
      let stopWatchingForMove = () => {};

      const limitWidth = (viewportWidth: number) => {
        const available = Math.max(0, viewportWidth - 2 * VIEWPORT_INSET);
        if (minWidth !== undefined) element.style.minWidth = `${Math.min(minWidth, available)}px`;
        element.style.maxWidth = maxWidth ? `min(${maxWidth}, ${available}px)` : `${available}px`;
      };

      const update = () => {
        const viewportWidth = viewport.clientWidth;
        const resized = viewportWidth !== measured.viewportWidth;
        if (resized) limitWidth(viewportWidth);

        // offsetWidth is the width before an opening scale transition.
        const width = element.offsetWidth;
        const { left, right } = anchor.getBoundingClientRect();
        const preferredLeft = align === 'start' ? left : right - width;
        const panelLeft = clampPanelLeft(preferredLeft, width, viewportWidth);
        if (align === 'start') element.style.left = `${panelLeft - left}px`;
        else element.style.right = `${right - (panelLeft + width)}px`;

        if (!resized && left === measured.left && right === measured.right) return;
        measured = { left, right, viewportWidth };
        stopWatchingForMove();
        stopWatchingForMove = watchForMove(anchor, measured, update);
      };

      update();

      const sizes = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(update);
      [viewport, anchor, element].forEach((target) => sizes?.observe(target));
      window.addEventListener('resize', update);

      onCleanup(() => {
        stopWatchingForMove();
        sizes?.disconnect();
        window.removeEventListener('resize', update);
      });
    },
    { flush: 'post' }
  );
}
