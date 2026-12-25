// src/types/declarations/index.d.ts

import { ImprovedLayoutProps, LayoutProps } from '@/types/ui';
import type { AxiosResponse } from 'axios';
import type { Component } from 'vue';
import type { ScopesAvailable } from '@/types/router';

// Modify the Vue Router module augmentation
import 'vue-router';

declare module 'vue-router' {
  interface RouteMeta {
    requiresAuth?: boolean;
    layout?: Component;
    layoutProps?: LayoutProps | ImprovedLayoutProps;
    /** Recompute custom-domain layout overrides on every navigation. */
    customDomainLayout?: (hasDomainLogo: boolean) => LayoutProps;

    // TODO: Do a find for this key and replace with data loading approach
    initialData?: AxiosResponse<unknown>;

    domain_strategy?: string;
    display_domain?: string;
    domain_id?: string;
    site_host?: string;

    /** Scope switcher visibility configuration for this route */
    scopesAvailable?: ScopesAvailable;

    /**
     * Auth feature required to access this route.
     * When set, the route guard checks bootstrapStore.authentication[feature]
     * and redirects to '/' if the feature is disabled.
     */
    requiresFeature?: 'signup' | 'signin';

    /** Route is hidden in SSO-only mode — full doc on RouteMeta in src/types/router.ts. */
    excludeSsoOnly?: boolean;

    /** SSO-flow route — stays reachable in SSO-only mode; full doc in src/types/router.ts. */
    requiredInSsoOnly?: boolean;

    /** Works while API_ENABLED=false; full doc in src/types/router.ts. */
    availableWithoutApi?: boolean;

    /**
     * Minimum org membership role required to access this route.
     *
     * - 'admin': owner or admin (single-org settings/domain pages)
     * - 'owner': owner only (the organizations list at /orgs)
     *
     * Enforced by handleOrgRoleRequirement in guards.routes.ts. On single-org
     * routes the role is read from the org named by :extid/:orgid; on the list
     * page (no org in the path) the requirement is met when any membership
     * qualifies. Unmet requirements redirect to /dashboard.
     */
    requiresOrgRole?: 'owner' | 'admin';

    /**
     * When true, this route requires the signed-in customer to have the
     * `colonel` role, and the server to report it as in force
     * (`colonel_authority`). Set on every admin-console route (src/apps/admin).
     *
     * Enforced by handleColonelRequirement in guards.routes.ts as client-side
     * defence-in-depth (the backend already gates /colonel on role=colonel and
     * returns 403s for admin APIs). Everyone else is hard-navigated out of the
     * admin bundle to '/' — the admin router has no /dashboard or /signin route
     * to SPA-redirect to.
     */
    requiresColonel?: boolean;

    /**
     * Route params whose change keeps the routed view mounted.
     *
     * App.vue keys the routed view by fullPath, so any navigation remounts
     * the page: it refetches its data and drops focus. Params listed here are
     * left out of that key (routeViewKey in src/router/viewKey.ts). A
     * navigation that changes only them runs the route guards as usual but
     * reuses the mounted instance, which must watch route.params for them.
     * The router also keeps the scroll position for such a navigation.
     *
     * Use it for in-page state mirrored into the path, such as a tab
     * (/org/:extid/:tab?). Never list a param that selects the record the
     * page shows (:extid): a new record must get a fresh instance.
     */
    keepMountedAcrossParams?: readonly string[];

    /** When set, only these query keys affect the view key and the fragment is ignored. */
    viewKeyQuery?: readonly string[];
  }
}
