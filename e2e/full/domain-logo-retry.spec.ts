// e2e/full/domain-logo-retry.spec.ts

import { expect, test, type BrowserContext } from '@playwright/test';
import {
  createCanonicalCustomDomain,
  createV3WireCustomDomain,
} from '../../src/tests/schemas/shapes/fixtures/custom-domain.fixtures';
import { closeContexts, signUpAndSignIn } from '../support/members';
import { getFirstOrganization } from '../support/organizations';

test('a keyboard user can correct a refused logo upload on a short screen', async ({ browser }) => {
  const opened: BrowserContext[] = [];
  try {
    const { page } = await signUpAndSignIn(browser, opened, 'logo-retry');
    const org = await getFirstOrganization(page);
    const domain = createV3WireCustomDomain(
      createCanonicalCustomDomain({ brand: null, vhost: null })
    );
    const path = `/api/domains/${domain.extid}`;
    const png =
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';
    const gif = 'R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==';
    const original = { filename: 'original.png', content_type: 'image/png', encoded: png };
    const corrected = { filename: 'corrected.gif', content_type: 'image/gif', encoded: gif };

    // Use a real workspace with a simulated domain. No domain writes leave the browser.
    const uploads: (string | undefined)[] = [];
    await page.route(/\/api\/domains\b/, (route) => {
      const request = route.request();
      const pathname = new URL(request.url()).pathname;
      if (pathname === `${path}/logo` && request.method() === 'POST') {
        const body = request.postDataBuffer()?.toString('latin1');
        uploads.push(body?.match(/filename="([^"]+)"/)?.[1]);
        if (uploads.length === 1) {
          return route.fulfill({ status: 422, json: { error: 'Choose another image.' } });
        }
        return route.fulfill({ json: { record: corrected } });
      }
      if (request.method() !== 'GET') return route.abort();
      if (pathname === '/api/domains') {
        return route.fulfill({ json: { records: [domain], count: 1 } });
      }
      if (pathname === path) return route.fulfill({ json: { record: domain } });
      if (pathname === `${path}/logo`) return route.fulfill({ json: { record: original } });
      if (pathname === `${path}/brand` || pathname === `${path}/icon`) {
        return route.fulfill({ json: { record: {} } });
      }
      return route.abort();
    });

    await page.setViewportSize({ width: 568, height: 320 });
    await page.goto(`/org/${org.extid}/domains/${domain.extid}/brand`);
    const replace = page.getByRole('button', { name: 'Replace', exact: true });
    await replace.focus();
    await page.keyboard.press('Enter');
    const dialog = page.getByRole('dialog', { name: 'Domain logo' });
    const save = dialog.getByRole('button', { name: 'Save logo' });
    const picker = dialog.locator('input[type="file"]');
    const choose = async (image: typeof original) => {
      const selection = page.waitForEvent('filechooser', { timeout: 10000 });
      await expect(picker).toBeFocused();
      await page.keyboard.press('Enter');
      const chooser = await selection;
      await chooser.setFiles({
        name: image.filename,
        mimeType: image.content_type,
        buffer: Buffer.from(image.encoded, 'base64'),
      });
      await expect(dialog.locator('img')).toHaveAttribute(
        'src',
        `data:${image.content_type};base64,${image.encoded}`
      );
      await expect(save).toBeEnabled();
      await expect(dialog.locator('img')).toHaveJSProperty('naturalWidth', 1);
      await page.keyboard.press('Tab'); // Undo
      await page.keyboard.press('Tab');
      await expect(save).toBeFocused();
      await page.keyboard.press('Enter');
    };

    await dialog.getByRole('button', { name: 'Close' }).focus();
    await page.keyboard.press('Tab');
    await choose({ ...original, filename: 'first.png' });
    await expect(dialog.getByRole('alert')).toBeInViewport({ ratio: 1 });
    await expect(save).toBeFocused();
    await expect(save).toBeInViewport({ ratio: 1 });
    await page.keyboard.press('Shift+Tab');
    await page.keyboard.press('Shift+Tab');
    await choose(corrected);
    await expect(dialog).toHaveCount(0);
    const logos = page.getByAltText(corrected.filename);
    await expect(logos).toHaveCount(2); // Field thumbnail and recipient preview
    for (const logo of await logos.all()) {
      await expect(logo).toHaveAttribute('src', `data:image/gif;base64,${gif}`);
    }
    await expect(replace).toBeFocused();
    expect(uploads).toEqual(['first.png', corrected.filename]);
  } finally {
    await closeContexts(opened);
  }
});
