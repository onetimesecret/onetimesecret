// e2e/full/domain-recheck.spec.ts
import { expect, test, type BrowserContext, type Locator } from '@playwright/test';
import {
  createCanonicalCustomDomain,
  createV3WireCustomDomain,
} from '../../src/tests/schemas/shapes/fixtures/custom-domain.fixtures';
import { closeContexts, createOrganization, signUpAndSignIn } from '../support/members';

// A viewport intersection alone misses the sticky header and fixed navigation.
async function expectUncovered(locator: Locator) {
  await expect
    .poll(() =>
      locator.evaluate((el) => {
        const { x, top, bottom, width } = el.getBoundingClientRect();
        return [top + 2, bottom - 2].every((y) =>
          el.contains(document.elementFromPoint(x + width / 2, y))
        );
      })
    )
    .toBe(true);
}

test('retry a failed domain check with Enter on a short screen', async ({ browser }) => {
  const opened: BrowserContext[] = [];
  let release!: () => void;
  const pending = new Promise<void>((resolve) => {
    release = resolve;
  });
  try {
    const { page } = await signUpAndSignIn(browser, opened, 'domain-recheck');
    const org = await createOrganization(page, 'Test workspace');
    const domain = createV3WireCustomDomain(
      createCanonicalCustomDomain({
        verified: false,
        brand: null,
        vhost: { last_monitored_unix: new Date('2026-01-01T00:00:00Z') },
      })
    );
    const path = `/org/${org.extid}/domains/${domain.extid}/verify`;
    await page.setViewportSize({ width: 568, height: 320 });

    // The full suite can run on a passthrough install. Enable the written
    // verification steps only in this document and simulate all DNS checks.
    await page.addInitScript((pathname) => {
      if (location.pathname !== pathname) return;
      type Bootstrap = { domains?: { validation_strategy?: string } };
      let bootstrap: Bootstrap | true;
      Object.defineProperty(window, '__BOOTSTRAP_ME__', {
        configurable: true,
        get: () => bootstrap,
        set: (value: Bootstrap | true) => {
          if (value !== true) {
            value.domains = { ...value.domains, validation_strategy: 'caddy_on_demand' };
          }
          bootstrap = value;
        },
      });
    }, path);

    const api = `**/api/domains/${domain.extid}`;
    let checks = 0;
    await page.route(api, (route) => route.fulfill({ json: { record: domain, details: {} } }));
    await page.route(`${api}/verify`, async (route) => {
      expect(route.request().method()).toBe('POST');
      if (++checks === 1) {
        await pending;
        return route.fulfill({ status: 422, json: { error: 'Please check again.' } });
      }
      return route.fulfill({ json: { record: domain, details: { dns_outcome: 'failed' } } });
    });

    await page.goto(path);
    const verify = page.getByRole('button', { name: 'Verify Domain', exact: true });
    await expect(verify).toBeEnabled();
    await verify.press('Enter');
    const busy = page.getByTestId('verify-domain-details-button');
    await expect(busy).toHaveAttribute('aria-busy', 'true');
    await expect(busy).toBeDisabled();
    await expect(busy).toBeFocused();
    await expectUncovered(busy);
    await page.keyboard.press('Enter');
    release();

    const error = page.getByRole('listitem').filter({ hasText: 'Please check again.' });
    await expect(error).toBeVisible();
    await expectUncovered(error);
    await expectUncovered(verify);
    await expect(verify).toBeFocused();
    await expect(verify).toHaveAccessibleDescription(/Please check again/);
    expect(checks).toBe(1);

    await page.keyboard.press('Enter');
    const outcome = page.getByTestId('verify-outcome-alert');
    await expect(outcome).toContainText('expected TXT record');
    await expect(error).toHaveCount(0);
    await expect(verify).toBeFocused();
    await expect(verify).toHaveAccessibleDescription(/expected TXT record/);
    await expectUncovered(outcome);
    await expectUncovered(verify);
    expect(checks).toBe(2);
  } finally {
    release();
    await closeContexts(opened);
  }
});
