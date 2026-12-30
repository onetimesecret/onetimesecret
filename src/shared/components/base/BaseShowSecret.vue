<!-- src/shared/components/base/BaseShowSecret.vue -->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
  /**
   * Base component for secret display implementations
   * Provides core secret loading/display logic and structural slots for customization
   *
   * @slot header - Page header content (logos, titles, etc)
   * @slot loading - Loading indicator while fetching secret
   * @slot error - Error display when something goes wrong
   * @slot alerts - Warning/notification alerts for secret owners (includes uiConfig)
   * @slot confirmation - Secret confirmation form and related content
   * @slot reveal - Secret display content when revealed
   * @slot onboarding - Additional content shown during confirmation (e.g., marketing)
   * @slot unknown - Content shown when secret is not found
   * @slot footer - Page footer content
   */

  import SecretSkeleton from '@/shared/components/closet/SecretSkeleton.vue';
  import { useSecret } from '@/shared/composables/useSecret';
  import { useSecretContext } from '@/shared/composables/useSecretContext';
  import { useUnrecoverableContent } from '@/shared/composables/useUnrecoverableContent';
  import { computed, nextTick, onMounted, ref } from 'vue';
  import { onBeforeRouteUpdate } from 'vue-router';

  const { t } = useI18n();

  export interface Props {
    secretIdentifier: string;
    siteHost: string;
    domainStrategy?: string;
    displayDomain?: string;
    domainId?: string | null;
    branded?: boolean;
  }

  const props = defineProps<Props>();

  const { record, details, state, load, reveal, revealing } = useSecret(props.secretIdentifier);

  // The reveal request destroys the secret server-side the moment it is
  // received, so from the request going out until the value leaves the screen
  // this tab has the only copy: an automatic page reload (a lazy chunk that
  // failed to load, an ended session; see src/utils/forcedPageLoad.ts) must
  // stand down for that whole window.
  useUnrecoverableContent(() => revealing.value || !!record.value?.secret_value);

  // #3424: distinguish a terminal "not found" (404 — consumed/expired/missing),
  // which legitimately renders the "viewed or expired" UnknownSecret view, from a
  // load/parse/network failure, which can be retried in place.
  const isNotFound = computed(() => state.errorCode === 404 || state.errorCode === '404');
  const showLoadError = computed(
    () => !state.isLoading && !record.value && !!state.error && !isNotFound.value
  );

  // A reveal keeps its preview mounted while waiting. A 404 supersedes
  // that preview, but must never hide a value already shown to the recipient.
  const previewGone = computed(() => isNotFound.value && !!record.value && !details.value?.show_secret);
  const content = ref<HTMLElement>();
  const retryButton = ref<HTMLButtonElement>();

  // The confirmation form owns Help. Replacing it while the reader is
  // still in the dialog would dismiss Help and show the result immediately.
  const readingHelp = ref(false);
  const resultReady = computed(() => previewGone.value || !!details.value?.show_secret);
  const showSecret = computed(() => !readingHelp.value && !!details.value?.show_secret);

  const handleHelpChange = async (open: boolean) => {
    readingHelp.value = open;
    if (open || !resultReady.value) return;

    // The dialog's original trigger disappears with the confirmation form.
    await nextTick();
    if (document.activeElement === document.body) {
      content.value?.querySelector<HTMLElement>('h1, h2')?.focus();
    }
  };

  // Retry the preview only. Loading replaces the button with a skeleton.
  const retryPreview = async () => {
    if (state.isLoading) return;
    await load();
    await nextTick();
    if (document.activeElement !== document.body) return;

    const target = retryButton.value ?? content.value?.querySelector<HTMLElement>('h1, h2');
    target?.focus();
  };

  // Actor-based UI configuration derived from auth state and ownership
  const { uiConfig, actorRole } = useSecretContext({
    isOwner: () => details.value?.is_owner ?? false,
  });

  const handleUserConfirmed = async (passphrase: string) => {
    if (readingHelp.value || resultReady.value) return;

    // Disabling the submit button can drop keyboard focus before the reply.
    const trigger = content.value?.querySelector<HTMLElement>(':focus-visible');
    await reveal(passphrase);
    await nextTick();

    // Respect a reader who moved on, or a field focused by validation.
    if (readingHelp.value || document.activeElement !== document.body) return;

    if (previewGone.value || (trigger && details.value?.show_secret)) {
      content.value?.querySelector<HTMLElement>('h1, h2')?.focus();
    } else {
      trigger?.focus();
    }
  };

  onBeforeRouteUpdate((to, from, next) => {
    readingHelp.value = false;
    load();
    next();
  });

  onMounted(() => {
    load();
  });
</script>

<template>
  <div class="grid min-h-screen grid-rows-[auto_minmax(0,max-content)_auto] gap-4">
    <header
      v-if="$slots.header"
      class="w-full">
      <div class="mx-auto w-full max-w-4xl px-4">
        <slot
          name="header"
          :record="record"
          :details="details"></slot>
      </div>
    </header>

    <!-- Content wrapper  -->
    <div
      ref="content"
      class="mx-auto w-full max-w-4xl px-4">
      <!-- Global Loading State: the secret fetch only. A reveal keeps the
           confirmation form mounted so it can show its submitting state. -->
      <div
        v-if="state.isLoading && !record"
        class="animate-pulse motion-reduce:animate-none space-y-6 p-4">
        <SecretSkeleton />
      </div>

      <!-- Initial Loading - Prevent UnknownSecret flash -->
      <div
        v-else-if="!state.isLoading && !record && !state.error"
        class="animate-pulse motion-reduce:animate-none space-y-6 p-4">
        <SecretSkeleton />
      </div>

      <!-- Load / parse / network error — kept DISTINCT from the terminal
           "viewed or expired" view so a transient or schema failure isn't
           reported to the recipient as a consumed secret (#3424). -->
      <template v-else-if="showLoadError">
        <slot
          name="error"
          :error="state.error"
          :retry="retryPreview">
          <div class="mx-auto max-w-xl space-y-4">
            <p
              role="alert"
              class="rounded-lg border-l-4 border-red-500 bg-red-50 p-4 text-red-700
                dark:bg-red-900/20 dark:text-red-200">
              {{ state.error || t('web.COMMON.unexpected_error') }}
            </p>
            <button
              ref="retryButton"
              type="button"
              data-testid="secret-load-retry"
              class="btn-secondary"
              @click="retryPreview">
              {{ t('web.secrets.receipt_load_retry') }}
            </button>
          </div>
        </slot>
      </template>

      <!-- Unknown Secret State -->
      <template v-else-if="!record || (previewGone && !readingHelp)">
        <slot
          name="unknown"
          :branded="branded"
          :details="details">
        </slot>
      </template>

      <!-- Main Content - Valid Secret -->
      <div v-else-if="record && details">
        <!-- Alerts slot for owner warnings -->
        <slot
          name="alerts"
          :record="record"
          :details="details"
          :is-owner="details.is_owner"
          :show-secret="showSecret"
          :ui-config="uiConfig"
          :actor-role="actorRole"></slot>

        <template v-if="!showSecret">
          <!-- Confirmation form slot -->
          <slot
            name="confirmation"
            :secret-identifier="secretIdentifier"
            :record="record"
            :details="details"
            :error="state.error"
            :error-code="state.errorCode"
            :is-loading="state.isLoading || resultReady"
            :on-help-change="handleHelpChange"
            :on-confirm="handleUserConfirmed"></slot>

          <!-- Optional onboarding/marketing slot -->
          <slot
            name="onboarding"
            :record="record"
            :details="details"
            :ui-config="uiConfig"></slot>
        </template>

        <template v-else>
          <!-- Reveal content slot -->
          <slot
            name="reveal"
            :record="record"
            :details="details"></slot>
        </template>
      </div>
    </div>

    <!-- Footer wrapper -->
    <footer
      v-if="$slots.footer"
      class="w-full">
      <div class="mx-auto w-full max-w-4xl px-4">
        <slot
          name="footer"
          :record="record"
          :details="details"
          :site-host="props.siteHost"></slot>
      </div>
    </footer>
  </div>
</template>

<style scoped>
  /* Common base styles */
  :focus {
    outline: 2px solid currentColor;
    outline-offset: 2px;
  }
</style>
