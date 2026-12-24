// e2e/full/receipt-memo-keyboard.spec.ts

import { randomUUID } from 'node:crypto';
import { expect, test, type BrowserContext, type Request } from '@playwright/test';
import { closeContexts, signUpAndSignIn } from '../support/members';

function isMemoSave(request: Request) {
  return (
    request.method() === 'PATCH' && new URL(request.url()).pathname.startsWith('/api/v3/receipt/')
  );
}

test('a sender can correct a receipt reference by keyboard before saving', async ({ browser }) => {
  const opened: BrowserContext[] = [];
  try {
    // A new account has just this receipt, independent of other workers.
    const { page } = await signUpAndSignIn(browser, opened, 'memo-editor');
    await page.goto('/dashboard');
    await page.getByRole('textbox', { name: 'Secret content' }).fill(randomUUID());
    await page.getByTestId('split-button-submit').click();
    await page.waitForURL(/\/receipt\/[^/]+$/);
    await page.goto('/dashboard');

    const edit = page.getByTitle('Edit memo', { exact: true });
    const input = page.getByRole('textbox', { name: 'Edit memo' });
    let writes = 0;
    page.on('request', (request) => {
      if (isMemoSave(request)) writes++;
    });

    await edit.press('Enter');
    await input.fill('Follow up <CASE-246>');
    await input.press('Enter');
    await expect(input).toBeFocused();
    await expect(input).toHaveAccessibleDescription(/use plain text/i);
    await input.press('Tab');
    await expect(input).not.toBeFocused();
    await expect(input).toHaveValue('Follow up <CASE-246>');
    expect(writes).toBe(0);

    await input.press('Escape');
    await expect(edit).toBeFocused();
    await edit.press('Enter');
    await expect(input).toHaveValue('');

    const corrected = 'Follow up CASE-246';
    await input.fill(corrected);
    const saved = page.waitForResponse((response) => isMemoSave(response.request()));
    await input.press('Enter');
    expect((await saved).ok()).toBe(true);
    await expect(edit).toBeFocused();
    await page.reload();
    await expect(edit).toContainText(corrected);
    expect(writes).toBe(1);
  } finally {
    await closeContexts(opened);
  }
});
