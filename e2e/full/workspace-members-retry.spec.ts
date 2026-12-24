import { expect, test } from '../support/workspaces';

test.use({ trace: 'off', screenshot: 'off', video: 'off' });

test('After a failed workspace switch, retry the member list by keyboard', async ({
  ownerPage: page,
  owner,
}) => {
  const { defaultWorkspace: first, secondWorkspace: second } = owner;
  const panel = page.getByTestId('org-section-members');
  const rows = panel.locator('tbody tr');
  await page.route(`**/api/organizations/${first.extid}/members`, async (route) => {
    const response = await route.fetch();
    const { records } = await response.json();
    const other = {
      extid: 'member-2',
      email: 'first-only@example.com',
      role: 'member',
      joined_at: 1704240000,
      is_current_user: false,
      is_owner: false,
    };
    await route.fulfill({ response, json: { records: [...records, other], count: 2 } });
  });
  await page.goto(`/org/${first.extid}/members`);
  await expect(rows).toHaveCount(2);
  await expect(panel).toContainText('first-only@example.com');

  let reads = 0;
  await page.route(`**/api/organizations/${second.extid}/members`, (route) => {
    reads++;
    if (reads === 1) return route.fulfill({ status: 503, json: {} });
    return route.continue();
  });
  await page.getByTestId('org-scope-switcher-trigger').click();
  await page.getByTestId(`org-menu-item-${second.extid}`).click();
  await expect(page.getByRole('heading', { level: 1, name: second.name })).toBeVisible();
  await expect.poll(() => reads).toBe(1);
  await expect(panel).toBeVisible();
  await expect(rows).toHaveCount(0);
  await expect(panel).not.toContainText(/\d+ members?\b/i);
  await expect(panel.getByRole('alert')).toBeVisible();
  await panel.getByRole('button', { name: /try again/i }).press('Enter');
  await expect(rows).toHaveCount(1);
  await expect(panel).not.toContainText('first-only@example.com');
  await expect(panel).toContainText(/1 member\b/i);
  await expect(panel.getByRole('heading', { name: 'Members', exact: true })).toBeFocused();
  expect(reads).toBe(2);
});

test('a late workspace detail response keeps the switcher on the visible member list', async ({
  ownerPage: page,
  owner,
}) => {
  const { defaultWorkspace: first, secondWorkspace: second } = owner;
  const trigger = page.getByTestId('org-scope-switcher-trigger');
  let release!: () => void;
  const delayed = new Promise<void>((resolve) => {
    release = resolve;
  });
  let started = false;
  const firstPath = `**/api/organizations/${first.extid}`;
  await page.route(firstPath, async (route) => {
    const response = await route.fetch();
    started = true;
    await delayed;
    await route.fulfill({ response });
  });
  await page.goto(`/org/${first.extid}/members`, { waitUntil: 'domcontentloaded' });
  await expect.poll(() => started).toBe(true);
  await trigger.click();
  await page.getByTestId(`org-menu-item-${second.extid}`).click();
  await expect(page.getByRole('heading', { level: 1, name: second.name })).toBeVisible();
  const members = page.getByTestId('org-section-members');
  await expect(members.locator('tbody tr')).toHaveCount(1);
  await expect(trigger).toHaveAttribute('title', second.name);
  const completed = page.waitForResponse(firstPath);
  release();
  await (await completed).finished();
  await page.evaluate(
    () =>
      new Promise<void>((resolve) =>
        requestAnimationFrame(() => requestAnimationFrame(() => resolve()))
      )
  );
  await expect(trigger).toHaveAttribute('title', second.name);
});
