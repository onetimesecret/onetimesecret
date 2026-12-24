import { expect, test as base, type BrowserContext, type Page } from '@playwright/test';

import { closeContexts, createOrganization, signUpAndSignIn } from '../support/members';

const message = 'Choose a different address.';

interface DomainForm {
  page: Page;
  orgId: string;
  attempts: unknown[];
  respond: () => void;
}

// Pause the first refusal until the browser has disabled Continue. No domain
// is registered, and each owner starts on a fresh workspace's Add page.
const test = base.extend<{ form: DomainForm }>({
  form: async ({ browser }, use) => {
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
      await page.route('**/api/domains/add', async (route) => {
        attempts.push(route.request().postDataJSON());
        await pending;
        const error =
          attempts.length === 1 ? message : 'Domain is registered to another organization';
        await route.fulfill({ status: 422, json: { error } });
      });
      await page.goto(`/org/${org.extid}/domains/add`);
      await page.getByRole('textbox', { name: 'Custom domain' }).fill('example.com');
      await page.getByRole('radio', { name: /links\.example\.com/ }).check();
      await use({ page, orgId: org.extid, attempts, respond });
    } finally {
      respond();
      await closeContexts(opened);
    }
  },
});

for (const origin of ['Continue', 'the suggested address']) {
  test(`correct a rejected domain after pressing Enter on ${origin}`, async ({ form }) => {
    const { page, orgId, attempts, respond } = form;
    const field = page.getByRole('textbox', { name: 'Custom domain' });
    const submit = page.getByTestId('domain-add-submit');
    const source =
      origin === 'Continue' ? submit : page.getByRole('radio', { name: /links\.example\.com/ });
    await source.press('Enter');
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
        { domain: 'links.example.com', org_id: orgId },
        { domain: 'share.example.com', org_id: orgId },
      ]);
    await expect(field).toHaveAccessibleDescription(/registered to another organization/);
    await expect(feedback).toHaveCount(0);
    await expect(field).toBeFocused();
    await expect(field).toHaveValue('share.example.com');
  });
}

test('a delayed refusal leaves focus on Back', async ({ form: { page, respond } }) => {
  const submit = page.getByTestId('domain-add-submit');
  const back = page.getByTestId('domain-add-cancel-btn');
  await page.getByRole('radio', { name: /links\.example\.com/ }).press('Enter');
  await expect(submit).toBeDisabled();
  await back.focus();
  respond();
  await expect(page.getByTestId('domain-add-form').getByText(message)).toBeVisible();
  await expect(back).toBeFocused();
});

test('a delayed refusal does not describe a newer edit', async ({ form: { page, respond } }) => {
  const field = page.getByRole('textbox', { name: 'Custom domain' });
  const submit = page.getByTestId('domain-add-submit');
  await submit.press('Enter');
  await expect(submit).toBeDisabled();
  await field.fill('new.example.com');
  respond();
  await expect(submit).toBeEnabled();
  await expect(field).toHaveValue('new.example.com');
  await expect(field).toBeFocused();
  await expect(page.getByTestId('domain-add-form').getByText(message)).toHaveCount(0);
});
