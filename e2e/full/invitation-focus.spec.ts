// e2e/full/invitation-focus.spec.ts
import { randomUUID } from 'node:crypto';
import { expect, test, type BrowserContext } from '@playwright/test';
import { closeContexts, createOwnerWithOrg } from '../support/members';

test('opening and cancelling an invitation keeps keyboard focus in Members', async ({
  browser,
}) => {
  const opened: BrowserContext[] = [];
  try {
    const {
      owner: { page },
    } = await createOwnerWithOrg(browser, opened, 'invite-cancel');
    const invite = page.getByRole('button', { name: /invite member/i });
    await invite.press('Enter');
    await expect(page.locator('#invite-email')).toBeFocused();
    await page.getByRole('button', { name: /^cancel$/i }).press('Enter');
    await expect(invite).toBeFocused();
  } finally {
    await closeContexts(opened);
  }
});

test('a refused invitation can be corrected and retried by keyboard on a short screen', async ({
  browser,
}) => {
  const opened: BrowserContext[] = [];
  try {
    const {
      owner: { page },
      orgExtid,
    } = await createOwnerWithOrg(browser, opened, 'invite-retry');
    await page.setViewportSize({ width: 320, height: 480 });
    const invite = page.getByRole('button', { name: /invite member/i });
    const email = page.locator('#invite-email');
    const role = page.locator('#invite-role');
    const attempts: Array<{ email: string; role: string }> = [];
    await page.route('**/api/organizations/*/invitations', async (route) => {
      if (route.request().method() !== 'POST') return route.continue();
      const payload = route.request().postDataJSON();
      attempts.push({ email: payload.email, role: payload.role });
      if (attempts.length === 1) {
        return route.fulfill({ status: 422, json: { error: 'Check the address.' } });
      }

      const now = Math.floor(Date.now() / 1000);
      return route.fulfill({
        status: 201,
        json: {
          record: {
            id: randomUUID(),
            organization_id: orgExtid,
            email: payload.email,
            role: payload.role,
            status: 'pending',
            invited_by: randomUUID(),
            invited_at: now,
            expires_at: now + 86400,
            resend_count: 0,
          },
        },
      });
    });

    await invite.press('Enter');
    await email.fill('first@example.test');
    await role.selectOption('admin');
    const send = page.getByRole('button', { name: /send invit/i });
    await send.press('Enter');
    await expect(page.locator('#invite-error')).toHaveRole('alert');
    await expect(send).toBeEnabled();
    await expect(email).toHaveAccessibleDescription(/Check the address\./);
    await expect(email).toBeFocused();
    await expect(email).toBeInViewport({ ratio: 1 });
    await expect(email).toHaveValue('first@example.test');
    await expect(role).toHaveValue('admin');

    await email.fill('retry@example.test');
    await page.keyboard.press('Enter');
    await expect(invite).toBeFocused();
    expect(attempts).toEqual([
      { email: 'first@example.test', role: 'admin' },
      { email: 'retry@example.test', role: 'admin' },
    ]);
  } finally {
    await closeContexts(opened);
  }
});

test('a late invitation error keeps a newly focused role selector visible', async ({ browser }) => {
  const opened: BrowserContext[] = [];
  try {
    const {
      owner: { page },
    } = await createOwnerWithOrg(browser, opened, 'invite-role');
    await page.setViewportSize({ width: 320, height: 480 });
    await page.getByRole('button', { name: /invite member/i }).press('Enter');
    const email = page.locator('#invite-email');
    const role = page.locator('#invite-role');
    await email.fill('first@example.test');

    await page.route('**/api/organizations/*/invitations', async (route) => {
      if (route.request().method() !== 'POST') return route.continue();
      // Move away from Send before the server answers.
      await role.focus();
      return route.fulfill({ status: 422, json: { error: 'Check the address.' } });
    });
    await page.getByRole('button', { name: /send invit/i }).press('Enter');
    await expect(page.locator('#invite-error')).toContainText('Check the address.');
    await expect(role).toBeFocused();
    await expect(role).toBeInViewport({ ratio: 1 });
  } finally {
    await closeContexts(opened);
  }
});
