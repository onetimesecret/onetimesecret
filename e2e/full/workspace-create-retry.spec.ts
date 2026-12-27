// e2e/full/workspace-create-retry.spec.ts

import { expect, test, type BrowserContext } from '@playwright/test';

import { closeContexts, signUpAndSignIn } from '../support/members';

for (const from of ['button', 'name field']) {
  test(`an owner can correct a refused workspace name after submitting from the ${from}`, async ({
    browser,
  }) => {
    const opened: BrowserContext[] = [];
    try {
      const { page } = await signUpAndSignIn(browser, opened, 'workspace-retry');
      await page.setViewportSize({ width: 568, height: 320 });
      await page.goto('/orgs');
      await page.getByRole('button', { name: 'Create Workspace' }).press('Enter');

      const dialog = page.getByRole('dialog');
      const name = dialog.getByRole('textbox');
      const submit = dialog.locator('button[type="submit"]');
      await expect(name).toBeFocused();
      await page.keyboard.type('Support');
      if (from === 'button') {
        await page.keyboard.press('Tab');
        await expect(submit).toBeFocused();
      }

      const message = 'Please choose a different workspace name.';
      const attempts: string[] = [];
      let refuse!: () => void;
      const pending = new Promise<void>((resolve) => {
        refuse = resolve;
      });
      await page.route('**/api/organizations', async (route) => {
        if (route.request().method() !== 'POST') return route.continue();
        attempts.push(route.request().postDataJSON().display_name);
        if (attempts.length > 1) return route.continue();
        await pending;
        return route.fulfill({ status: 422, json: { error: message } });
      });

      await page.keyboard.press('Enter');
      try {
        await expect(submit).toBeDisabled();
        await expect(name).not.toBeEditable();
        if (from === 'name field') {
          await expect(name).toBeFocused();
          await page.keyboard.type(' Team');
          await expect(name).toHaveValue('Support');
        }
      } finally {
        refuse();
      }
      const error = dialog.getByText(message);
      await expect(error).toBeVisible();
      await expect(name).toBeEditable();
      await expect(name).toHaveValue('Support');
      await expect(name).toBeFocused();
      await expect(name).toBeInViewport({ ratio: 1 });
      await expect(error).toBeInViewport({ ratio: 1 });
      await expect(dialog.getByRole('alert')).toContainText(message);
      await expect(name).toHaveAccessibleDescription(/Please choose a different workspace name\./);

      await page.keyboard.press('End');
      await page.keyboard.type(' Team');
      const created = page.waitForResponse(
        (response) =>
          response.request().method() === 'POST' &&
          new URL(response.url()).pathname === '/api/organizations'
      );
      await page.keyboard.press('Enter');
      const response = await created;
      expect(response.ok()).toBe(true);
      const { record } = await response.json();
      await page.waitForURL((url) => url.pathname === `/org/${record.extid}`);
      await expect(dialog).toBeHidden();
      await expect(page.getByTestId('org-scope-switcher-trigger')).toHaveAttribute(
        'title',
        'Support Team'
      );
      expect(attempts).toEqual(['Support', 'Support Team']);
    } finally {
      await closeContexts(opened);
    }
  });
}

test('Escape after a refused creation returns focus to Create Workspace', async ({ browser }) => {
  const opened: BrowserContext[] = [];
  try {
    const { page } = await signUpAndSignIn(browser, opened, 'workspace-dismiss');
    await page.setViewportSize({ width: 320, height: 480 });
    await page.goto('/orgs');
    const create = page.getByRole('button', { name: 'Create Workspace' });
    await create.press('Enter');
    const dialog = page.getByRole('dialog');
    const name = dialog.getByRole('textbox');
    await expect(name).toBeFocused();
    await page.keyboard.type('Support');
    const message = 'Please choose a different workspace name.';
    await page.route('**/api/organizations', (route) =>
      route.request().method() === 'POST'
        ? route.fulfill({ status: 422, json: { error: message } })
        : route.continue()
    );
    await page.keyboard.press('Enter');
    await expect(dialog.getByText(message)).toBeVisible();

    await page.keyboard.press('Escape');
    await expect(dialog).toBeHidden();
    await expect(create).toBeFocused();
    await expect(create).toBeInViewport();
    await page.keyboard.press('Enter');
    await expect(name).toBeFocused();
    await expect(name).toHaveValue('');
    await expect(dialog.getByRole('alert')).toHaveCount(0);
  } finally {
    await closeContexts(opened);
  }
});
