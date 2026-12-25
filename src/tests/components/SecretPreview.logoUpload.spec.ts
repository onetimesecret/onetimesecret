// src/tests/components/SecretPreview.logoUpload.spec.ts
//
// The logo upload copy against the formats the upload accepts, in every
// language. This spec reads generated/locales/*.json, so it needs
// `pnpm run locales:sync` first.

import { readdirSync, readFileSync } from 'node:fs';
import { mount } from '@vue/test-utils';
import { createI18n, type Composer } from 'vue-i18n';
import { describe, expect, it, vi } from 'vitest';
import SecretPreview from '@/apps/workspace/components/dashboard/SecretPreview.vue';
import ImageUploadModal from '@/shared/components/modals/ImageUploadModal.vue';
import type { BrandSettings } from '@/schemas/shapes/v3/custom-domain';

const LOCALES_DIR = 'generated/locales';
const readMessages = (locale: string) =>
  JSON.parse(readFileSync(`${LOCALES_DIR}/${locale}.json`, 'utf8'));

const en = readMessages('en');
const locales = readdirSync(LOCALES_DIR)
  .filter((file) => file.endsWith('.json'))
  .map((file) => file.replace(/\.json$/, ''));

const mountPreview = (locale: string) => {
  const i18n = createI18n({
    legacy: false,
    locale,
    fallbackLocale: 'en',
    messages: { en, [locale]: readMessages(locale) },
  });
  return mount(SecretPreview, {
    props: {
      domainBranding: {} as BrandSettings,
      logoImage: null,
      onLogoUpload: vi.fn(),
      onLogoRemove: vi.fn(),
      secretIdentifier: 'sample',
      previewI18n: i18n.global as unknown as Composer,
    },
    global: { plugins: [i18n], stubs: { OIcon: true, BaseSecretDisplay: true } },
  });
};

/** What a screen reader gets for the logo button: its name and its description. */
const openerText = (wrapper: ReturnType<typeof mountPreview>) => {
  const opener = wrapper.get('button[aria-label]');
  const describedBy = opener.attributes('aria-describedby');
  return {
    name: opener.attributes('aria-label'),
    description: describedBy ? wrapper.get(`[id="${describedBy}"]`).text() : '',
  };
};

describe('Logo upload instructions', () => {
  it('reads every language', () => {
    expect(locales).toContain('en');
    expect(locales).toContain('de');
    expect(locales.length).toBeGreaterThan(20);
  });

  it.each(locales)('only suggests supported formats on the opener (%s)', (locale) => {
    const wrapper = mountPreview(locale);
    try {
      const modal = wrapper.getComponent(ImageUploadModal);
      const accept = modal.props('accept')?.split(',');
      expect(accept).toContain('image/png');
      expect(accept).toContain('image/jpeg');
      expect(accept).not.toContain('image/svg+xml');
      expect(modal.props('maxSizeBytes')).toBe(1024 * 1024);

      const { name, description } = openerText(wrapper);
      const text = `${name} ${description}`;
      expect(text).not.toMatch(/SVG/i);
      expect(text).toMatch(/PNG/i);
      expect(text).toMatch(/JPE?G/i);
      expect(modal.props('hint')).not.toMatch(/SVG/i);
    } finally {
      wrapper.unmount();
    }
  });

  it('names and describes the opener with the strings of the dialog it opens', () => {
    const wrapper = mountPreview('en');
    try {
      const modal = wrapper.getComponent(ImageUploadModal);
      expect(openerText(wrapper)).toEqual({
        name: modal.props('title'),
        description: modal.props('hint'),
      });
      expect(modal.props('title')).toBe(en.web.branding.logo_modal_title);
      expect(modal.props('hint')).toBe(en.web.branding.logo_modal_hint);
    } finally {
      wrapper.unmount();
    }
  });
});
