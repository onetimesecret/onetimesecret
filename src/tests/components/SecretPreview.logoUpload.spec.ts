// src/tests/components/SecretPreview.logoUpload.spec.ts
//
// The logo upload copy against the formats the upload accepts. This spec reads
// generated/locales/en.json, so it needs `pnpm run locales:sync` first.

import { readFileSync } from 'node:fs';
import { mount } from '@vue/test-utils';
import { createI18n, type Composer } from 'vue-i18n';
import { describe, expect, it, vi } from 'vitest';
import SecretPreview from '@/apps/workspace/components/dashboard/SecretPreview.vue';
import ImageUploadModal from '@/shared/components/modals/ImageUploadModal.vue';
import type { BrandSettings } from '@/schemas/shapes/v3/custom-domain';

describe('Logo upload instructions', () => {
  it('only suggests supported formats on the English opener', () => {
    const en = JSON.parse(readFileSync('generated/locales/en.json', 'utf8'));
    const i18n = createI18n({ legacy: false, locale: 'en', messages: { en } });
    const wrapper = mount(SecretPreview, {
      props: {
        domainBranding: {} as BrandSettings,
        logoImage: null,
        onLogoUpload: vi.fn(),
        onLogoRemove: vi.fn(),
        secretIdentifier: 'sample',
        previewI18n: i18n.global as Composer,
      },
      global: { plugins: [i18n], stubs: { OIcon: true, BaseSecretDisplay: true } },
    });
    try {
      const label = wrapper.get('button[aria-label]').attributes('aria-label');
      const modal = wrapper.getComponent(ImageUploadModal);
      const accept = modal.props('accept')?.split(',');
      expect(label).toBe(en.web.branding.click_to_upload_a_logo_with_recommendation);
      expect(accept).toContain('image/png');
      expect(accept).toContain('image/jpeg');
      expect(accept).not.toContain('image/svg+xml');
      expect(modal.props('maxSizeBytes')).toBe(1024 * 1024);
      expect(modal.props('hint')).not.toMatch(/SVG/i);
      expect(label).toMatch(/PNG/i);
      expect(label).toMatch(/JPE?G/i);
      expect(label).not.toMatch(/SVG/i);
    } finally {
      wrapper.unmount();
    }
  });
});
