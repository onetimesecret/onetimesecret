// src/tests/apps/secret/components/receipt/SecretLink.spec.ts

import SecretLink from '@/apps/secret/components/receipt/SecretLink.vue';
import { mockReceiptDetails, mockReceiptRecord } from '@tests/fixtures/receipt.fixture';
import { createTestI18n } from '@tests/setup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';

const shareUrl = 'https://example.test/secret/synthetic-test-link';
const manualCopyKey = 'web.receipt.copy_link_manually';

enableAutoUnmount(afterEach);
afterEach(() => {
  vi.restoreAllMocks();
});

const mountReceipt = (share_url: string | null = shareUrl) =>
  mount(SecretLink, {
    attachTo: document.body,
    props: {
      record: { ...mockReceiptRecord, share_url },
      details: { ...mockReceiptDetails, show_recipients: false },
      isInitialView: true,
    },
    global: {
      plugins: [createTestI18n()],
      stubs: { OIcon: true },
    },
  });

describe('Receipt link copy', () => {
  it.each(['missing clipboard', 'rejected write'])(
    'keeps the same link visible and selects it for manual copy after %s',
    async (failure) => {
      const clipboard =
        failure === 'missing clipboard'
          ? undefined
          : { writeText: vi.fn().mockRejectedValue(new DOMException('Denied', 'NotAllowedError')) };
      vi.spyOn(window, 'navigator', 'get').mockReturnValue({ clipboard } as unknown as Navigator);
      const receipt = mountReceipt();
      const field = receipt.get('textarea').element;

      await receipt.get('button').trigger('click');
      await flushPromises();

      expect(receipt.get('textarea').element).toBe(field);
      expect(field.value).toBe(shareUrl);
      expect(document.activeElement).toBe(field);
      expect([field.selectionStart, field.selectionEnd]).toEqual([0, shareUrl.length]);
      expect(receipt.get('[role="status"]').text()).toBe(manualCopyKey);
      expect(receipt.get('button').attributes('aria-label')).toBe('web.LABELS.copy_to_clipboard');
    }
  );

  it('preserves focus and selection in another field when a pending clipboard write is denied', async () => {
    let rejectWrite!: (reason: Error) => void;
    const pendingWrite = new Promise<void>((_, reject) => {
      rejectWrite = reject;
    });
    const clipboard = { writeText: vi.fn().mockReturnValue(pendingWrite) };
    vi.spyOn(window, 'navigator', 'get').mockReturnValue({ clipboard } as unknown as Navigator);
    const receipt = mountReceipt();
    const button = receipt.get('button');
    const otherField = document.body.appendChild(document.createElement('textarea'));
    try {
      button.element.focus();
      await button.trigger('click');
      expect(clipboard.writeText).toHaveBeenCalledWith(shareUrl);

      otherField.value = 'generated secret';
      otherField.focus();
      otherField.setSelectionRange(10, 16);
      rejectWrite(new DOMException('Denied', 'NotAllowedError'));
      await flushPromises();

      expect(document.activeElement).toBe(otherField);
      expect([otherField.selectionStart, otherField.selectionEnd]).toEqual([10, 16]);
      expect(receipt.get('[role="status"]').text()).toBe(manualCopyKey);
    } finally {
      otherField.remove();
    }
  });

  it('writes the exact link and clears manual-copy feedback after a successful retry', async () => {
    const writeText = vi
      .fn()
      .mockRejectedValueOnce(new DOMException('Denied', 'NotAllowedError'))
      .mockResolvedValueOnce(undefined);
    vi.spyOn(window, 'navigator', 'get').mockReturnValue({
      clipboard: { writeText },
    } as unknown as Navigator);
    const receipt = mountReceipt();
    const button = receipt.get('button');

    await button.trigger('click');
    await flushPromises();
    expect(receipt.get('[role="status"]').text()).toBe(manualCopyKey);

    await button.trigger('click');
    await flushPromises();

    expect(writeText.mock.calls).toEqual([[shareUrl], [shareUrl]]);
    expect(receipt.get('[role="status"]').text()).toBe('');
    expect(button.attributes('aria-label')).toBe('web.STATUS.copied');
  });
});

describe('Receipt with a withheld link', () => {
  it('shows no link field, copy button or sharing notice', () => {
    const receipt = mountReceipt(null);

    expect(receipt.find('textarea').exists()).toBe(false);
    expect(receipt.find('button').exists()).toBe(false);
    expect(receipt.text()).not.toContain('web.COMMON.share_link_securely');
  });
});
