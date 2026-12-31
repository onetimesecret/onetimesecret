import { randomUUID } from 'node:crypto';
import { expect, test } from '@playwright/test';

test.use({ trace: 'off', screenshot: 'off', video: 'off' });

test('Create Link uses the domain picked by keyboard while permissions load', async ({ page }) => {
  const primary = 'primary.example.com';
  const alternate = 'alternate.example.com';
  const draft = randomUUID();
  // Offer two link domains on this page without changing the installation.
  await page.addInitScript(
    ({ primary, alternate }) => {
      let bootstrap: object | true;
      Object.defineProperty(window, '__BOOTSTRAP_ME__', {
        configurable: true,
        get: () => bootstrap,
        set(value: object | true) {
          if (value && value !== true) {
            Object.assign(value, {
              domains_enabled: true,
              canonical_domain: primary,
              link_domains: [primary, alternate],
              domain_context: primary,
            });
          }
          bootstrap = value;
        },
      });
    },
    { primary, alternate }
  );

  let release!: () => void;
  const pending = new Promise<void>((resolve) => {
    release = resolve;
  });
  const permissions = '**/api/account/permissions';
  await page.route(permissions, async (route) => {
    await pending;
    await route.continue();
  });
  const preference = '**/api/account/update-domain-context';
  await page.route(preference, (route) => route.fulfill({ json: { success: true } }));
  const conceal = '**/secret/conceal';
  await page.route(conceal, (route) =>
    route.fulfill({ status: 422, json: { message: 'Test submission' } })
  );

  const picker = page.getByTestId('domain-context-switcher-trigger');
  const content = page.getByRole('textbox', { name: 'Secret content' });
  const loading = page.waitForRequest(permissions);
  await page.goto('/dashboard', { waitUntil: 'domcontentloaded' });
  await loading;
  const loaded = page.waitForResponse(permissions);
  try {
    await expect(picker).toHaveAttribute('title', primary);
    await content.fill(draft);
    await picker.press('Enter');
    const saved = page.waitForResponse(preference);
    await page
      .getByTestId('domain-context-switcher-dropdown')
      .getByRole('menuitem')
      .filter({ hasText: alternate })
      .press('Enter');
    expect((await saved).request().postDataJSON().domain).toBe(alternate);
    await expect(picker).toHaveAttribute('title', alternate);
  } finally {
    release();
  }

  const response = await loaded;
  expect(response.ok()).toBe(true);
  await response.finished();
  await expect(content).toHaveValue(draft);
  await expect(picker).toHaveAttribute('title', alternate);
  await expect(page.getByRole('status').filter({ hasText: alternate })).toBeVisible();
  const submitted = page.waitForRequest(conceal);
  await page.getByTestId('split-button-submit').click();
  expect((await submitted).postDataJSON().secret.share_domain).toBe(alternate);
});
