// src/shared/stores/identityStore.ts

import { brandSettingsSchema, type BrandSettings } from '@/schemas/shapes/v3/custom-domain';
import {
  DEFAULT_LOGO_COMPONENT,
  NEUTRAL_BRAND_DEFAULTS,
  resolveProductName,
} from '@/shared/constants/brand';
import {
  cornerStyleClasses,
  resolveBodyFontClass,
  resolveHeadingFontClass,
} from '@/shared/utils/brand-helpers';
import { gracefulParse } from '@/utils/schemaValidation';
import { defineStore, storeToRefs } from 'pinia';
import { computed, reactive, toRefs, watch } from 'vue';
import { useI18n } from 'vue-i18n';

import { useBootstrapStore } from './bootstrapStore';

export const DEFAULT_CORNER_CLASS = 'rounded-lg';
export const DEFAULT_BUTTON_TEXT_LIGHT = true; // light text for default colour

/**
 * Represents the product's identity state for a given domain context
 */
interface IdentityState {
  /** Domain validation state from middleware: canonical, subdomain, custom, or invalid */
  domainStrategy: 'canonical' | 'subdomain' | 'custom' | 'invalid';
  /** Whether multiple domains are enabled in system configuration */
  domainsEnabled: boolean;
  /** Current domain being served */
  displayDomain: string;
  /** Site host for this application */
  siteHost: string;
  /** System's primary domain */
  canonicalDomain: string;
  /** Database ID of custom domain if applicable */
  domainId: string;
  /** Custom branding settings if applicable */
  brand: BrandSettings | null;
  /** Primary color for branding */
  primaryColor: string;
  buttonTextLight: boolean;
  allowPublicHomepage: boolean;
}

/**
 * Zod validator for primary color field
 * Ensures color values conform to brand schema requirements
 */
const primaryColorValidator = brandSettingsSchema.shape.primary_color;

/**
 * Manages product identity state including domain context and branding
 * Identity determines how the product is presented and behaves for the current domain
 */

// Store setup requires coordinating multiple reactive refs and watchers.
// eslint-disable-next-line max-lines-per-function
export const useProductIdentity = defineStore('productIdentity', () => {
  // Get i18n instance via injection
  const { t } = useI18n();

  // Access bootstrapStore for all domain/branding data
  const bootstrapStore = useBootstrapStore();
  const {
    domain_strategy,
    domains_enabled,
    display_domain,
    site_host,
    canonical_domain,
    domain_id,
    domain_branding,
    domain_logo,
    brand_product_name,
    brand_logo_url,
    brand_logo_dark_url,
    brand_logo_alt,
    homepage_config,
  } = storeToRefs(bootstrapStore);

  /**
   * Resolves the active primary color through a 3-step fallback chain:
   *   1. Per-domain branding (Redis custom domain settings)
   *   2. Install config (BRAND_PRIMARY_COLOR env var via bootstrapStore)
   *   3. Neutral last resort (NEUTRAL_BRAND_DEFAULTS.primary_color)
   *
   * Both steps 1 and 2 are validated through primaryColorValidator so
   * malformed values degrade gracefully instead of reaching the palette
   * generator.
   */
  function resolvePrimaryColor(brandColor: unknown): string {
    const domainParsed = gracefulParse(primaryColorValidator, brandColor, 'PrimaryColor');
    const domainValidated = domainParsed.ok ? domainParsed.data : null;

    const installParsed = gracefulParse(
      primaryColorValidator,
      bootstrapStore.brand_primary_color,
      'InstallPrimaryColor'
    );
    const installValidated = installParsed.ok ? installParsed.data : null;

    return domainValidated ?? installValidated ?? NEUTRAL_BRAND_DEFAULTS.primary_color;
  }

  /**
   * Creates initial identity state from bootstrapStore values
   * Handles validation and default values for branding fields
   */
  function getInitialState(): IdentityState {
    const brandResult = gracefulParse(
      brandSettingsSchema,
      domain_branding.value ?? {},
      'BrandSettings'
    );
    const brand = brandResult.ok ? brandResult.data : null;

    const primaryColor = resolvePrimaryColor(brand?.primary_color);
    const buttonTextLight = brand?.button_text_light ?? DEFAULT_BUTTON_TEXT_LIGHT;
    const allowPublicHomepage = homepage_config.value?.enabled ?? false;

    return {
      domainStrategy: domain_strategy.value,
      domainsEnabled: domains_enabled.value,
      displayDomain: display_domain.value,
      siteHost: site_host.value,
      canonicalDomain: canonical_domain.value,
      domainId: domain_id.value,
      brand,
      primaryColor,
      buttonTextLight,
      allowPublicHomepage,
    };
  }

  const state = reactive<IdentityState>(getInitialState());

  // Watch for domain branding changes to update derived state
  watch(domain_branding, (newBranding) => {
    const brandResult = gracefulParse(brandSettingsSchema, newBranding ?? {}, 'BrandSettings');
    const brand = brandResult.ok ? brandResult.data : null;
    state.brand = brand;

    state.primaryColor = resolvePrimaryColor(brand?.primary_color);
    state.buttonTextLight = brand?.button_text_light ?? DEFAULT_BUTTON_TEXT_LIGHT;
  });

  // Watch for install-config color changes (e.g. /bootstrap/me refresh)
  watch(
    () => bootstrapStore.brand_primary_color,
    () => {
      state.primaryColor = resolvePrimaryColor(state.brand?.primary_color);
    }
  );

  // Watch homepage_config for toggle state (authoritative source, separate
  // from brand). deep: true because pinia's $patch merges a plain nested
  // object IN PLACE (same reference), so a shallow watch only fires on the
  // null -> object transition — and on custom domains bootstrap always
  // ships an object, so in-session updates would otherwise never land.
  watch(
    homepage_config,
    (newConfig) => {
      state.allowPublicHomepage = newConfig?.enabled ?? false;
    },
    { deep: true }
  );

  /**
   * Which interactive experience the enabled homepage presents
   * ('create' | 'incoming'). Computed (not state + watch) so it tracks
   * nested property access through the reactive proxy and survives
   * in-place $patch merges of homepage_config.
   */
  const homepageSecretsMode = computed(() => homepage_config.value?.secrets_mode ?? 'create');

  // Watch for domain config changes (consolidated for reduced reactive overhead)
  watch(
    [domain_strategy, domains_enabled, display_domain, site_host, canonical_domain, domain_id],
    ([strategy, enabled, display, host, canonical, id]) => {
      state.domainStrategy = strategy;
      state.domainsEnabled = enabled;
      state.displayDomain = display;
      state.siteHost = host;
      state.canonicalDomain = canonical;
      state.domainId = id;
    },
    { immediate: true }
  );

  /** Whether serving from primary domain */
  const isCanonical = computed(() => state.domainStrategy === 'canonical');

  /** Whether serving from custom domain */
  const isCustom = computed(() => state.domainStrategy === 'custom');

  /** Whether serving from subdomain */
  const isSubdomain = computed(() => state.domainStrategy === 'subdomain');

  /** Whether the backend positively classified this as an operator host */
  const isOperatorHost = computed(() => isCanonical.value || isSubdomain.value);

  /**
   * The name of the current domain: its brand description, else the domain
   * itself. Empty when it has neither. Every surface that names a tenant uses
   * this, so that one page does not show two names for it.
   */
  const displayName = computed(
    () => state.brand?.description?.trim() || state.displayDomain?.trim() || ''
  );

  /**
   * Install product name, neutral-safe. Never the hardcoded OTS literal.
   *
   * Centralizes the `brand_product_name || NEUTRAL_BRAND_DEFAULTS.product_name`
   * fallback that surfaces (MastHead, DefaultLogo) previously each re-derived by
   * hand — so a new name-rendering surface has one safe source of truth instead
   * of another chance to leak "Onetime Secret". Shares `resolveProductName` with
   * `usePageTitle`, which cannot depend on this store (it runs in router guards,
   * outside the i18n context this store initializes with).
   */
  const productName = computed(() => resolveProductName(brand_product_name?.value));

  /** Logo URL for custom domain, pre-computed by backend with correct extid */
  const logoUri = computed(
    () =>
      // Backend provides the correct logo URL using extid (external ID).
      // Returns null if no logo is uploaded for this custom domain.
      // Note: Client-side URL generation is not possible since we only have
      // the internal domainId, not the public extid needed for the /imagine route.
      domain_logo.value
  );

  /**
   * Whether a surface may show the platform's own name / wordmark.
   *
   * Only a positive canonical or subdomain classification permits platform
   * identity. `invalid` can be either an unknown host or a registered tenant
   * whose lookup raised, so showing the operator's name there could leak it
   * onto a tenant host. A tenant logo is an independent veto.
   */
  const showPlatformIdentity = computed(() => isOperatorHost.value && !logoUri.value);

  // Use the same identity for the header wordmark, accessible name and
  // sign-in tooltip. A tenant without a name gets the neutral one.
  const productNameForHeader = computed(() =>
    showPlatformIdentity.value
      ? productName.value
      : displayName.value || NEUTRAL_BRAND_DEFAULTS.product_name
  );

  /**
   * Operator-configured install-wide logo asset (BRAND_LOGO_URL /
   * brand.logo_url, flattened to `brand_logo_url` in the bootstrap payload).
   * This is platform identity and therefore requires the same positive
   * canonical/subdomain classification as the wordmark. An unknown or failed
   * classification falls back to the neutral mark rather than risking a leak
   * onto a tenant host.
   *
   * `||` (not `??`) so an empty-string config value reads as absent.
   */
  const installLogoUri = computed(() =>
    isOperatorHost.value ? brand_logo_url?.value || null : null
  );

  /**
   * Dark-theme variant of the install logo (BRAND_LOGO_DARK_URL /
   * brand.logo_dark_url). Only meaningful while installLogoUri is the asset
   * being rendered — it is the same identity in a dark-legible treatment, so
   * it inherits the same custom-domain suppression, and is additionally null
   * when no light install logo is configured (a dark-only logo has no base
   * asset to pair with) and when a tenant logo outranks the install logo in
   * logoSource (same structural guard as installLogoAlt). Consumers swap it
   * in via the app's class-based dark
   * mode (`dark:` variants), NOT prefers-color-scheme, so it tracks the
   * site's theme toggle. Web UI only; emails always use logo_url.
   */
  const installLogoDarkUri = computed(() =>
    installLogoUri.value && !logoUri.value ? brand_logo_dark_url?.value || null : null
  );

  /**
   * Dark-theme variant of the tenant logo (BrandSettings.logo_dark_url, set
   * via the domain brand API). Pairs with the tenant's rendered logo — the
   * uploaded asset served as `domain_logo` — so it is null unless that logo
   * is present; a dark URL with no light tenant logo has nothing to swap
   * against, and must never pair with the operator's install logo (the
   * inverse of installLogoDarkUri's guard).
   */
  const tenantLogoDarkUri = computed(() =>
    logoUri.value ? state.brand?.logo_dark_url || null : null
  );

  /**
   * Resolved dark-logo source on the same identity axis as logoSource: the
   * tenant's dark variant when the tenant logo is showing, else the
   * operator's install dark variant. The two rungs' own guards make them
   * mutually exclusive, so this never pairs a dark asset with the other
   * layer's light logo. Null (unlike logoSource) — most installs have no
   * dark variant and consumers simply skip the swap.
   */
  const logoDarkSource = computed(
    () => tenantLogoDarkUri.value || installLogoDarkUri.value || null
  );

  /**
   * Operator-supplied alt text for the install logo (BRAND_LOGO_ALT /
   * brand.logo_alt). Only meaningful while the install logo is the asset
   * actually being rendered — it describes that image — so it is null when
   * installLogoUri is null AND when a tenant logo outranks the install logo
   * in logoSource (labeling the tenant's image with the operator's alt text
   * would leak the wrong accessible name). Consumers fall back to their
   * i18n productName-derived alt.
   */
  const installLogoAlt = computed(() =>
    installLogoUri.value && !logoUri.value ? brand_logo_alt?.value || null : null
  );

  /**
   * Resolved logo source on the identity axis: the tenant's uploaded logo when
   * present, then the operator's install-wide logo (only on positively
   * classified operator hosts; see installLogoUri), then the neutral
   * `DEFAULT_LOGO_COMPONENT` sentinel —
   * the only bundled logo component, on every surface.
   *
   * Never null or empty, so a consumer can render a lockup without its own
   * "no logo" fallback.
   *
   * Uses `||` (not `??`): an empty-string `domain_logo` is treated as absent and
   * falls through, matching how the rest of the codebase reads the logo as a
   * truthy/falsy signal (e.g. `!!domain_logo` in the router guards) and
   * preserving the masthead's prior terminal fallback for `''`.
   *
   * This completes the #3612 consolidation: the masthead's only remaining
   * rung above this is the caller prop (props.logo.url) — the operator logo
   * is no longer read from `ui.header.branding`.
   */
  const logoSource = computed(
    () => logoUri.value || installLogoUri.value || DEFAULT_LOGO_COMPONENT
  );

  // border_radius (#3646) supersedes corner_style when set: it resolves to the
  // `rounded-brand` utility backed by the runtime-injected `--radius-brand`
  // variable, lifting the old 3-value corner_style ceiling. corner_style is the
  // back-compat fallback for domains that predate the numeric radius.
  const cornerClass = computed(() => {
    if (state.brand?.border_radius != null && state.brand.border_radius !== '') {
      return 'rounded-brand';
    }
    return state.brand?.corner_style
      ? (cornerStyleClasses[state.brand.corner_style] ?? DEFAULT_CORNER_CLASS)
      : DEFAULT_CORNER_CLASS;
  });

  const fontFamilyClass = computed(() => resolveBodyFontClass(state.brand));

  // Heading font (#3646): headings bind headingFontClass, body text binds
  // fontFamilyClass. The ladder (heading_font wins, font_family backfills)
  // lives in the brand-helpers resolvers.
  const headingFontClass = computed(() => resolveHeadingFontClass(state.brand));

  const preRevealInstructions = computed(
    () => state.brand?.instructions_pre_reveal?.trim() || t('web.shared.pre_reveal_default')
  );

  const postRevealInstructions = computed(
    () => state.brand?.instructions_post_reveal?.trim() || t('web.shared.post_reveal_default')
  );

  /** Resets state to initial values from bootstrapStore */
  function $reset() {
    // Maintains reactivity by modifying the existing properties
    Object.assign(state, getInitialState());
  }

  return {
    logoUri,
    cornerClass,
    fontFamilyClass,
    headingFontClass,
    preRevealInstructions,
    postRevealInstructions,

    isCanonical,
    isCustom,
    isSubdomain,
    displayName,
    productName,
    productNameForHeader,
    showPlatformIdentity,
    installLogoUri,
    installLogoDarkUri,
    installLogoAlt,
    tenantLogoDarkUri,
    logoDarkSource,
    logoSource,
    homepageSecretsMode,
    $reset,

    ...toRefs(state),
  };
});
