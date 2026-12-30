import { expect, test } from '@playwright/test';
import {
  createV3WireReceipt,
  createV3WireReceiptDetails,
} from '../../src/tests/schemas/shapes/fixtures/receipt.fixtures';

test.use({ viewport: { width: 320, height: 960 }, trace: 'off', video: 'off', screenshot: 'off' });

const address = 'a***n@clientsupportnorthernregion.example.test';
const longMemo = `ACCT${'7'.repeat(38)}89`;

for (const { label, name, recipients, memo, inline = false } of [
  {
    label: 'display name and memo',
    name: 'CustomerCommunicationsTeamNorth',
    recipients: [address],
    memo: longMemo,
  },
  { label: 'masked address and memo', recipients: [address], memo: longMemo },
  { label: 'masked address list', recipients: [address, 'b***b@example.test'], memo: longMemo },
  { label: 'memo alone', recipients: null, memo: longMemo },
  {
    label: 'short name and memo',
    name: 'Alex',
    recipients: [address],
    memo: 'Order 89',
    inline: true,
  },
]) {
  test(`a narrow receipt shows the full ${label}`, async ({ page }) => {
    const record = {
      ...createV3WireReceipt(),
      recipient_name: name ?? null,
      recipients,
      memo,
    };
    const details = { ...createV3WireReceiptDetails(), show_recipients: !!recipients };
    await page.route(`**/api/v3/guest/receipt/${record.identifier}`, (route) =>
      route.fulfill({ json: { record, details } })
    );
    await page.goto(`/receipt/${record.identifier}`);
    await expect(page.getByTestId('receipt-status')).toBeVisible();
    await page.evaluate(() => document.fonts.ready);

    // The card clips overflow, so the page can fit while the suffix is hidden.
    for (const value of recipients ? [name ?? recipients.join(', '), memo] : [memo]) {
      const text = page.getByText(value, { exact: true });
      await expect(text).toBeInViewport({ ratio: 1 });
      expect(await text.evaluate((el) => el.scrollWidth <= el.clientWidth)).toBe(true);
      const layout = await text.evaluate((el) => {
        const field = el.getBoundingClientRect();
        const fieldLabel = el.previousElementSibling!.getBoundingClientRect();
        return {
          inline: field.top < fieldLabel.bottom,
          fullWidth: el.clientWidth === el.parentElement!.clientWidth,
        };
      });
      expect(layout).toEqual({ inline, fullWidth: !inline });
    }
  });
}
