// src/shared/stores/brandStore.ts

import { responseSchemas } from '@/schemas/api/v3/responses';
import type { BrandSettings, ImageProps } from '@/schemas/shapes/v3/custom-domain';
import { useApi } from '@/shared/composables/useApi';
import { NEUTRAL_BRAND_DEFAULTS } from '@/shared/constants/brand';
import { gracefulParse } from '@/utils/schemaValidation';
import { isAxiosError } from 'axios';
import { defineStore } from 'pinia';
import { ref } from 'vue';

// allow_public_homepage / allow_public_api were retired from BrandSettings
// in #3026. Read the canonical values from the HomepageConfig / ApiConfig
// endpoints (the identity store exposes allowPublicHomepage already).
const defaultBranding: BrandSettings = {
  ...NEUTRAL_BRAND_DEFAULTS,
  instructions_pre_reveal: '',
  instructions_post_reveal: '',
  instructions_reveal: '',
  passphrase_required: false,
  notify_enabled: false,
};

/* eslint max-lines-per-function: off */
export const useBrandStore = defineStore('brand', () => {
  const $api = useApi();
  const settings = ref<Record<string, BrandSettings>>({});
  const logos = ref<Record<string, ImageProps>>({});
  const _initialized = ref(false);

  // The editor can unmount and reopen before its save finishes.
  const pendingUpdates = new Map<string, Promise<unknown>>();

  function init() {
    if (_initialized.value) return;
    _initialized.value = true;
  }

  async function readSettings(domainId: string) {
    const response = await $api.get(`/api/domains/${domainId}/brand`);
    const result = gracefulParse(responseSchemas.brandSettings, response.data, 'BrandSettingsResponse');
    return result.ok ? result.data.record : null;
  }

  async function fetchSettings(domainId: string): Promise<BrandSettings> {
    const pending = pendingUpdates.get(domainId);
    if (pending) {
      try {
        await pending;
      } catch {
        // The submitting editor handles the error. Reload the last saved values.
      }
    }

    const record = (await readSettings(domainId)) ?? { ...defaultBranding };
    settings.value[domainId] = record;
    return record;
  }

  async function updateSettings(
    domainId: string,
    updates: Partial<BrandSettings>,
    original?: BrandSettings
  ) {
    const brand = { ...updates };

    // Queue per domain so an older write cannot finish after a newer one.
    // A rejected save still reports to its caller and releases the next edit.
    const previous = pendingUpdates.get(domainId);
    const send = async () => {
      if (original) {
        // Read inside the queue, after earlier saves. Never compare against fallback defaults.
        const current = await readSettings(domainId).catch((error: unknown) => {
          if (isAxiosError(error) && [403, 404].includes(error.response?.status ?? 0)) throw error;
          return null;
        });
        if (!current) return 'unavailable' as const;
        const colorChanged = 'primary_color' in brand && brand.primary_color !== original.primary_color;
        // Use this editor's snapshot, never the shared domain cache.
        for (const key of Object.keys(brand) as (keyof BrandSettings)[]) {
          // Contrast is derived from the color. A racing write must never split the pair.
          if (key === 'button_text_light' && colorChanged) continue;
          if (brand[key] === original[key]) {
            delete brand[key];
          } else if (current[key] !== original[key] && current[key] !== brand[key]) {
            return 'conflict' as const;
          }
        }
      }
      if ('primary_color' in brand) brand.primary_color = brand.primary_color?.toLowerCase();
      return $api.put(`/api/domains/${domainId}/brand`, { brand });
    };
    const request = previous ? previous.then(send, send) : send();
    pendingUpdates.set(domainId, request);
    const response = await request.finally(() => {
      if (pendingUpdates.get(domainId) === request) pendingUpdates.delete(domainId);
    });
    if (typeof response === 'string') return response;
    const result = gracefulParse(responseSchemas.brandSettings, response.data, 'BrandSettingsResponse');
    if (!result.ok) {
      throw new Error('Unable to update brand settings. Please try again.');
    }
    // Merge the response with existing settings instead of overwriting
    settings.value[domainId] = {
      ...settings.value[domainId],
      ...result.data.record,
    };

    return settings.value[domainId];
  }

  async function fetchLogo(domainId: string) {
    const response = await $api.get(`/api/domains/${domainId}/logo`);
    const result = gracefulParse(responseSchemas.imageProps, response.data, 'ImagePropsResponse');
    if (!result.ok) {
      delete logos.value[domainId];
      return null;
    }
    logos.value[domainId] = result.data.record;
    return result.data.record;
  }

  async function uploadLogo(domainId: string, file: File) {
    const formData = new FormData();
    formData.append('image', file);
    // Don't set Content-Type manually - Axios sets it with the correct boundary
    const response = await $api.post(`/api/domains/${domainId}/logo`, formData);
    const result = gracefulParse(responseSchemas.imageProps, response.data, 'ImagePropsResponse');
    if (!result.ok) {
      throw new Error('Unable to upload logo. Please try again.');
    }
    logos.value[domainId] = result.data.record;
    return result.data.record;
  }

  async function removeLogo(domainId: string) {
    await $api.delete(`/api/domains/${domainId}/logo`);
    delete logos.value[domainId];
  }

  function getSettings(domainId: string): BrandSettings {
    return {
      ...defaultBranding,
      ...settings.value[domainId],
    };
  }

  function getLogo(domainId: string): ImageProps | null {
    return logos.value[domainId] || null;
  }

  function compareSettings(domainId: string, newSettings: BrandSettings) {
    return isEqual(settings.value[domainId], newSettings);
  }

  return {
    init,
    fetchSettings,
    updateSettings,
    compareSettings,
    uploadLogo,
    removeLogo,
    getSettings,
    fetchLogo,
    getLogo,
  };
});

function isEqual(a: BrandSettings, b: BrandSettings): boolean {
  const keys: (keyof BrandSettings)[] = [
    'primary_color',
    'secondary_color',
    'background_color',
    'text_color',
    'font_family',
    'heading_font',
    'corner_style',
    'border_radius',
    'button_text_light',
    'instructions_pre_reveal',
    'instructions_post_reveal',
    'instructions_reveal',
    'passphrase_required',
    'notify_enabled',
  ];

  return keys.every((key) => a[key] === b[key]);
}
