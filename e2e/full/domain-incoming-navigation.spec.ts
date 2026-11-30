// e2e/full/domain-incoming-navigation.spec.ts

import { expect, test, type Page } from '@playwright/test';
import {
  createCanonicalCustomDomain,
  createV3WireCustomDomain,
} from '../../src/tests/schemas/shapes/fixtures/custom-domain.fixtures';
import { getFirstOrganization } from '../support/organizations';

async function chooseWhetherToLeave(page: Page, choice: 'dismiss' | 'accept') {
  const [confirmation] = await Promise.all([
    page.waitForEvent('dialog', { timeout: 5000 }).then(async (dialog) => {
      const confirmation = { type: dialog.type(), message: dialog.message() };
      await dialog[choice]();
      return confirmation;
    }),
    page.getByRole('button', { name: 'Back', exact: true }).click(),
  ]);

  expect(confirmation).toEqual({
    type: 'confirm',
    message: 'You have unsaved changes. Are you sure you want to leave?',
  });
}

test('Cancel keeps unsaved incoming settings and OK leaves the page', async ({ page }) => {
  const org = await getFirstOrganization(page);
  const domain = createV3WireCustomDomain(createCanonicalCustomDomain({ vhost: null, brand: null }));
  const detailPath = `/org/${org.extid}/domains/${domain.extid}`;
  const incomingPath = `${detailPath}/incoming`;

  // The full CI project has a real session and organization but no custom
  // domain fixture. Enable Incoming for this document and supply its API data.
  await page.addInitScript((pathname) => {
    if (location.pathname !== pathname) return;

    type Bootstrap = { features?: { organizations?: { incoming_secrets_enabled?: boolean } } };
    let bootstrap: Bootstrap | true;
    Object.defineProperty(window, '__BOOTSTRAP_ME__', {
      configurable: true,
      get: () => bootstrap,
      set: (value: Bootstrap | true) => {
        if (value !== true && value.features?.organizations) {
          value.features.organizations.incoming_secrets_enabled = true;
        }
        bootstrap = value;
      },
    });
  }, incomingPath);
  await page.route(
    (url) => url.pathname === '/api/account/permissions' &&
      url.searchParams.get('resource_type') === 'domain' &&
      url.searchParams.get('resource_id') === domain.extid,
    (route) => route.fulfill({
      json: {
        resource_type: 'domain',
        resource_id: domain.extid,
        organization: { extid: org.extid, display_name: org.name },
        membership: {
          role: 'owner',
          status: 'active',
          provisioning_source: null,
          invited_at: null,
          joined_at: null,
          entitlements: [],
        },
        permissions: {
          can_view: true,
          can_edit: true,
          can_delete: true,
          can_manage_settings: true,
          can_manage_incoming: true,
        },
      },
    })
  );
  await page.route(`**/api/domains/${domain.extid}`, (route) =>
    route.fulfill({ json: { record: domain } })
  );
  await page.route(`**/api/domains/${domain.extid}/incoming-config`, (route) => {
    expect(route.request().method()).toBe('GET');
    return route.fulfill({
      json: {
        record: {
          domain_id: domain.domainid,
          enabled: false,
          max_ttl: null,
          recipients: [],
          max_recipients: 20,
          created_at: null,
          updated_at: null,
        },
      },
    });
  });

  await page.goto(incomingPath);
  const lifetime = page.getByRole('spinbutton', { name: 'Maximum secret lifetime in seconds' });
  await lifetime.fill('3600');
  await lifetime.press('Tab');
  const save = page.getByRole('button', { name: 'Save Changes' });
  await expect(save).toBeEnabled();

  await chooseWhetherToLeave(page, 'dismiss');
  await expect(page).toHaveURL(incomingPath);
  await expect(lifetime).toHaveValue('3600');
  await expect(save).toBeEnabled();

  await chooseWhetherToLeave(page, 'accept');
  await expect(page).toHaveURL(detailPath);
  await expect(lifetime).toHaveCount(0);
});
