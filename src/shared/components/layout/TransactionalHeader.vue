<!-- src/shared/components/layout/TransactionalHeader.vue -->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
  import MastHead from '@/shared/components/layout/MastHead.vue';
  import { useHeaderEnabled } from '@/shared/composables/useHeaderEnabled';
  import { useAuthStore } from '@/shared/stores/authStore';
  import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
  import { useProductIdentity } from '@/shared/stores/identityStore';
  import type { LayoutProps } from '@/types/ui/layouts';
  import { storeToRefs } from 'pinia';
  import { computed } from 'vue';

  const { t } = useI18n();

  const props = withDefaults(defineProps<LayoutProps>(), {
    displayHeader: true,
    displayMasthead: true,
    displayNavigation: true,
    colonel: false,
  });

  const authStore = useAuthStore();
  const identity = useProductIdentity();
  const bootstrapStore = useBootstrapStore();
  const { authentication, homepage_config } = storeToRefs(bootstrapStore);

  const isUserPresent = computed(() => authStore.isUserPresent);

  // Operator-level header gate (HEADER_ENABLED), shared via composable. When
  // disabled, the entire <header> banner landmark collapses — no empty
  // landmark, no padding band. Distinct from displayHeader (per-route
  // concern); both must hold to render (see template v-if).
  const { headerEnabled, navigationEnabled } = useHeaderEnabled();

  // Per-domain link toggles. This header renders on BOTH the canonical site
  // and custom-domain transactional pages, so the null case must mean "show":
  // canonical has no homepage_config (null) and MUST keep its Sign Up / Sign In
  // links. Custom domains carry an explicit record whose flags default to false
  // (see HomepageConfig / the 20260703_01 migration), so `!== false` hides the
  // links there while leaving canonical's null untouched.
  //
  // DO NOT change this to `=== true` to match BrandedMastHead. BrandedMastHead
  // is custom-domain-only (never null), so it can fail closed; this component
  // is not. Flipping to `=== true` would strip Sign In/Sign Up from the
  // canonical homepage. The regression is guarded by the "homepage_config is
  // null → both links render" case in TransactionalHeader.customDomain.spec.ts.
  //
  // System-level authentication flags remain the master switch — both layers
  // must be true for the link to render.
  const showSignup = computed(
    () =>
      !!authentication.value?.enabled &&
      !!authentication.value.signup &&
      homepage_config.value?.signup_enabled !== false
  );
  const showSignin = computed(
    () =>
      !!authentication.value?.enabled &&
      !!authentication.value.signin &&
      homepage_config.value?.signin_enabled !== false
  );

  // Show minimal nav when MastHead is hidden but navigation is enabled.
  // This handles custom domain pages where the logo lives in page content
  // but Sign In still needs a layout-level home. Without a link to show
  // there is no nav, and without a masthead or nav there is no header: its
  // padding would leave an empty band above the page.
  const showMinimalNav = computed(
    () =>
      !props.displayMasthead &&
      props.displayNavigation &&
      navigationEnabled.value &&
      !isUserPresent.value &&
      (showSignup.value || showSignin.value)
  );
</script>

<template>
  <header
    v-if="displayHeader && headerEnabled && (displayMasthead || showMinimalNav)"
    class="bg-white dark:bg-gray-900">
    <div class="container mx-auto min-w-[320px] max-w-2xl p-4">
      <MastHead v-if="displayMasthead" v-bind="props" />

      <!-- Minimal nav for custom domain pages without MastHead.
           max-w-xl aligns with BrandedHomepage content column. -->
      <nav
        v-else
        role="navigation"
        :aria-label="t('web.layout.main_navigation')"
        class="mx-auto flex w-full max-w-xl justify-end font-brand text-sm sm:text-base">
        <router-link
          v-if="showSignup"
          to="/signup"
          :title="t('web.homepage.signup_individual_and_business_plans')"
          data-testid="header-signup-link"
          class="font-bold text-gray-600 transition-colors duration-200
            hover:text-gray-800 dark:text-gray-300 dark:hover:text-white">
          {{ t('web.COMMON.header_create_account') }}
        </router-link>
        <span
          v-if="showSignup && showSignin"
          class="mx-2 text-gray-400"
          aria-hidden="true"
          role="separator">
          |
        </span>
        <router-link
          v-if="showSignin"
          to="/signin"
          :title="t('web.homepage.log_in_to_onetime_secret', { product_name: identity.productNameForHeader })"
          data-testid="header-signin-link"
          class="text-gray-600 transition-colors duration-200
            hover:text-gray-800 dark:text-gray-300 dark:hover:text-white">
          {{ t('web.COMMON.header_sign_in') }}
        </router-link>
      </nav>
    </div>
  </header>
</template>
