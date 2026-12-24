// A native email field can reject a Unicode domain before Vue sees submit,
// or replace it with the ASCII spelling before the form reads the value.
import { randomUUID } from 'node:crypto';
import { expect, test, type BrowserContext } from '@playwright/test';
import { closeContexts, signUpAndSignIn } from '../support/members';

test.use({ trace: 'off', video: 'off', screenshot: 'off' });

for (const action of ['conceal', 'generate']) {
  test(`${action} accepts the Unicode spelling of a listed recipient domain`, async ({
    browser,
  }) => {
    const opened: BrowserContext[] = [];
    try {
      const { page } = await signUpAndSignIn(browser, opened, 'recipient-domain');
      // A host policy local to this document, independent of the workspace plan.
      await page.addInitScript(() => {
        type Bootstrap = { secret_options?: { host_sharing_policy?: unknown } };
        let bootstrap: Bootstrap | true;
        Object.defineProperty(window, '__BOOTSTRAP_ME__', {
          configurable: true,
          get: () => bootstrap,
          set(value: Bootstrap | true) {
            if (value !== true && value?.secret_options) {
              value.secret_options.host_sharing_policy = {
                max_ttl: 604800,
                passphrase_required: false,
                recipient_email_mode: 'restricted',
                recipient_email_domains: ['xn--bcher-kva.example'],
              };
            }
            bootstrap = value;
          },
        });
      });

      // Stop at the request boundary. No secret or email should be created.
      const attempts: { action: string | undefined; recipient: string }[] = [];
      await page.route('**/secret/{conceal,generate}', async (route) => {
        const request = route.request();
        attempts.push({
          action: new URL(request.url()).pathname.split('/').pop(),
          recipient: request.postDataJSON().secret.recipient,
        });
        await route.fulfill({ status: 422, json: { message: 'Test submission' } });
      });
      await page.goto('/dashboard');
      await expect(page.getByText(/xn--bcher-kva\.example/)).toBeVisible();
      if (action === 'conceal') {
        await page.getByRole('textbox', { name: 'Secret content' }).fill(randomUUID());
      } else {
        await page.getByTestId('split-button-dropdown-toggle').click();
        await page.getByTestId('split-button-option-generate-password').click();
      }

      const input = page.locator('input[name="recipient[]"]');
      const submit = page.getByTestId('split-button-submit');
      await input.fill('Case+tag@mail.bücher.example');
      await submit.press('Enter');
      await expect(
        page.getByText('Recipient email is restricted by the organization')
      ).toBeVisible();
      expect(attempts).toEqual([]);

      const recipient = 'Case+tag@bücher.example';
      await input.fill(recipient);
      await submit.press('Enter');
      await expect.poll(() => attempts).toEqual([{ action, recipient }]);
    } finally {
      await closeContexts(opened);
    }
  });
}
