// e2e/full/workspace-rename.spec.ts

import { expect, test, type BrowserContext } from '@playwright/test';

import { closeContexts, createOrganization, signUpAndSignIn } from '../support/members';

test('an owner can keep typing a workspace name while an earlier save finishes', async ({
  browser,
}) => {
  const opened: BrowserContext[] = [];
  try {
    const { page } = await signUpAndSignIn(browser, opened, 'workspace-rename');
    const org = await createOrganization(page, 'Support');
    await page.goto(`/org/${org.extid}/settings`);
    const section = page.getByTestId('org-section-settings');
    const name = section.locator('#display-name');
    const save = section.locator('button[type="submit"]');
    const heading = page.getByRole('heading', { level: 1 });
    await expect(name).toHaveValue(org.name);

    const attempts: string[] = [];
    let release!: () => void;
    const pending = new Promise<void>((resolve) => {
      release = resolve;
    });
    await page.route(`**/api/organizations/${org.extid}`, async (route) => {
      if (route.request().method() === 'PUT') {
        attempts.push(route.request().postDataJSON().display_name);
        await pending;
      }
      return route.continue();
    });

    await name.fill('Client Support');
    await name.press('Enter');
    try {
      await expect.poll(() => attempts.length).toBe(1);
      await expect(save).toBeDisabled();
      await page.keyboard.press('End');
      await page.keyboard.type(' East');
      await expect(name).toHaveValue('Client Support East');
    } finally {
      release();
    }

    await expect(heading).toHaveText('Client Support');
    await expect(name).toHaveValue('Client Support East');
    await expect(name).toBeFocused();
    await expect(save).toBeEnabled();
    await expect(section.getByText('Organization updated successfully')).toBeHidden();
    expect(attempts).toEqual(['Client Support']);

    await page.keyboard.press('Enter');
    await expect(heading).toHaveText('Client Support East');
    await expect(save).toBeDisabled();
    await expect(section.getByText('Organization updated successfully')).toBeVisible();
    expect(attempts).toEqual(['Client Support', 'Client Support East']);
    await page.reload();
    await expect(name).toHaveValue('Client Support East');
  } finally {
    await closeContexts(opened);
  }
});
