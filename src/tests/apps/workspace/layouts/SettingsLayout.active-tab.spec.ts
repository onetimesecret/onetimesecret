// src/tests/apps/workspace/layouts/SettingsLayout.active-tab.spec.ts

import { mount, type VueWrapper } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { defineComponent, h, nextTick, reactive } from 'vue';
import { setupTestPinia } from '@/tests/setup';
import { createTestI18n } from '@tests/setup';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import SettingsLayout from '@/apps/workspace/layouts/SettingsLayout.vue';
import { applyBootstrap, authenticatedBootstrap } from '@/tests/fixtures/bootstrap.fixture';

// Reactive, like the router's current route, so a test can navigate after
// mount. Read lazily by the mock, after this module has run.
const route = reactive({ path: '/account/settings/profile' });
vi.mock('vue-router', () => ({
  useRoute: () => route,
}));

// Forwards every fallthrough attr (aria-current included) to the <a>, the way
// the real RouterLink's root element receives them.
const RouterLinkStub = defineComponent({
  name: 'RouterLink',
  inheritAttrs: false,
  props: { to: { type: String, required: true } },
  setup(props, { slots, attrs }) {
    return () => h('a', { ...attrs, href: props.to, 'data-tab-to': props.to }, slots.default?.());
  },
});

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: defineComponent({
    name: 'OIcon',
    props: ['collection', 'name'],
    template: '<span class="o-icon" />',
  }),
}));

const i18n = createTestI18n();

async function mountAt(path: string, slot?: () => unknown): Promise<VueWrapper> {
  route.path = path;
  await setupTestPinia();
  const store = useBootstrapStore();
  applyBootstrap(store, authenticatedBootstrap, {
    authentication: { ...authenticatedBootstrap.authentication, mode: 'full' },
    has_password: true,
  });
  const wrapper = mount(SettingsLayout, {
    global: { plugins: [i18n], stubs: { RouterLink: RouterLinkStub } },
    slots: slot ? { default: slot } : {},
  });
  await nextTick();
  return wrapper;
}

function currentTabs(wrapper: VueWrapper): string[] {
  return wrapper
    .get('nav[aria-label="Settings navigation"]')
    .findAll('a[aria-current="page"]')
    .map((a) => a.attributes('data-tab-to') ?? '');
}

describe('SettingsLayout — active tab is marked aria-current="page"', () => {
  let wrapper: VueWrapper | null = null;

  afterEach(() => {
    wrapper?.unmount();
    wrapper = null;
  });

  it.each(['/account', '/account/settings/profile/preferences'])(
    'links to Privacy and Notifications from %s without duplicating panel actions',
    async (path) => {
      wrapper = await mountAt(path);

      expect(currentTabs(wrapper)).toEqual(['/account/settings/profile']);
      const profile = wrapper.get('nav[aria-label="web.settings.profile.title"]');
      expect(profile.findAll('a').map((a) => a.attributes('href'))).toEqual([
        '/account/settings/profile/preferences',
        '/account/settings/profile/privacy',
        '/account/settings/profile/notifications',
      ]);
      expect(profile.get('[aria-current="page"]').attributes('href')).toBe(
        '/account/settings/profile/preferences'
      );
    }
  );

  it('moves the current page between Profile links and drops them on Security', async () => {
    wrapper = await mountAt('/account/settings/profile/notifications');
    const profile = wrapper.get('nav[aria-label="web.settings.profile.title"]');
    expect(profile.get('[aria-current="page"]').text()).toBe('web.settings.notifications.title');

    route.path = '/account/settings/profile/privacy';
    await nextTick();
    expect(profile.findAll('[aria-current="page"]').map((a) => a.text())).toEqual([
      'web.settings.privacy.title',
    ]);

    route.path = '/account/settings/security';
    await nextTick();
    expect(wrapper.findAll('nav')).toHaveLength(1);
  });

  it('only shows Region pages while the parent tab is visible', async () => {
    wrapper = await mountAt('/account/region/current');
    const store = useBootstrapStore();
    const org = { objid: 'one', extid: 'org1', display_name: 'Example', is_default: true };
    store.update({ organization: { ...org, current_user_role: 'owner' } });
    await nextTick();

    const region = wrapper.get('nav[aria-label="web.account.region"]');
    expect(region.findAll('a').map((a) => a.attributes('href'))).toEqual([
      '/account/region/current',
      '/account/region/available',
      '/account/region/why',
    ]);
    expect(region.get('[aria-current="page"]').text()).toBe('web.regions.your_region');

    store.update({ organization: { ...org, current_user_role: 'member' } });
    await nextTick();
    expect(wrapper.find('a[href^="/account/region"]').exists()).toBe(false);
  });

  it('marks the Profile tab on its redirect target /profile/preferences', async () => {
    wrapper = await mountAt('/account/settings/profile/preferences');
    expect(currentTabs(wrapper)).toEqual(['/account/settings/profile']);
  });

  it('marks the Security tab on a Security child page', async () => {
    wrapper = await mountAt('/account/settings/security/password');
    expect(currentTabs(wrapper)).toEqual(['/account/settings/security']);
  });

  it('marks exactly one tab on an exact tab route', async () => {
    wrapper = await mountAt('/account/settings/api');
    expect(currentTabs(wrapper)).toEqual(['/account/settings/api']);
  });

  it('moves the mark when the route changes under the mounted layout', async () => {
    wrapper = await mountAt('/account/settings/profile/preferences');
    const layout = wrapper.element;

    route.path = '/account/settings/security/password';
    await nextTick();

    expect(wrapper.element).toBe(layout);
    expect(currentTabs(wrapper)).toEqual(['/account/settings/security']);
  });

  it('scrolls only as far as the current tab when the layout stays mounted', async () => {
    wrapper = await mountAt('/account/settings/profile/preferences');
    const bar = wrapper.get('nav[aria-label="Settings navigation"]').element;
    const profile = wrapper.get('a[href="/account/settings/profile"]').element;
    const api = wrapper.get('a[href="/account/settings/api"]').element;
    vi.spyOn(bar, 'getBoundingClientRect').mockReturnValue(new DOMRect(32, 0, 296, 48));
    vi.spyOn(api, 'getBoundingClientRect').mockReturnValue(new DOMRect(270, 0, 100, 48));
    vi.spyOn(profile, 'getBoundingClientRect').mockReturnValue(new DOMRect(-10, 0, 100, 48));

    route.path = '/account/settings/api';
    await nextTick();
    expect(bar.scrollLeft).toBe(42);

    route.path = '/account/settings/profile/preferences';
    await nextTick();
    expect(bar.scrollLeft).toBe(0);
  });

  it.each([
    ['ltr', 100, 68],
    ['rtl', -140, -68],
  ] as const)('keeps the start of an oversized %s tab visible', async (direction, left, offset) => {
    wrapper = await mountAt('/account/settings/profile/preferences');
    const bar = wrapper.get<HTMLElement>('nav[aria-label="Settings navigation"]').element;
    const api = wrapper.get('a[href="/account/settings/api"]').element;
    bar.style.direction = direction;
    vi.spyOn(bar, 'getBoundingClientRect').mockReturnValue(new DOMRect(32, 0, 296, 48));
    vi.spyOn(api, 'getBoundingClientRect').mockReturnValue(new DOMRect(left, 0, 400, 48));

    route.path = '/account/settings/api';
    await nextTick();
    expect(bar.scrollLeft).toBe(offset);
  });

  it('marks no tab on a route outside every tab', async () => {
    wrapper = await mountAt('/account/settings');
    expect(currentTabs(wrapper)).toEqual([]);
  });
});

describe('SettingsLayout — page frame', () => {
  let wrapper: VueWrapper | null = null;

  afterEach(() => {
    wrapper?.unmount();
    wrapper = null;
  });

  it('renders the page in its content area, after the tab navigation', async () => {
    wrapper = await mountAt('/account/settings/api', () =>
      h('form', { 'data-testid': 'settings-page' }, 'API settings')
    );

    const nav = wrapper.find('nav[aria-label="Settings navigation"]');
    const page = wrapper.find('[data-testid="settings-page"]');
    expect(page.text()).toBe('API settings');
    expect(nav.element.contains(page.element)).toBe(false);
    expect(
      nav.element.compareDocumentPosition(page.element) & Node.DOCUMENT_POSITION_FOLLOWING
    ).toBeTruthy();
  });

  it('keeps all settings links in labelled navigation landmarks', async () => {
    wrapper = await mountAt('/account/settings/profile');

    const nav = wrapper.find('nav[aria-label="Settings navigation"]');
    const tabLinks = nav.findAll('a[data-tab-to]').map((a) => a.attributes('data-tab-to'));
    expect(tabLinks).toContain('/account/settings/profile');
    expect(tabLinks.length).toBeGreaterThan(1);

    // Only the dashboard link sits outside the navigation landmarks.
    const otherLinks = wrapper
      .findAll('a[data-tab-to]')
      .filter((a) => !a.element.closest('nav[aria-label]'))
      .map((a) => a.attributes('data-tab-to'));
    expect(otherLinks).toEqual(['/']);
  });

  it('titles the page with a single h1 and links back to the dashboard', async () => {
    wrapper = await mountAt('/account/settings/profile');

    const headings = wrapper.findAll('h1');
    expect(headings).toHaveLength(1);
    expect(headings[0].text()).toBe('web.TITLES.account');
    const back = wrapper.find('a[href="/"]');
    expect(back.text()).toBe('web.settings.back_to_dashboard');
  });
});
