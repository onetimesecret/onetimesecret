// src/tests/composables/useResourcePermissions.spec.ts

import { useResourcePermissions } from '@/shared/composables/useResourcePermissions';
import { mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';
import { defineComponent } from 'vue';

const PERMISSIONS = '/api/account/permissions';

describe('useResourcePermissions', () => {
  function setup(get: ReturnType<typeof vi.fn>) {
    let permissions!: ReturnType<typeof useResourcePermissions>;
    const wrapper = mount(
      defineComponent({
        setup() {
          permissions = useResourcePermissions();
          return () => null;
        },
      }),
      { global: { provide: { api: { get } } } }
    );
    return { wrapper, permissions };
  }

  // RISK-2026-09-19-04: a caller on a timer declares its read passive so it
  // does not count as session activity. The declaration is per request.
  describe('fetchAllPermissions session activity', () => {
    it('sends an ordinary request by default', async () => {
      const get = vi.fn().mockResolvedValue({ data: { organizations: [] } });
      const { wrapper, permissions } = setup(get);

      await expect(permissions.fetchAllPermissions()).resolves.toEqual({ organizations: [] });

      expect(get.mock.calls).toEqual([[PERMISSIONS]]);
      wrapper.unmount();
    });

    it('declares the read passive for a caller that says so', async () => {
      const get = vi.fn().mockResolvedValue({ data: { organizations: [] } });
      const { wrapper, permissions } = setup(get);

      await permissions.fetchAllPermissions({ passive: true });
      await permissions.fetchAllPermissions({ passive: false });
      await permissions.fetchAllPermissions();

      expect(get.mock.calls).toEqual([[PERMISSIONS, { passive: true }], [PERMISSIONS], [PERMISSIONS]]);
      expect(permissions.allPermissions.value).toEqual({ organizations: [] });
      wrapper.unmount();
    });
  });
});
