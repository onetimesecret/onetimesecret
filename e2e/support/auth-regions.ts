// e2e/support/auth-regions.ts

import type { Page } from '@playwright/test';

// Exercise the regional UI even when the test deployment has regions disabled.
export async function configureAuthRegions(page: Page, magicLinks = true) {
  await page.route(/\/(signin|forgot|help)$/, async (route) => {
    const response = await route.fetch();
    const body = (await response.text()).replace(
      /(<script[^>]*data-window="__BOOTSTRAP_ME__"[^>]*>)([\s\S]*?)(<\/script>)/,
      (_, open, data, close) => {
        const bootstrap = JSON.parse(data);
        bootstrap.regions_enabled = true;
        bootstrap.regions = {
          enabled: true,
          current_jurisdiction: 'US',
          jurisdictions: ['CA', 'US', 'EU'].map((identifier) => ({
            identifier,
            domain: identifier.toLowerCase() + '.example.com',
            display_name_i18n_key: `web.regions.jurisdictions.${identifier.toLowerCase()}.name`,
          })),
        };
        Object.assign(bootstrap.features, {
          email_auth: magicLinks,
          magic_links: magicLinks,
          webauthn: false,
        });
        return open + JSON.stringify(bootstrap) + close;
      }
    );
    await route.fulfill({ response, body });
  });
}
