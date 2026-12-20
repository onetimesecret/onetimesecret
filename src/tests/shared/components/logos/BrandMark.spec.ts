// src/tests/shared/components/logos/BrandMark.spec.ts
//
// BrandMark — the shared light/dark logo pair with fallback-slot behavior.
// Guards the contract consumed by MastHead and the disabled-homepage variants:
//   - light img always renders when logoUri is usable
//   - a configured pair swaps the images with hidden dark:block and dark:hidden
//   - a missing light URL uses the fallback in both themes
//   - after a light error the fallback covers both themes until the dark img
//     loads, then only light mode needs it
//   - the internal error flags reset when logoUri / logoDarkUri change
//   - a broken dark logo degrades to the light logo (drops `dark:hidden`)
//     instead of blanking the mark in dark mode

import { mount } from '@vue/test-utils';
import { describe, it, expect } from 'vitest';
import BrandMark from '@/shared/components/logos/BrandMark.vue';

const mountMark = (props: Record<string, unknown> = {}, slots: Record<string, string> = {}) =>
  mount(BrandMark, {
    props: {
      logoUri: '/imagine/cd123/logo.png',
      alt: 'Acme logo',
      ...props,
    },
    slots,
  });

const fallbackSlot = { fallback: '<div data-testid="fallback-mark" />' };
const darkPair = { logoDarkUri: '/imagine/cd123/logo-dark.png' };

function expectFallbackInBothThemes(wrapper: ReturnType<typeof mountMark>) {
  expect(wrapper.find('img').exists()).toBe(false);
  const fallback = wrapper.get('[data-testid="fallback-mark"]');
  expect(fallback.element.closest('[class~="dark:hidden"]')).toBeNull();
}

function expectPendingDarkWithFallback(wrapper: ReturnType<typeof mountMark>, src: string) {
  expect(wrapper.findAll('img')).toHaveLength(1);
  const dark = wrapper.get('img[data-testid="logo-dark"]');
  expect(dark.attributes('src')).toBe(src);
  expect(dark.classes()).toContain('hidden');
  expect.soft(dark.classes()).not.toContain('dark:block');
  const fallback = wrapper.get('[data-testid="fallback-mark"]');
  expect.soft(fallback.element.closest('[class~="dark:hidden"], .hidden')).toBeNull();
}

function expectDarkWithLightFallback(wrapper: ReturnType<typeof mountMark>, src: string) {
  const fallback = wrapper.get('[data-testid="fallback-mark"]');
  expect(wrapper.findAll('img')).toHaveLength(1);
  const dark = wrapper.get('img[data-testid="logo-dark"]');
  expect(dark.attributes('src')).toBe(src);
  expect(dark.attributes('alt')).toBe('Acme logo');
  expect(dark.classes()).toEqual(expect.arrayContaining(['hidden', 'dark:block']));
  expect(dark.element.closest('[class~="dark:hidden"]')).toBeNull();
  expect(fallback.element.parentElement?.closest('[class~="dark:hidden"]')).toBeTruthy();
}

describe('BrandMark', () => {
  describe('light img', () => {
    it('renders the light img with src and alt', () => {
      const wrapper = mountMark();

      const imgs = wrapper.findAll('img');
      expect(imgs).toHaveLength(1);
      expect(imgs[0].attributes('src')).toBe('/imagine/cd123/logo.png');
      expect(imgs[0].attributes('alt')).toBe('Acme logo');
    });

    it('does not apply dark:hidden to the light img when no dark variant is set', () => {
      const wrapper = mountMark();

      expect(wrapper.find('img').classes()).not.toContain('dark:hidden');
    });
  });

  describe('dark img', () => {
    it('does not render the dark img when logoDarkUri is null', () => {
      const wrapper = mountMark({ logoDarkUri: null });

      expect(wrapper.find('[data-testid="logo-dark"]').exists()).toBe(false);
    });

    it('renders the dark img with hidden dark:block classes when logoDarkUri is set', () => {
      const wrapper = mountMark({ logoDarkUri: '/imagine/cd123/logo-dark.png' });

      const dark = wrapper.find('[data-testid="logo-dark"]');
      expect(dark.exists()).toBe(true);
      expect(dark.attributes('src')).toBe('/imagine/cd123/logo-dark.png');
      expect(dark.classes()).toContain('hidden');
      expect(dark.classes()).toContain('dark:block');
    });

    it('hides the light img in dark mode (dark:hidden) when a dark variant exists', () => {
      const wrapper = mountMark({ logoDarkUri: '/imagine/cd123/logo-dark.png' });

      const light = wrapper.findAll('img')[0];
      expect(light.classes()).toContain('dark:hidden');
    });

    it('applies the same alt to both imgs', () => {
      const wrapper = mountMark({ logoDarkUri: '/imagine/cd123/logo-dark.png' });

      const imgs = wrapper.findAll('img');
      expect(imgs).toHaveLength(2);
      expect(imgs[0].attributes('alt')).toBe('Acme logo');
      expect(imgs[1].attributes('alt')).toBe('Acme logo');
    });

    it('applies imgClass to both imgs so the pair matches', () => {
      const wrapper = mountMark({
        logoDarkUri: '/imagine/cd123/logo-dark.png',
        imgClass: 'h-12 w-auto',
      });

      for (const img of wrapper.findAll('img')) {
        expect(img.classes()).toContain('h-12');
        expect(img.classes()).toContain('w-auto');
      }
    });
  });

  // Operator sets BRAND_LOGO_URL + BRAND_LOGO_DARK_URL and the dark asset 404s
  // (wrong path, CDN misconfiguration). The mark must not go blank in dark
  // mode: drop the dark img and un-hide the working light one.
  describe('broken dark img', () => {
    it('removes the dark img after it fires @error', async () => {
      const wrapper = mountMark(darkPair, fallbackSlot);

      await wrapper.find('[data-testid="logo-dark"]').trigger('error');

      expect(wrapper.find('[data-testid="logo-dark"]').exists()).toBe(false);
    });

    it('drops dark:hidden from the light img so it shows in dark mode', async () => {
      const wrapper = mountMark(darkPair, fallbackSlot);
      expect(wrapper.findAll('img')[0].classes()).toContain('dark:hidden');

      await wrapper.find('[data-testid="logo-dark"]').trigger('error');

      const imgs = wrapper.findAll('img');
      expect(imgs).toHaveLength(1);
      expect(imgs[0].attributes('src')).toBe('/imagine/cd123/logo.png');
      expect(imgs[0].classes()).not.toContain('dark:hidden');
    });

    it('does not render the fallback slot while the light img still works', async () => {
      const wrapper = mountMark(darkPair, fallbackSlot);

      await wrapper.find('[data-testid="logo-dark"]').trigger('error');

      expect(wrapper.find('[data-testid="fallback-mark"]').exists()).toBe(false);
    });

    it('uses the fallback in both themes when the dark img fails first and then the light img', async () => {
      const wrapper = mountMark(darkPair, fallbackSlot);

      await wrapper.find('[data-testid="logo-dark"]').trigger('error');
      await wrapper.find('img').trigger('error');

      expectFallbackInBothThemes(wrapper);
    });

    it('resets the dark error state when logoDarkUri changes', async () => {
      const wrapper = mountMark(darkPair, fallbackSlot);

      await wrapper.find('[data-testid="logo-dark"]').trigger('error');
      expect(wrapper.find('[data-testid="logo-dark"]').exists()).toBe(false);

      await wrapper.setProps({ logoDarkUri: '/imagine/cd123/logo-dark-v2.png' });

      const dark = wrapper.find('[data-testid="logo-dark"]');
      expect(dark.exists()).toBe(true);
      expect(dark.attributes('src')).toBe('/imagine/cd123/logo-dark-v2.png');
      expect(wrapper.findAll('img')[0].classes()).toContain('dark:hidden');
    });

    it('keeps the dark swap intact when neither img errors', () => {
      const wrapper = mountMark(darkPair, fallbackSlot);

      const imgs = wrapper.findAll('img');
      expect(imgs).toHaveLength(2);
      expect(imgs[0].classes()).toContain('dark:hidden');
      expect(imgs[1].classes()).toContain('hidden');
      expect(imgs[1].classes()).toContain('dark:block');
      expect(wrapper.find('[data-testid="fallback-mark"]').exists()).toBe(false);
    });
  });

  describe('paired logos after a light img error', () => {
    it('keeps the fallback in both themes until the pending dark img loads', async () => {
      const wrapper = mountMark(darkPair, fallbackSlot);
      const dark = wrapper.get('[data-testid="logo-dark"]');

      await wrapper.get('img[src="/imagine/cd123/logo.png"]').trigger('error');
      expect(wrapper.get('[data-testid="logo-dark"]').element).toBe(dark.element);
      expectPendingDarkWithFallback(wrapper, darkPair.logoDarkUri);

      await dark.trigger('load');
      expectDarkWithLightFallback(wrapper, darkPair.logoDarkUri);
    });

    it('keeps an already loaded dark img in place when the light img fails', async () => {
      const wrapper = mountMark(darkPair, fallbackSlot);
      const dark = wrapper.get('[data-testid="logo-dark"]');
      await dark.trigger('load');
      await wrapper.get('img[src="/imagine/cd123/logo.png"]').trigger('error');

      expect(wrapper.get('[data-testid="logo-dark"]').element).toBe(dark.element);
      expectDarkWithLightFallback(wrapper, darkPair.logoDarkUri);
    });

    it('uses the fallback in both themes if the dark img subsequently fails', async () => {
      const wrapper = mountMark(darkPair, fallbackSlot);

      await wrapper.get('img[src="/imagine/cd123/logo.png"]').trigger('error');
      await wrapper.get('[data-testid="logo-dark"]').trigger('error');

      expectFallbackInBothThemes(wrapper);
    });

    it('restores the pair when the light URL is replaced', async () => {
      const wrapper = mountMark(darkPair, fallbackSlot);
      await wrapper.get('img[src="/imagine/cd123/logo.png"]').trigger('error');
      await wrapper.setProps({ logoUri: '/imagine/cd123/logo-v2.png' });

      expect(wrapper.get('img[src="/imagine/cd123/logo-v2.png"]').classes()).toContain('dark:hidden');
      expect(wrapper.get('[data-testid="logo-dark"]').attributes('src')).toBe(darkPair.logoDarkUri);
      expect(wrapper.find('[data-testid="fallback-mark"]').exists()).toBe(false);
    });

    it('retries a replaced dark URL while the light img is still broken', async () => {
      const wrapper = mountMark(darkPair, fallbackSlot);
      await wrapper.get('[data-testid="logo-dark"]').trigger('error');
      await wrapper.get('img').trigger('error');
      expectFallbackInBothThemes(wrapper);

      const replacement = '/imagine/cd123/logo-dark-v2.png';
      await wrapper.setProps({ logoDarkUri: replacement });
      expectPendingDarkWithFallback(wrapper, replacement);
      await wrapper.get('[data-testid="logo-dark"]').trigger('load');
      expectDarkWithLightFallback(wrapper, replacement);
    });

    it('waits for a replacement dark URL even when the previous dark img loaded', async () => {
      const wrapper = mountMark(darkPair, fallbackSlot);
      await wrapper.get('[data-testid="logo-dark"]').trigger('load');
      await wrapper.get('img[src="/imagine/cd123/logo.png"]').trigger('error');
      expectDarkWithLightFallback(wrapper, darkPair.logoDarkUri);

      const replacement = '/imagine/cd123/logo-dark-v2.png';
      await wrapper.setProps({ logoDarkUri: replacement });
      expectPendingDarkWithFallback(wrapper, replacement);
      await wrapper.get('[data-testid="logo-dark"]').trigger('load');
      expectDarkWithLightFallback(wrapper, replacement);
    });

    it.each(['load', 'error'])('ignores a late %s from a detached dark img', async event => {
      const wrapper = mountMark(darkPair, fallbackSlot);
      await wrapper.get('img[src="/imagine/cd123/logo.png"]').trigger('error');
      const previous = wrapper.get('[data-testid="logo-dark"]');
      expectPendingDarkWithFallback(wrapper, darkPair.logoDarkUri);

      await wrapper.setProps({ logoDarkUri: null });
      expectFallbackInBothThemes(wrapper);
      expect(previous.element.parentNode).toBeNull();

      const replacement = '/imagine/cd123/logo-dark-v2.png';
      await wrapper.setProps({ logoDarkUri: replacement });
      const current = wrapper.get('[data-testid="logo-dark"]');
      expect(current.element).not.toBe(previous.element);
      expectPendingDarkWithFallback(wrapper, replacement);

      await previous.trigger(event);
      expectPendingDarkWithFallback(wrapper, replacement);
      expect(wrapper.get('[data-testid="logo-dark"]').element).toBe(current.element);

      await current.trigger('load');
      expectDarkWithLightFallback(wrapper, replacement);
    });

    it('waits for a new dark load after the light URL is removed and restored', async () => {
      const wrapper = mountMark(darkPair, fallbackSlot);
      await wrapper.get('[data-testid="logo-dark"]').trigger('load');
      await wrapper.setProps({ logoUri: null });
      expectFallbackInBothThemes(wrapper);

      await wrapper.setProps({ logoUri: '/imagine/cd123/logo-v2.png' });
      await wrapper.get('img[src="/imagine/cd123/logo-v2.png"]').trigger('error');
      expectPendingDarkWithFallback(wrapper, darkPair.logoDarkUri);
      await wrapper.get('[data-testid="logo-dark"]').trigger('load');
      expectDarkWithLightFallback(wrapper, darkPair.logoDarkUri);
    });
  });

  describe('fallback slot', () => {
    it.each([null, ''])('ignores an unpaired dark URL when logoUri is %j', logoUri => {
      const wrapper = mountMark({ ...darkPair, logoUri }, fallbackSlot);
      expectFallbackInBothThemes(wrapper);
    });

    it('renders the fallback slot when logoUri is null', () => {
      const wrapper = mountMark({ logoUri: null }, fallbackSlot);

      expect(wrapper.find('[data-testid="fallback-mark"]').exists()).toBe(true);
      expect(wrapper.find('img').exists()).toBe(false);
    });

    it('renders the fallback slot when logoUri is an empty string', () => {
      const wrapper = mountMark({ logoUri: '' }, fallbackSlot);

      expect(wrapper.find('[data-testid="fallback-mark"]').exists()).toBe(true);
      expect(wrapper.find('img').exists()).toBe(false);
    });

    it('does not render the fallback slot alongside a usable light logo', () => {
      const wrapper = mountMark({}, fallbackSlot);

      expect(wrapper.find('img').exists()).toBe(true);
      expect(wrapper.find('[data-testid="fallback-mark"]').exists()).toBe(false);
    });

    it('renders the fallback slot after the img fires @error', async () => {
      const wrapper = mountMark({}, fallbackSlot);

      await wrapper.find('img').trigger('error');

      expect(wrapper.find('img').exists()).toBe(false);
      expect(wrapper.find('[data-testid="fallback-mark"]').exists()).toBe(true);
    });

    it('resets the error state when logoUri changes, giving the new URL a chance', async () => {
      const wrapper = mountMark({}, fallbackSlot);

      await wrapper.find('img').trigger('error');
      expect(wrapper.find('[data-testid="fallback-mark"]').exists()).toBe(true);

      await wrapper.setProps({ logoUri: '/imagine/cd123/logo-v2.png' });

      const img = wrapper.find('img');
      expect(img.exists()).toBe(true);
      expect(img.attributes('src')).toBe('/imagine/cd123/logo-v2.png');
      expect(wrapper.find('[data-testid="fallback-mark"]').exists()).toBe(false);
    });
  });
});
