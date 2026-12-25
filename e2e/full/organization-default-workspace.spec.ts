// e2e/full/organization-default-workspace.spec.ts

import { expect, test } from '../support/workspaces';

test('Make default keeps keyboard focus for retry after a refusal and a superseded save', async ({
  ownerPage: page,
  owner,
}) => {
  await page.goto('/orgs');
  const original = page.getByTestId(`org-default-badge-${owner.defaultWorkspace.extid}`);
  const action = page.getByTestId(`org-make-default-${owner.secondWorkspace.extid}`);
  await expect(original).toBeVisible();

  let attempts = 0;
  await page.route('**/api/account/update-default-organization', (route) => {
    attempts++;
    if (attempts === 1) {
      return route.fulfill({ status: 422, json: { message: 'Invalid organization' } });
    }
    // Accept the retry without changing the shared fixture. The real list
    // then shows the original default, as if another session changed it back.
    return route.fulfill({ json: { organization_id: owner.secondWorkspace.objid } });
  });

  await action.focus();
  await page.keyboard.press('Enter');
  await expect(page.getByText(/could not make .* your default workspace/i)).toBeVisible();
  await expect(action).toBeFocused();
  await expect(action).toBeEnabled();

  const refresh = page.waitForResponse('**/api/organizations');
  await page.keyboard.press('Enter');
  await refresh;
  await expect(action).toHaveAttribute('aria-busy', 'false');
  await expect(original).toBeVisible();
  await expect(action).toBeFocused();
  await expect(action).toBeEnabled();
  await expect(page.getByText(/is now your default workspace/i)).toHaveCount(0);
  expect(attempts).toBe(2);
});
