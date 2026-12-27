import { expect, test } from '@playwright/test';
import {
  createV3WireSecret,
  createV3WireSecretDetails,
} from '../../src/tests/schemas/shapes/fixtures/secret.fixtures';

// The sender and recipient each handle a fresh one-time link.
test.use({ trace: 'off', video: 'off', screenshot: 'off' });

test('a denied copy keeps manual instructions on the phone screen', async ({ browser, page }) => {
  const content = Array.from({ length: 50 }, (_, line) => `Sample line ${line}`).join('\n');
  await page.goto('/');
  await page.getByTestId('secret-content-input').fill(content);
  await page.getByTestId('split-button-submit').click();
  const link = await page.getByTestId('receipt-secret-link').getByRole('textbox').inputValue();

  const recipient = await browser.newContext({
    viewport: { width: 320, height: 480 },
    isMobile: true,
    hasTouch: true,
  });
  try {
    // Deny clipboard writes in Chromium without replacing the clipboard API.
    await recipient.grantPermissions([], { origin: new URL(page.url()).origin });
    const phone = await recipient.newPage();
    let reveals = 0;
    phone.on('request', (request) => {
      if (request.method() === 'POST' && /\/secret\/[^/]+\/reveal$/.test(request.url())) reveals++;
    });
    await phone.goto(new URL(new URL(link).pathname, page.url()).href);
    await phone.getByTestId('secret-reveal-submit').tap();
    const copy = phone.getByRole('button', { name: /copy to clipboard/i });
    await expect(copy).toBeVisible();

    // Stop scrolling as soon as the button fits. Automatic centering would
    // leave space for the error and hide the regression.
    await copy.evaluate((button) => button.scrollIntoView({ block: 'end', behavior: 'instant' }));
    await copy.tap();
    const guidance = phone.getByRole('status').filter({ hasText: /copy the text manually/i });
    await expect(guidance).toBeInViewport({ ratio: 1 });

    const text = phone.getByTestId('secret-content');
    await text.tap();
    await expect(text).toHaveAccessibleDescription(await guidance.innerText());
    await text.press('ControlOrMeta+a');
    const complete = await text.evaluate(
      (field: HTMLTextAreaElement, expected) =>
        field.value.slice(field.selectionStart, field.selectionEnd) === expected,
      content
    );
    expect(complete).toBe(true);
    expect(reveals).toBe(1);
  } finally {
    await recipient.close();
  }
});

test('Source stays in view for manual Markdown copy with enlarged text', async ({ page }) => {
  // The reveal response controls presentation, even when the sender UI in
  // this lane has Markdown turned off.
  const record = { ...createV3WireSecret(), display_type: 'markdown' };
  const details = createV3WireSecretDetails();
  const content = `**${'a'.repeat(4096)}**`;
  let reveals = 0;
  const endpoint = `**/api/v3/{guest/,}secret/${record.identifier}`;
  await page.route(endpoint, (route) =>
    route.fulfill({ json: { record, details: { ...details, show_secret: false } } })
  );
  await page.route(`${endpoint}/reveal`, (route) => {
    reveals++;
    return route.fulfill({ json: { record: { ...record, secret_value: content }, details } });
  });

  await page.setViewportSize({ width: 320, height: 480 });
  await page.goto(`/secret/${record.identifier}`);
  await page.getByTestId('secret-reveal-submit').click();
  await expect(page.getByTestId('markdown-rendered')).toBeVisible();
  await page.evaluate(() => {
    document.documentElement.style.fontSize = '200%';
  });
  await page.context().grantPermissions([], { origin: new URL(page.url()).origin });
  await page.getByRole('button', { name: /copy to clipboard/i }).press('Enter');
  await expect(page.getByRole('status').filter({ hasText: /source/i })).toBeVisible();

  // Return to the left edge. Clicking first would pan to an offscreen button.
  const source = page.getByTestId('secret-markdown-view-source');
  await source.evaluate((button) => {
    button.scrollIntoView({ block: 'center', behavior: 'instant' });
    window.scrollTo({ left: 0, behavior: 'instant' });
  });
  await expect(source).toBeInViewport({ ratio: 1 });
  await source.press('Enter');
  await page.keyboard.press('Tab');
  const text = page.getByTestId('secret-content');
  await expect(text).toBeFocused();
  await page.keyboard.press('ControlOrMeta+a');
  const complete = await text.evaluate(
    (field: HTMLTextAreaElement, expected) =>
      field.value.slice(field.selectionStart, field.selectionEnd) === expected,
    content
  );
  expect(complete).toBe(true);
  expect(reveals).toBe(1);
});
