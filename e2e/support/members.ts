// e2e/support/members.ts
//
// Throwaway accounts and organization memberships for the e2e/full/ suites.
//
// The full lane provisions one account (TEST_USER_*, signed up by
// e2e/global.setup.ts) that owns exactly one default workspace and is its
// only member. Tests that need a second member, an admin, or an invitee with
// an existing account build those people here instead: the lane creates
// accounts that can sign in without verifying their email
// (AUTH_VERIFY_ACCOUNT_ENABLED=false) and turns off the per-IP signup limiter
// (CREATE_ACCOUNT_RATE_LIMIT_ENABLED=false), so a test can sign up as many
// throwaway accounts as it needs and join them to an org through the real
// invitation flow. Mailpit receives the links for the test invitees.
// A throwaway owner can also be given more organizations
// (createOrganization) for tests that need several workspaces.
//
// Every account made here is new, so the shared storageState owner's org
// never gains a member and its account never joins a second org. Suites that
// assert the lane's solo-owner state (scope switcher visibility, member
// counts) stay valid.
//
// Invitations have a budget the signup limiter setting does not lift.
// InviteTokenRateLimiter (lib/onetime/security/invite_token_rate_limiter.rb)
// counts the three token endpoints that need no session: GET
// /api/invite/:token (every invite page load), POST .../signup and POST
// .../decline (show_invite.rb, signup_and_accept.rb, decline_invite.rb).
// POST .../accept needs a session and is not counted. The limit is 100 calls
// per masked client IP (the IPPrivacyMiddleware value; every request in a
// run comes from one address, so the whole run shares one counter), in a
// window that restarts on every call. The 100th call sets a 20 minute
// lockout, and every later call gets 429 "Too many invite requests". The
// limiter is off only under RACK_ENV=test and has no setting of its own.
// Both e2e.yml lanes run RACK_ENV=production, so it is on in CI. It guards
// invitation tokens against guessing, so the lanes leave it on.
//
// A clean full/ run makes about 52 counted calls (39 page loads, 10 signups,
// 3 declines). CI retries a failed test up to twice, so a run with several
// failing invite tests can reach 100, and the 429s then hide the first
// failure. Add invitation round trips sparingly; share a fixture where tests
// only read.

import { expect, type Browser, type BrowserContext, type Page } from '@playwright/test';
import { randomBytes } from 'node:crypto';

import { FRESH_CONTEXT, signIn, waitForAppReady } from './auth-journey';
import { extractLinks, waitForMessage } from './mailpit';
import { getFirstOrganization } from './organizations';

export type InvitableRole = 'member' | 'admin';

export interface Account {
  email: string;
  password: string;
}

/** An account with a live, signed-in page in its own browser context. */
export interface SignedInAccount extends Account {
  context: BrowserContext;
  page: Page;
}

/** A unique address on a domain the app accepts for signup. */
export function uniqueTestEmail(prefix: string): string {
  return `${prefix}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}@test.onetimesecret.com`;
}

/** A password that satisfies the signup form's requirements. */
export function generatePassword(): string {
  return `Mbr-${randomBytes(6).toString('hex')}-Pw123!`;
}

/**
 * Open a browser context with no session and record it in `opened`, so the
 * caller's cleanup closes it even when a later step throws.
 *
 * `browser.newContext()` inherits the project's `use` options, including the
 * shared owner's storageState, so it must opt out explicitly.
 */
export async function openFreshContext(
  browser: Browser,
  opened: BrowserContext[]
): Promise<BrowserContext> {
  const context = await browser.newContext(FRESH_CONTEXT);
  opened.push(context);
  return context;
}

/** Close every context in `opened` and empty the list. */
export async function closeContexts(opened: BrowserContext[]): Promise<void> {
  const contexts = opened.splice(0, opened.length);
  await Promise.all(contexts.map((context) => context.close()));
}

/**
 * Register a password account through the signup form. Only valid on a page
 * without a session. The full E2E lane disables verification, so the product
 * flow must leave the page on /signin, still signed out.
 */
export async function signUpAccount(page: Page, email: string, password: string): Promise<void> {
  await page.goto('/signup');
  await expect(page.getByTestId('signup-form')).toBeVisible();
  await page.getByTestId('signup-email-input').fill(email);
  await page.getByTestId('signup-password-input').fill(password);
  await page.getByTestId('signup-terms-checkbox').check();
  await page.getByTestId('signup-submit').click();

  await expect(page).toHaveURL(/\/signin/, { timeout: 15_000 });
  const signinForm = page.getByTestId('signin-form');
  const passwordTab = page.getByRole('tab', { name: /password/i });
  await expect(signinForm.or(passwordTab).first()).toBeVisible();
}

/**
 * Sign in with a password from /signin and wait until the app leaves it.
 * Only valid on a page without a session: a signed-in visitor to /signin is
 * redirected away before the form renders.
 */
export async function signInWithPassword(
  page: Page,
  email: string,
  password: string
): Promise<void> {
  await page.goto('/signin');
  await waitForAppReady(page);
  await signIn(page, email, password);
  await page.waitForURL((url) => !url.pathname.startsWith('/signin'), { timeout: 30_000 });
}

/**
 * Sign the shared lane account in: the TEST_USER_* account that
 * e2e/global.setup.ts signs up and saves as the full project's storageState.
 * For a second session of that account in a context from openFreshContext;
 * the default `page` fixture is already signed in as it.
 */
export async function signInAsTestUser(page: Page): Promise<void> {
  const email = process.env.TEST_USER_EMAIL ?? '';
  const password = process.env.TEST_USER_PASSWORD ?? '';
  expect(email, 'TEST_USER_EMAIL is set').not.toBe('');
  expect(password, 'TEST_USER_PASSWORD is set').not.toBe('');
  await signInWithPassword(page, email, password);
}

/**
 * Sign up a throwaway account in its own context and sign it in. The account
 * owns its default workspace, so it can invite members.
 */
export async function signUpAndSignIn(
  browser: Browser,
  opened: BrowserContext[],
  prefix: string
): Promise<SignedInAccount> {
  const context = await openFreshContext(browser, opened);
  const page = await context.newPage();
  const email = uniqueTestEmail(prefix);
  const password = generatePassword();

  await signUpAccount(page, email, password);
  await signIn(page, email, password);
  await page.waitForURL((url) => !url.pathname.startsWith('/signin'), { timeout: 30_000 });

  return { email, password, context, page };
}

/**
 * Open the org's Members tab and wait for its panel. Needs an owner or admin
 * session: /org/:extid requires the admin role on that org.
 */
export async function openMembersTab(page: Page, orgExtid: string): Promise<void> {
  await page.goto(`/org/${orgExtid}/members`);
  await expect(page.getByTestId('org-section-members')).toBeVisible();
}

/**
 * Open the Members tab of the page account's first organization and return
 * that organization's extid. The account must own an organization: /orgs,
 * where getFirstOrganization reads it, is owner-only.
 */
export async function openFirstOrgMembersTab(page: Page): Promise<string> {
  const { extid } = await getFirstOrganization(page);
  await openMembersTab(page, extid);
  return extid;
}

/**
 * Send an invitation through the Members tab form and wait for the server to
 * accept it. The page must already be on the Members tab.
 *
 * Waits on the POST response, not on the "Invitation sent" alert: the alert
 * from an earlier invitation on the same page is still showing, so it would
 * pass before this request finishes.
 */
export async function inviteMember(
  page: Page,
  email: string,
  role: InvitableRole = 'member'
): Promise<void> {
  await page.getByRole('button', { name: /invite member/i }).click();
  await page.locator('#invite-email').fill(email);
  await page.locator('#invite-role').selectOption(role);

  const created = page.waitForResponse(
    (response) =>
      response.request().method() === 'POST' &&
      /^\/api\/organizations\/[^/]+\/invitations$/.test(new URL(response.url()).pathname)
  );
  await page.getByRole('button', { name: /send invit/i }).click();
  const response = await created;
  expect(response.ok(), `invite ${email}: HTTP ${response.status()}`).toBe(true);

  await expect(page.getByText(/invitation sent/i)).toBeVisible();
}

/** Check the management record, then follow the invitee's test email. */
export async function invitationToken(
  page: Page,
  orgExtid: string,
  email: string
): Promise<string> {
  const response = await page.request.get(`/api/organizations/${orgExtid}/invitations`);
  expect(response.ok(), `GET invitations for ${orgExtid}`).toBe(true);
  const data = await response.json();
  const invitation = data.records?.find((inv: { email: string }) => inv.email === email);
  expect(invitation?.id, `a pending invitation for ${email} in ${orgExtid}`).toBeTruthy();
  expect(invitation).not.toHaveProperty('token');

  const message = await waitForMessage(email);
  const [link] = extractLinks(message, '/invite/');
  if (!link) throw new Error('Expected an invitation link in the test email');
  const match = new URL(link).pathname.match(/^\/invite\/([^/]+)\/?$/);
  if (!match) throw new Error('Unexpected invitation link path in the test email');
  return match[1];
}

/**
 * Fill and submit the invite page's inline signup form (signup_required
 * state). The email field is bound to the invited address.
 */
export async function submitInviteSignup(page: Page, password: string): Promise<void> {
  await page.getByTestId('invite-signup-password-input').fill(password);
  await page.getByTestId('invite-signup-confirm-password-input').fill(password);
  await page.getByTestId('invite-signup-terms-checkbox').check();
  await page.getByTestId('invite-signup-submit').click();
}

/**
 * Accept from the invite page's direct_accept state and wait for the join to
 * finish. Afterwards the view sends the invitee where their new role lets
 * them go (#4566): an admin to the joined org's page, a member to /dashboard.
 * The role is the caller's, so only assert that one of those two is reached.
 */
export async function acceptInvitationDirectly(page: Page): Promise<void> {
  await expect(page.getByTestId('invite-direct-accept')).toBeVisible({ timeout: 15_000 });
  await page.getByTestId('accept-invitation-btn').click();
  await expect(page.getByTestId('invite-accepted')).toContainText(
    'Invitation accepted successfully'
  );
  await expect(page).toHaveURL(/\/(dashboard|org\/)/, { timeout: 10_000 });
}

/** Assert through the members API that `email` is a member with `role`. */
export async function expectMember(
  page: Page,
  orgExtid: string,
  email: string,
  role: InvitableRole | 'owner' = 'member'
): Promise<void> {
  const response = await page.request.get(`/api/organizations/${orgExtid}/members`);
  expect(response.ok(), `GET members for ${orgExtid}`).toBe(true);
  const data = await response.json();
  const member = data.records?.find((m: { email: string }) => m.email === email);
  expect(member, `${email} is a member of ${orgExtid}`).toBeTruthy();
  expect(member.role, `${email}'s role in ${orgExtid}`).toBe(role);
}

/**
 * Join a brand-new account to the owner's org with `role`: the owner invites
 * a fresh address, the invitee signs up inline on the invite page (in its own
 * context) and accepts. Returns the invitee, signed in. The owner's page must
 * be on the org's Members tab.
 */
export async function addMember(
  browser: Browser,
  opened: BrowserContext[],
  ownerPage: Page,
  orgExtid: string,
  role: InvitableRole,
  prefix: string
): Promise<SignedInAccount> {
  const email = uniqueTestEmail(prefix);
  const password = generatePassword();

  await inviteMember(ownerPage, email, role);
  const token = await invitationToken(ownerPage, orgExtid, email);

  const context = await openFreshContext(browser, opened);
  const page = await context.newPage();
  await page.goto(`/invite/${token}`);
  await expect(page.getByTestId('invite-signup-required')).toBeVisible();
  await expect(page.getByTestId('invite-signup-email-input')).toHaveValue(email);
  await submitInviteSignup(page, password);
  await acceptInvitationDirectly(page);

  await expectMember(ownerPage, orgExtid, email, role);
  return { email, password, context, page };
}

/**
 * A throwaway owner signed in on its own default workspace, with the Members
 * tab open. Starting point for tests that add members.
 */
export async function createOwnerWithOrg(
  browser: Browser,
  opened: BrowserContext[],
  prefix: string
): Promise<{ owner: SignedInAccount; orgExtid: string }> {
  const owner = await signUpAndSignIn(browser, opened, prefix);
  const orgExtid = await openFirstOrgMembersTab(owner.page);
  return { owner, orgExtid };
}

/**
 * JSON + CSRF headers for a state-changing API call made with the page's
 * session. The CSRF token (shrimp) comes from /bootstrap/me.
 */
export async function apiHeaders(page: Page): Promise<Record<string, string>> {
  const response = await page.request.get('/bootstrap/me');
  expect(response.ok(), 'GET /bootstrap/me').toBe(true);
  const { shrimp } = (await response.json()) as { shrimp?: string };
  expect(shrimp, '/bootstrap/me carries a CSRF token').toBeTruthy();
  return {
    Accept: 'application/json',
    'Content-Type': 'application/json',
    'X-CSRF-Token': shrimp as string,
  };
}

/** An organization as the organizations API returns it. */
export interface CreatedOrganization {
  extid: string;
  objid: string;
  name: string;
}

/**
 * Create another organization (a "workspace" in the UI) owned by the page's
 * account, through the same API the Workspaces page uses. With billing
 * disabled the organization quota is not enforced, so any account can own
 * several. Never call this with the shared storageState owner's page: the
 * suites that assert its solo default workspace would break.
 */
export async function createOrganization(
  page: Page,
  displayName: string
): Promise<CreatedOrganization> {
  const response = await page.request.post('/api/organizations', {
    headers: await apiHeaders(page),
    data: { display_name: displayName },
  });
  expect(response.ok(), `create organization "${displayName}": HTTP ${response.status()}`).toBe(
    true
  );
  const { record } = (await response.json()) as {
    record?: { extid?: string; objid?: string; display_name?: string };
  };
  expect(record?.extid, 'the created organization has an extid').toBeTruthy();
  expect(record?.objid, 'the created organization has an objid').toBeTruthy();
  expect(record?.display_name).toBe(displayName);
  return {
    extid: record!.extid as string,
    objid: record!.objid as string,
    name: displayName,
  };
}
