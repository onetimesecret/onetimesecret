// e2e/full/domain-email-draft.spec.ts

import { expect, test, type BrowserContext } from '@playwright/test';
import {
  createCanonicalCustomDomain,
  createV3WireCustomDomain,
} from '../../src/tests/schemas/shapes/fixtures/custom-domain.fixtures';
import { closeContexts, createOrganization, signUpAndSignIn } from '../support/members';

test('a sender can check DNS, save and keep editing before the reply arrives', async ({
  browser,
}) => {
  const opened: BrowserContext[] = [];
  let finishSave!: () => void;
  const saving = new Promise<void>((resolve) => (finishSave = resolve));
  try {
    const { page } = await signUpAndSignIn(browser, opened, 'email-draft');
    const org = await createOrganization(page, 'Sender settings');
    const domain = createV3WireCustomDomain(
      createCanonicalCustomDomain({ vhost: null, brand: null })
    );
    const path = '/api/domains/' + domain.extid;
    const config = {
      domain_id: domain.domainid,
      provider: 'ses',
      enabled: true,
      from_address: 'no-reply@' + domain.display_domain,
      from_name: 'Support',
      reply_to: 'team@example.com',
      verification_status: 'pending',
      dns_records: [],
      last_validated_at: null,
      dns_check_completed_at: null,
      provider_check_completed_at: null,
      provider_domain_id: null,
      created_at: 1735681545,
      updated_at: 1735681545,
    };
    const verified = {
      ...config,
      verification_status: 'verified',
      // Changed in another window since the page loaded.
      reply_to: 'updated@example.com',
      dns_check_completed_at: 1735681550,
      provider_check_completed_at: 1735681550,
    };
    let checking = false;
    const writes: unknown[] = [];
    await page.route('**' + path, (route) => route.fulfill({ json: { record: domain } }));
    await page.route('**' + path + '/email-config/validate', (route) => {
      checking = true;
      return route.fulfill({ json: { record: config, details: {} } });
    });
    await page.route('**' + path + '/email-config', async (route) => {
      if (route.request().method() === 'GET') {
        return route.fulfill({ json: { record: checking ? verified : config, details: {} } });
      }
      expect(route.request().method()).toBe('PATCH');
      const submitted = route.request().postDataJSON();
      writes.push(submitted);
      await saving;
      return route.fulfill({ json: { record: { ...verified, ...submitted }, details: {} } });
    });

    await page.goto(`/org/${org.extid}/domains/${domain.extid}/email`);
    const name = page.locator('#email-from-name');
    const reply = page.locator('#email-reply-to');
    const update = page.getByRole('button', { name: 'Update', exact: true });
    await expect(name).toHaveValue('Support');
    await name.fill('Help desk');
    await expect(reply).toHaveValue('team@example.com');
    await page.getByRole('button', { name: 'Re-validate' }).press('Enter');
    await expect(page.getByRole('status').filter({ hasText: 'Domain verified' })).toBeVisible({
      timeout: 10000,
    });
    await expect(name).toHaveValue('Help desk');
    await expect(reply).toHaveValue('updated@example.com');
    await update.press('Enter');
    await expect.poll(() => writes.length).toBe(1);
    await name.fill('Help desk West');
    finishSave();
    await expect(update).toBeEnabled();
    await expect(name).toHaveValue('Help desk West');
    await expect(name).toBeFocused();
    await page.getByRole('button', { name: 'Discard Changes' }).click();
    await expect(name).toHaveValue('Help desk');
    await expect(reply).toHaveValue('updated@example.com');
    await expect(update).toBeDisabled();
    expect(writes).toEqual([
      { from_name: 'Help desk', expected: { from_name: 'Support', created_at: config.created_at } },
    ]);
  } finally {
    finishSave();
    await closeContexts(opened);
  }
});
