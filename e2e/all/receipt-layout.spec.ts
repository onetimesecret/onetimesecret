import { expect, test } from '@playwright/test';
import {
  createV3WireReceipt,
  createV3WireReceiptDetails,
} from '../../src/tests/schemas/shapes/fixtures/receipt.fixtures';

test.use({ viewport: { width: 320, height: 960 }, trace: 'off', video: 'off', screenshot: 'off' });

const address = 'a***n@clientsupportnorthernregion.example.test';
const memo = `ACCT${'7'.repeat(38)}89`;

for (const [label, name, showRecipients] of [
  ['display name and memo', 'CustomerCommunicationsTeamNorth', true],
  ['masked address and memo', null, true],
  ['memo alone', null, false],
] as const) {
  test(`a narrow receipt shows the full ${label}`, async ({ page }) => {
    const record = {
      ...createV3WireReceipt(),
      recipient_name: name,
      recipients: showRecipients ? [address] : null,
      memo,
    };
    const details = { ...createV3WireReceiptDetails(), show_recipients: showRecipients };
    await page.route(`**/api/v3/guest/receipt/${record.identifier}`, (route) =>
      route.fulfill({ json: { record, details } })
    );
    await page.goto(`/receipt/${record.identifier}`);
    await expect(page.getByTestId('receipt-status')).toBeVisible();
    await page.evaluate(() => document.fonts.ready);

    // The card clips overflow, so the page can fit while the suffix is hidden.
    for (const value of showRecipients ? [name ?? address, memo] : [memo]) {
      const text = page.getByText(value);
      await expect(text).toBeInViewport({ ratio: 1 });
      expect(await text.evaluate((el) => el.scrollWidth <= el.clientWidth)).toBe(true);
    }
  });
}
