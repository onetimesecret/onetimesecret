// src/utils/apiAvailability.ts

import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import type {
  RouteLocationNormalized,
  RouteLocationRaw,
  RouteMeta,
  RouteRecordRaw,
} from 'vue-router';

const API_UNAVAILABLE = 'ApiUnavailable';

/**
 * The view for a page that needs the API while API_ENABLED=false.
 *
 * Add it AFTER the NotFound catch-all: it has the same pattern, so a URL never
 * matches it. Only handleApiDisabled goes to it, by name, with the path of the
 * page it replaces. The address bar keeps that URL, and a reload opens the page
 * once the API is on again.
 */
export function apiUnavailableRoute(meta: RouteMeta = {}): RouteRecordRaw {
  return {
    path: '/:pathMatch(.*)*',
    name: API_UNAVAILABLE,
    component: () => import('@/shared/components/errors/ApiUnavailable.vue'),
    meta: {
      ...meta,
      title: 'web.errors.api_unavailable_title',
      requiresAuth: false,
      availableWithoutApi: true,
    },
  };
}

function decodeSegment(segment: string): string {
  try {
    return decodeURIComponent(segment);
  } catch {
    return segment;
  }
}

/**
 * While the API is disabled, replaces each page that does not declare
 * `meta.availableWithoutApi`. The server answers 404 to all of /api then
 * (Onetime::Application::ApiDisabled), so such a page could only fail, and a
 * recipient could take the failure for a secret that is gone.
 *
 * It runs before the page's own guards and imports, because some of those call
 * the API.
 */
export function handleApiDisabled(to: RouteLocationNormalized): RouteLocationRaw | null {
  if (to.name === 'NotFound' || to.meta.availableWithoutApi) return null;
  if (useBootstrapStore().apiConfig?.enabled !== false) return null;

  return {
    name: API_UNAVAILABLE,
    params: { pathMatch: to.path.slice(1).split('/').map(decodeSegment) },
    query: to.query,
    hash: to.hash,
  };
}
