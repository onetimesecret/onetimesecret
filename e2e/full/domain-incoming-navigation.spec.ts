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

async function openIncoming(page: Page, maxTtl: number | null = null) {
  const org = await getFirstOrganization(page);
  const domain = createV3WireCustomDomain(
    createCanonicalCustomDomain({ vhost: null, brand: null })
  );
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
    (url) =>
      url.pathname === '/api/account/permissions' &&
      url.searchParams.get('resource_type') === 'domain' &&
      url.searchParams.get('resource_id') === domain.extid,
    (route) =>
      route.fulfill({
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
  const writes: (number | null | undefined)[] = [];
  const record = {
    domain_id: domain.domainid,
    enabled: false,
    max_ttl: maxTtl,
    recipients: [],
    max_recipients: 20,
    created_at: null,
    updated_at: null,
  };
  await page.route(`**/api/domains/${domain.extid}/incoming-config`, (route) => {
    if (route.request().method() === 'PUT') {
      const update = route.request().postDataJSON();
      writes.push(update.max_ttl);
      // The server gives each saved version its own revision. The first save
      // sends null, and a reply never has that.
      Object.assign(record, update, { revision: `saved-${writes.length}` });
    } else {
      expect(route.request().method()).toBe('GET');
    }
    return route.fulfill({ json: { record } });
  });

  await page.goto(incomingPath);
  const lifetime = page.getByRole('spinbutton', { name: 'Maximum secret lifetime in seconds' });
  const save = page.getByRole('button', { name: 'Save Changes' });
  return { detailPath, incomingPath, lifetime, save, writes };
}

test('Cancel keeps unsaved incoming settings and OK leaves the page', async ({ page }) => {
  const { detailPath, incomingPath, lifetime, save, writes } = await openIncoming(page);
  await lifetime.fill('3600');
  await lifetime.press('Tab');
  await expect(save).toBeEnabled();

  await chooseWhetherToLeave(page, 'dismiss');
  await expect(page).toHaveURL(incomingPath);
  await expect(lifetime).toHaveValue('3600');
  await expect(save).toBeEnabled();

  await chooseWhetherToLeave(page, 'accept');
  await expect(page).toHaveURL(detailPath);
  await expect(lifetime).toHaveCount(0);
  expect(writes).toEqual([]);
});

test('leaving Incoming asks before discarding either unfinished recipient field', async ({
  page,
}) => {
  const { detailPath, incomingPath, save, writes } = await openIncoming(page);
  const email = page.getByLabel('Email Address');
  const name = page.getByLabel('Display Name');

  await name.fill('Support');
  await chooseWhetherToLeave(page, 'dismiss');
  await expect(page).toHaveURL(incomingPath);
  await expect(name).toHaveValue('Support');

  await name.clear();
  await email.fill('support@');
  await chooseWhetherToLeave(page, 'dismiss');
  await expect(email).toHaveValue('support@');
  await expect(save).toHaveCount(0);

  await chooseWhetherToLeave(page, 'accept');
  await expect(page).toHaveURL(detailPath);
  expect(writes).toEqual([]);
});

test('adding the recipient clears the warning once the save succeeds', async ({ page }) => {
  const { detailPath, lifetime, save, writes } = await openIncoming(page);
  await page.getByLabel('Display Name').fill('Support');
  const email = page.getByLabel('Email Address');
  await email.fill('support@example.com');
  await email.press('Enter');
  await expect.poll(() => writes.length).toBe(1);
  await expect(lifetime).toBeEnabled();
  await expect(save).toHaveCount(0);

  // Playwright dismisses unhandled confirmations, which would keep us on Incoming.
  await page.getByRole('button', { name: 'Back', exact: true }).press('Enter');
  await expect(page).toHaveURL(detailPath);
  expect(writes).toHaveLength(1);
});

test('long Incoming addresses and their Remove buttons fit a phone screen', async ({ page }) => {
  await page.setViewportSize({ width: 375, height: 812 });
  const { writes } = await openIncoming(page);
  const email = page.getByLabel('Email Address');
  const toggle = page.locator('#incoming-enabled');
  const addresses = ['com', 'org'].map(
    (suffix) => `operationsnorthernregionsupport@division.example.${suffix}`
  );
  for (const address of addresses) {
    await page.getByLabel('Display Name').fill('Support');
    await email.fill(address);
    await email.press('Enter');
    await expect(email).toHaveValue('');
    // The input clears immediately. The switch stays disabled until the save finishes.
    await expect(toggle).toBeEnabled();
  }

  await expect(page.getByRole('button', { name: /^Remove\b/ })).toHaveCount(2);
  await page.evaluate(() => document.fonts.ready);
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(375);

  await toggle.focus();
  for (const address of addresses) {
    const text = page.getByText(address, { exact: true });
    await expect(text).toBeVisible();
    expect(await text.evaluate((el) => el.scrollWidth <= el.clientWidth)).toBe(true);
    const remove = page
      .getByRole('listitem')
      .filter({ has: text })
      .getByRole('button', { name: 'Remove' });
    await page.keyboard.press('Tab');
    await expect(remove).toBeFocused();
    await expect(remove).toHaveAccessibleName(`Remove ${address}`);
    expect(await page.evaluate(() => window.scrollX)).toBe(0);
  }

  await page.keyboard.press('Enter');
  await expect.poll(() => writes.length).toBe(3);
  await expect(toggle).toBeEnabled();
  await expect(page.getByText(addresses[1], { exact: true })).toHaveCount(0);
  await expect(
    page.getByRole('button', { name: `Remove ${addresses[0]}`, exact: true })
  ).toBeVisible();
});

test('an invalid incoming lifetime cannot save a previous edit or clear the limit', async ({
  page,
}) => {
  const { lifetime, save, writes } = await openIncoming(page, 7200);
  await expect(lifetime).toHaveValue('7200');

  for (const previous of ['3600', '']) {
    await lifetime.fill(previous);
    await lifetime.press('Tab');
    await expect(save).toBeEnabled();
    await lifetime.fill('30');
    await lifetime.press('Tab');
    await expect(save).toBeDisabled();
    const message = await lifetime.evaluate((field: HTMLInputElement) => field.validationMessage);
    expect(message).not.toBe('');
    await expect(page.getByRole('alert').filter({ hasText: message })).toBeVisible();
    await lifetime.press('Enter');
    await expect(lifetime).toBeFocused();
    await expect(lifetime).toHaveValue('30');
    expect(writes).toEqual([]);
  }

  await lifetime.fill('60');
  await lifetime.press('Enter');
  await expect.poll(() => writes).toEqual([60]);
  await expect(lifetime).toBeEnabled();
  await expect(save).toHaveCount(0);
  expect(writes).toEqual([60]);
});

test('discarding an incomplete lifetime allows a later label edit', async ({ page }) => {
  const { lifetime, save, writes } = await openIncoming(page);
  const label = page.getByRole('textbox', { name: 'Field label' });
  await label.fill('Ticket');
  await lifetime.pressSequentially('1e');
  await lifetime.press('Tab');
  await expect(save).toBeDisabled();
  await page.getByRole('button', { name: 'Discard Changes' }).click();
  await expect(label).toHaveValue('');
  await expect(lifetime).toHaveValue('');
  expect(await lifetime.evaluate((field: HTMLInputElement) => field.validity.valid)).toBe(true);
  expect(writes).toEqual([]);

  await label.fill('Case');
  await save.click();
  await expect.poll(() => writes.length).toBe(1);
  await expect(label).toBeEnabled();
  await expect(save).toHaveCount(0);
  // The label-only request omits max_ttl.
  expect(writes).toEqual([undefined]);
});
