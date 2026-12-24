import { expect, test } from '@playwright/test';

test.use({ trace: 'off', video: 'off', screenshot: 'off' });

test('a direct receipt visit offers a way home after a malformed response', async ({ page }) => {
  let reads = 0;
  await page.route('**/api/v3/guest/receipt/incomplete', (route) => {
    reads++;
    return route.fulfill({ json: {} });
  });
  await page.goto('/receipt/incomplete');
  await expect(page.getByTestId('receipt-load-error')).toBeVisible();
  await expect(page.getByTestId('receipt-load-retry')).toBeVisible();

  const home = page.getByRole('link', { name: 'Return to Home', exact: true });
  await expect(home).toHaveAttribute('href', '/');
  await home.press('Enter');
  await expect(page.getByTestId('secret-content-input')).toBeVisible();
  expect(reads).toBe(1);
});

test('a retry that confirms a missing receipt leaves one way home', async ({ page }) => {
  await page.route('**/api/v3/guest/receipt/missing', (route) =>
    route.fulfill({ status: 410, json: {} })
  );
  await page.route('**/api/v3/guest/receipt/missing', (route) => route.fulfill({ json: {} }), {
    times: 1,
  });
  await page.goto('/receipt/missing');
  await page.getByTestId('receipt-load-retry').press('Enter');
  await expect(page.getByRole('heading', { name: /information.*available/i })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Back', exact: true })).toHaveCount(0);

  const home = page.getByRole('link', { name: /^Return to Home( page)?$/i });
  await expect(home).toHaveCount(1);
  await home.press('Enter');
  await expect(page.getByTestId('secret-content-input')).toBeVisible();
});

test('a sender can still go back to the form after creating a link', async ({ page }) => {
  await page.goto('/?from=sender');
  const input = page.getByTestId('secret-content-input');
  await input.fill('Disposable navigation test');
  await page.getByTestId('split-button-submit').click();
  await expect(page.getByTestId('receipt-secret-link')).toBeVisible();

  await page.getByRole('button', { name: 'Back', exact: true }).press('Enter');
  await expect(input).toBeVisible();
  await expect(page).toHaveURL('/?from=sender');
});
