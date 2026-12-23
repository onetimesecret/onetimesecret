// The shared lane account has only one workspace, so Profile hides this row.
import { expect, test } from '../support/workspaces';

test('Profile keeps the saved default and retry control in reach on a narrow screen', async ({
  ownerPage: page,
  owner,
}) => {
  await page.setViewportSize({ width: 320, height: 640 });
  await page.goto('/account/settings/profile/preferences');
  const row = page.getByTestId('default-workspace-setting');
  const select = page.getByTestId('default-workspace-select');
  const save = page.getByTestId('default-workspace-save');

  await expect(select).toHaveValue(owner.defaultWorkspace.objid);
  // Measure before an action can scroll the button into view.
  await expect.poll(() => row.evaluate((el) => el.scrollWidth - el.clientWidth)).toBe(0);

  // Other Profile actions can widen the page even when the workspace row fits.
  await expect.poll(() => page.evaluate(() => document.documentElement.scrollWidth)).toBe(320);

  await page.route('**/api/account/update-default-organization', (route) =>
    route.fulfill({ status: 500, json: { message: 'Save unavailable' } })
  );
  await select.selectOption(owner.secondWorkspace.objid);
  await save.click();

  await expect(page.getByText(/could not make .* your default workspace/i)).toBeVisible();
  await expect(select).toHaveValue(owner.secondWorkspace.objid);
  await expect(
    row.locator('p').getByText(owner.defaultWorkspace.name, { exact: true })
  ).toBeVisible();
  await expect(select).toHaveAccessibleDescription(/Default Workspace/);
  await expect(save).toBeEnabled();
  await expect(save).toBeInViewport({ ratio: 1 });
});
