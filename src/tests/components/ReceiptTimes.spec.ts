// src/tests/components/ReceiptTimes.spec.ts

import TimelineDisplay from '@/apps/secret/components/receipt/TimelineDisplay.vue';
import { mockReceiptDetails, mockReceiptRecord } from '@tests/fixtures/receipt.fixture';
import { createRealI18n } from '@tests/setup';
import { mount } from '@vue/test-utils';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { afterEach, describe, expect, it, vi } from 'vitest';

const messages = (locale: string) =>
  JSON.parse(readFileSync(resolve('generated/locales', `${locale}.json`), 'utf8'));

describe('receipt timeline times', () => {
  afterEach(() => vi.useRealTimers());

  it('switches past and future times together without changing the deadline', async () => {
    vi.useFakeTimers();
    const created = new Date('2026-03-02T23:59:00Z');
    vi.setSystemTime(created.getTime() + 120_000);
    const i18n = createRealI18n({ en: messages('en'), fr_FR: messages('fr_FR') });
    const wrapper = mount(TimelineDisplay, {
      props: {
        record: { ...mockReceiptRecord, created, expiration_in_seconds: 604800 },
        details: mockReceiptDetails,
      },
      global: { plugins: [i18n], stubs: { OIcon: true } },
    });

    try {
      const timestamps = () => wrapper.findAll('time').map((el) => el.attributes('datetime'));
      await wrapper.vm.$nextTick();
      const original = timestamps();
      expect(wrapper.text()).toContain('2 minutes ago');
      expect(wrapper.text()).toContain('in 7 days');

      wrapper.vm.$i18n.locale = 'fr_FR';
      await wrapper.vm.$nextTick();
      expect(wrapper.text()).toContain('il y a 2 minutes');
      expect(wrapper.text().match(/dans 7 jours/g)).toHaveLength(2);
      expect(timestamps()).toEqual(original);
      await vi.advanceTimersByTimeAsync(1000);
      expect(wrapper.text()).toContain('dans 7 jours');
    } finally {
      wrapper.unmount();
    }
  });

  it('counts down the last seconds across midnight and switches language after expiry', async () => {
    vi.useFakeTimers();
    const created = new Date('2026-03-02T23:59:59Z');
    vi.setSystemTime(created);
    const i18n = createRealI18n({ en: messages('en'), fr_FR: messages('fr_FR') });
    const wrapper = mount(TimelineDisplay, {
      props: {
        record: { ...mockReceiptRecord, created, expiration_in_seconds: 2 },
        details: mockReceiptDetails,
      },
      global: { plugins: [i18n], stubs: { OIcon: true } },
    });

    try {
      wrapper.vm.$i18n.locale = 'fr_FR';
      await wrapper.vm.$nextTick();
      const remaining = () => wrapper.findAll('time + p').at(-1)?.text();
      expect(remaining()).toBe('dans 2 secondes');
      await vi.advanceTimersByTimeAsync(1000);
      expect(remaining()).toBe('dans 1 seconde');
      await vi.advanceTimersByTimeAsync(1000);
      expect(remaining()).toBe('maintenant');
      wrapper.vm.$i18n.locale = 'en';
      await wrapper.vm.$nextTick();
      expect(remaining()).toBe('now');
    } finally {
      wrapper.unmount();
    }
  });
});
