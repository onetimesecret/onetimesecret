import { expect, test, type BrowserContext } from '@playwright/test';

import { closeContexts, createOrganization, signUpAndSignIn } from '../support/members';

test('an owner can correct a rejected domain from the keyboard on a short screen', async ({
  browser,
}) => {
  const opened: BrowserContext[] = [];
  let respond!: () => void;
  const pending = new Promise<void>((resolve) => {
    respond = resolve;
  });

  try {
    const { page } = await signUpAndSignIn(browser, opened, 'domain-retry');
    const org = await createOrganization(page, 'Domain retry');
    await page.setViewportSize({ width: 568, height: 320 });
    const attempts: unknown[] = [];
    const message = 'Choose a different address.';

    // Exercise the form without registering a domain or depending on DNS.
    await page.route('**/api/domains/add', async (route) => {
      attempts.push(route.request().postDataJSON());
      await pending;
      const error =
        attempts.length === 1 ? message : 'Domain is registered to another organization';
      await route.fulfill({ status: 422, json: { error } });
    });
    await page.goto(`/org/${org.extid}/domains/add`);
    const field = page.getByRole('textbox', { name: 'Custom domain' });
    const submit = page.getByTestId('domain-add-submit');
    await field.fill('example.com');
    await page.getByRole('radio', { name: /links\.example\.com/ }).check();
    await submit.press('Enter');
    await expect(submit).toBeDisabled();
    await expect.poll(() => attempts.length).toBe(1);
    respond();

    await expect(submit).toBeEnabled();
    await expect(field).toBeFocused();
    await expect(field).toHaveValue('example.com');
    await expect(field).toBeInViewport({ ratio: 1 });
    const feedback = page.getByTestId('domain-add-form').getByText(message);
    await expect(feedback).toBeInViewport({ ratio: 1 });
    await expect(field).toHaveAccessibleDescription(/Choose a different address/);

    await page.keyboard.press('ControlOrMeta+a');
    await page.keyboard.insertText('share.example.com');
    await page.keyboard.press('Enter');
    await expect
      .poll(() => attempts)
      .toEqual([
        { domain: 'links.example.com', org_id: org.extid },
        { domain: 'share.example.com', org_id: org.extid },
      ]);
    await expect(field).toHaveAccessibleDescription(/registered to another organization/);
    await expect(feedback).toHaveCount(0);
    await expect(field).toBeFocused();
    await expect(field).toHaveValue('share.example.com');
  } finally {
    respond();
    await closeContexts(opened);
  }
});
