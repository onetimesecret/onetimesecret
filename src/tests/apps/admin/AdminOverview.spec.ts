// src/tests/apps/admin/AdminOverview.spec.ts

import { createPinia, setActivePinia } from 'pinia';
import { flushPromises, mount, RouterLinkStub, VueWrapper } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const mockApi = {
  get: vi.fn(),
  post: vi.fn(),
  delete: vi.fn(),
};
vi.mock('@/shared/composables/useApi', () => ({ useApi: () => mockApi }));

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: {
    name: 'OIcon',
    template: '<span class="o-icon" :data-name="name" />',
    props: ['collection', 'name', 'class', 'size', 'aria-label'],
  },
}));

import AdminOverview from '@/apps/admin/views/AdminOverview.vue';
import { createTestI18n } from '@tests/setup';

const i18n = createTestI18n();

const STATS_URL = '/api/colonel/stats';
const TRENDS_URL = '/api/colonel/trends';

function statsPayload() {
  return {
    shrimp: '',
    record: {},
    details: {
      counts: {
        customer_count: 1234,
        emails_sent: 55,
        receipt_count: 200,
        secret_count: 42,
        secrets_created: 9001,
        secrets_shared: 77,
        session_count: 17,
      },
    },
  };
}

function trendPoints(latestCount: number) {
  const points = [];
  for (let i = 0; i < 30; i++) {
    const day = new Date(Date.UTC(2026, 5, 9 + i)); // 2026-06-09 … 2026-07-08
    points.push({
      date: day.toISOString().slice(0, 10),
      count: i === 29 ? latestCount : 0,
    });
  }
  return points;
}

function trendsPayload() {
  return {
    shrimp: '',
    record: {},
    details: {
      days: 30,
      series: {
        signups: trendPoints(3),
        secrets_created: trendPoints(12),
      },
    },
  };
}

/** Route each of the two independent dashboard reads by URL. */
function routeGet(overrides: Partial<Record<string, () => Promise<{ data: unknown }>>> = {}) {
  mockApi.get.mockImplementation((url: string) => {
    const custom = overrides[url];
    if (custom) return custom();
    if (url === STATS_URL) return Promise.resolve({ data: statsPayload() });
    if (url === TRENDS_URL) return Promise.resolve({ data: trendsPayload() });
    return Promise.reject(new Error(`unexpected GET ${url}`));
  });
}

const mountView = (pinia: ReturnType<typeof createPinia>) =>
  mount(AdminOverview, {
    global: {
      plugins: [pinia, i18n],
      // StatCard tiles with a `to` render as router-links; the admin router
      // isn't mounted here, so use the slot-rendering official stub.
      stubs: { RouterLink: RouterLinkStub },
    },
  });

describe('AdminOverview (real dashboard — observability lane)', () => {
  let wrapper: VueWrapper;
  let pinia: ReturnType<typeof createPinia>;

  beforeEach(() => {
    pinia = createPinia();
    setActivePinia(pinia);
    vi.clearAllMocks();
  });
  afterEach(() => {
    wrapper?.unmount();
  });

  /** The demo panel, for a stats payload carrying this demo status. */
  async function mountDemoPanel(overrides: Record<string, unknown> = {}) {
    const data = statsPayload();
    const demo = {
      enabled: true,
      purge_interval: 1200,
      scheduler_alive: true,
      schedule: 'scheduled',
      last_success_at: 1_780_000_000,
      purge_overdue: false,
      mail_transport: 'smtp',
      mail_allowed_domains: ['example.com', 'example.dev'],
      billing_enabled: false,
      ...overrides,
    };
    routeGet({
      [STATS_URL]: async () => ({ data: { ...data, details: { ...data.details, demo } } }),
    });
    wrapper = mountView(pinia);
    await flushPromises();
    return wrapper.get('[data-testid="demo-status"]');
  }

  it('shows the demo mail policy and flags a missing purge scheduler', async () => {
    const status = await mountDemoPanel({
      scheduler_alive: false,
      schedule: 'unknown',
      last_success_at: null,
    });
    expect(status.text()).toContain('example.com, example.dev');
    expect(status.text()).toContain('smtp');
    expect(status.find('[role="alert"]').text()).toBe('web.admin.overview.demo.checkScheduler');
  });

  // R4-07: a purge that failed on every run raised no alert: the scheduler
  // was alive and the job scheduled, so only an old timestamp showed it.
  it('flags a purge that has not succeeded for two intervals', async () => {
    const status = await mountDemoPanel({ purge_overdue: true });
    expect(status.find('[role="alert"]').text()).toBe('web.admin.overview.demo.overdue');
  });

  it('raises no alert while purges run on time', async () => {
    const status = await mountDemoPanel();
    expect(status.find('[role="alert"]').exists()).toBe(false);
  });

  it('names the scheduler, not the overdue purge, when the scheduler is the cause', async () => {
    const status = await mountDemoPanel({ scheduler_alive: false, purge_overdue: true });
    const alerts = status.findAll('[role="alert"]');
    expect(alerts.map((alert) => alert.text())).toEqual(['web.admin.overview.demo.checkScheduler']);
  });

  it('shows whether billing is on', async () => {
    const status = await mountDemoPanel();
    expect(status.get('[data-testid="demo-billing"]').text()).toBe(
      'web.admin.overview.demo.billing web.COMMON.disabled'
    );
  });

  it('fetches stats and trends in parallel on mount', async () => {
    routeGet();
    wrapper = mountView(pinia);

    // Both requests are issued before ANY response resolves (parallel,
    // not a waterfall).
    const urls = mockApi.get.mock.calls.map((c) => c[0]);
    expect(urls).toContain(STATS_URL);
    expect(urls).toContain(TRENDS_URL);
    // The feedback read-out is gone; the overview no longer calls /info.
    expect(urls).not.toContain('/api/colonel/info');
    await flushPromises();
    expect(wrapper.find('[data-testid="demo-status"]').exists()).toBe(false);
  });

  it('renders real stat tiles from the stats endpoint (incl. session_count)', async () => {
    routeGet();
    wrapper = mountView(pinia);
    await flushPromises();

    const stats = wrapper.find('[data-testid="overview-stats"]');
    expect(stats.exists()).toBe(true);
    expect(stats.find('[data-testid="overview-stat-customers"]').text()).toContain('1,234');
    expect(stats.find('[data-testid="overview-stat-sessions"]').text()).toContain('17');
    expect(stats.find('[data-testid="overview-stat-secrets"]').text()).toContain('42');
    expect(stats.find('[data-testid="overview-stat-secretsCreated"]').text()).toContain('9,001');
  });

  it('no longer duplicates the sidebar: the body has no console-map nav grid', async () => {
    routeGet();
    wrapper = mountView(pinia);
    await flushPromises();

    // The old launcher rendered one router-link per console section (13+).
    // The dashboard keeps only the stat-tile links.
    expect(wrapper.text()).not.toContain('web.admin.banner.title');
    expect(wrapper.text()).not.toContain('web.admin.domaintoolbox.title');
  });

  it('renders the 30-day sparklines with the latest value per series', async () => {
    routeGet();
    wrapper = mountView(pinia);
    await flushPromises();

    const trends = wrapper.find('[data-testid="overview-trends"]');
    expect(trends.exists()).toBe(true);
    expect(trends.find('[data-testid="overview-sparkline-signups"]').exists()).toBe(true);
    expect(trends.find('[data-testid="overview-trend-signups"]').text()).toContain('3');
    expect(trends.find('[data-testid="overview-trend-secretsCreated"]').text()).toContain('12');
    // The forward-only collection caveat is always visible.
    expect(wrapper.text()).toContain('web.admin.overview.trends.collectingNote');
  });

  it('degrades per-section: a stats failure leaves trends rendering', async () => {
    routeGet({ [STATS_URL]: () => Promise.reject(new Error('boom')) });
    wrapper = mountView(pinia);
    await flushPromises();

    expect(wrapper.find('[data-testid="overview-stats-error"]').exists()).toBe(true);
    expect(wrapper.find('[data-testid="overview-trends"]').exists()).toBe(true);
    expect(wrapper.find('[data-testid="overview-feedback"]').exists()).toBe(false);
  });

  it('retries a failed section without remounting', async () => {
    routeGet({ [TRENDS_URL]: () => Promise.reject(new Error('boom')) });
    wrapper = mountView(pinia);
    await flushPromises();

    const banner = wrapper.find('[data-testid="overview-trends-error"]');
    expect(banner.exists()).toBe(true);

    routeGet(); // now succeed
    await banner.find('button').trigger('click');
    await flushPromises();

    expect(wrapper.find('[data-testid="overview-trends-error"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="overview-trends"]').exists()).toBe(true);
  });

  it('is read-only: never fires a mutation', async () => {
    routeGet();
    wrapper = mountView(pinia);
    await flushPromises();

    expect(mockApi.post).not.toHaveBeenCalled();
    expect(mockApi.delete).not.toHaveBeenCalled();
  });
});
