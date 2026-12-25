import { expect, test } from '@playwright/test';

test.use({ trace: 'off', video: 'off', screenshot: 'off' });

test('the draft and revealed text follow the direction of the message', async ({
  browser,
  page,
}) => {
  await page.goto('/');
  const draft = page.getByTestId('secret-content-input');
  const message = 'مرحبا بالعالم.';

  await draft.fill(message);
  await expect(draft).toHaveCSS('direction', 'rtl');
  await draft.fill('Hello.');
  await expect(draft).toHaveCSS('direction', 'ltr');
  await draft.fill(message);
  await page.getByTestId('split-button-submit').click();
  const link = await page.getByTestId('receipt-secret-link').getByRole('textbox').inputValue();

  const context = await browser.newContext();
  try {
    const recipient = await context.newPage();
    await recipient.goto(new URL(new URL(link).pathname, page.url()).href);
    await recipient.getByTestId('secret-reveal-submit').click();
    const revealed = recipient.getByTestId('secret-content');
    await expect(revealed).toHaveCSS('direction', 'rtl');
    expect((await revealed.inputValue()) === message).toBe(true);
  } finally {
    await context.close();
  }
});
