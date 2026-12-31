<!-- src/apps/secret/components/form/SecretForm.vue -->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
  import BasicFormAlerts from '@/shared/components/forms/BasicFormAlerts.vue';
  import GenerateDraftNote from '@/shared/components/forms/GenerateDraftNote.vue';
  import GeneratedPasswordPanel from '@/shared/components/forms/GeneratedPasswordPanel.vue';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import SplitButton from '@/shared/components/ui/SplitButton.vue';
  import { useDomainContext } from '@/shared/composables/useDomainContext';
  import { usePrivacyOptions } from '@/shared/composables/usePrivacyOptions';
  import { useSharingControls } from '@/shared/composables/useSharingControls';
  import { useSecretConcealer } from '@/shared/composables/useSecretConcealer';
  import { useUnsavedInputGuard } from '@/shared/composables/useUnsavedInputGuard';
  import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
  import { useLocalReceiptStore } from '@/shared/stores/localReceiptStore';
  import {
    DEFAULT_BUTTON_TEXT_LIGHT,
    DEFAULT_CORNER_CLASS,
  } from '@/shared/stores/identityStore';
  import { NEUTRAL_BRAND_DEFAULTS } from '@/shared/constants/brand';
  import { SecretDisplayType } from '@/schemas/contracts/secret';
  import { type LocalReceipt } from '@/types/ui/local-receipt';
  import { nanoid } from 'nanoid';
  import { storeToRefs } from 'pinia';
  import { computed, getCurrentScope, nextTick, ref, watch } from 'vue';
  import { useElementSize, useMediaQuery } from '@vueuse/core';

  const { t } = useI18n();

  import { FIELD_ERROR, FIELD_SHELL } from './fieldStyles';
  import MarkdownModeSwitch from './MarkdownModeSwitch.vue';
  import SecretContentInputArea from './SecretContentInputArea.vue';

  export interface Props {
    enabled?: boolean;
    withRecipient?: boolean;
    withAsterisk?: boolean;
    withGenerate?: boolean;
    withExpiry?: boolean;
    cornerClass?: string;
    primaryColor?: string;
    buttonTextLight?: boolean;
    /**
     * When true, the form stays on the page after a secret link is created
     * instead of opening the receipt. A generated password opens its receipt
     * either way. While the receipt page is turned off the form always stays.
     */
    workspaceMode?: boolean;
  }

  const props = withDefaults(defineProps<Props>(), {
    enabled: true,
    withRecipient: false,
    withAsterisk: false,
    withGenerate: false,
    withExpiry: true,
    cornerClass: DEFAULT_CORNER_CLASS,
    primaryColor: NEUTRAL_BRAND_DEFAULTS.primary_color,
    buttonTextLight: DEFAULT_BUTTON_TEXT_LIGHT,
    workspaceMode: false,
  });

  const emit = defineEmits<{
    (e: 'submitting'): void;
    /** Emitted after successful secret creation with the response data */
    (e: 'created', response: LocalReceipt): void;
  }>();

  const scope = getCurrentScope();
  const localReceiptStore = useLocalReceiptStore();
  const showProTip = ref(props.withAsterisk);

  // Get passphrase configuration for UI hints
  const bootstrapStore = useBootstrapStore();
  const {
    secret_options: secretOptions,
    domain_strategy: domainStrategy,
    display_domain: displayDomain,
  } = storeToRefs(bootstrapStore);

  const { currentContext, isContextActive, hasMultipleContexts } = useDomainContext();

  // Resolve the effective share domain for the form.
  // The domain context composable works for authenticated users but for
  // guest users on custom domains it falls back to canonical (no org
  // context). In that case, use display_domain from the bootstrap store.
  const effectiveShareDomain = computed(() => {
    const contextDomain = currentContext.value.domain;
    if (domainStrategy.value === 'custom' && displayDomain.value) {
      return displayDomain.value;
    }
    return contextDomain;
  });

  const passphraseConfig = computed(() => secretOptions.value?.passphrase);
  const { recipientEnabled, recipientDomains, passphraseRequired: isPassphraseRequired } = useSharingControls(() => effectiveShareDomain.value);

  // Recipient field is shown only when the route opts in (withRecipient) AND the
  // ui.capabilities.recipient flag is not explicitly disabled. An unset flag
  // (undefined) is treated as enabled, matching the config default of true.
  const showRecipient = computed(
    () => props.withRecipient && recipientEnabled.value
  );

  // Helper function to get validation errors
  const getError = (field: keyof typeof form) => validation.errors.get(field);

  // Generate unique IDs for form fields to ensure proper label associations
  const uniqueId = computed(() => `secret-form-${Math.random().toString(36).substring(2, 9)}`);
  const passphraseId = computed(() => `passphrase-${uniqueId.value}`);
  const lifetimeId = computed(() => `lifetime-${uniqueId.value}`);
  const recipientId = computed(() => `recipient-${uniqueId.value}`);
  const errorId = (field: keyof typeof form) => `${field}-error-${uniqueId.value}`;
  const advancedOptionsId = computed(() => `advanced-options-${uniqueId.value}`);

  function receiptTiming(created: number | Date, ttl: number) {
    // Create replies carry epoch seconds on the wire and Dates after schema parsing.
    const createdAt = created instanceof Date ? created.getTime() : Math.trunc(created * 1000);
    if (!Number.isFinite(createdAt) || createdAt <= 0) return { createdAt: Date.now(), ttl };

    // Keep milliseconds for ordering, but match Receipt#secret_expiration, which
    // adds the lifetime to whole seconds. The guest list and cache both use
    // createdAt + ttl * 1000 as their deadline.
    const expiresAt = (Math.floor(createdAt / 1000) + ttl) * 1000;
    return { createdAt, ttl: (expiresAt - createdAt) / 1000 };
  }

  const requestError = ref<{ id: string; action: string; message: string }>();
  const {
    form,
    validation,
    operations,
    isSubmitting,
    submit,
    generatedPassword,
    dismissGeneratedPassword,
  } = useSecretConcealer({
    shareDomain: () => effectiveShareDomain.value,
    // Stay mode; useSecretConcealer decides what it covers (staysOnPage).
    stayOnPage: () => props.workspaceMode,
    onRequestError: (message) => {
      // Each failed attempt needs a new item in the mounted alert, even
      // when the message is identical. Leave the old one in place until then.
      requestError.value = { id: nanoid(), action: selectedAction.value, message };
    },
    onSuccess: (response, { hasPassphrase }) => {
      if (!response) throw 'Response is missing';
      const newMessage: LocalReceipt = {
        id: nanoid(),
        fromEarlierForm: scope?.active === false,
        receiptExtid: response.record.receipt.identifier,
        receiptShortid: response.record.receipt.shortid,
        secretExtid: response.record.secret.identifier,
        secretShortid: response.record.secret.shortid,
        shareDomain: response.record.share_domain,
        hasPassphrase,
        ...receiptTiming(response.record.receipt.created, response.record.secret.secret_ttl),
      };
      // Add the message to the store
      localReceiptStore.addReceipt(newMessage);
      requestError.value = undefined;
      operations.reset(); // Back to defaults, plain text included, like the TTL
      secretContentInput.value?.clearTextarea(); // Clear textarea

      // Emit event for parent components
      emit('created', newMessage);
    },
  });

  // Reserve the sticky banner's actual height, its top offset and room for
  // the focus ring. Translated messages can wrap onto several lines.
  const alerts = ref<InstanceType<typeof BasicFormAlerts> | null>(null);
  const { height: alertHeight } = useElementSize(alerts);
  const secretForm = ref<HTMLFormElement | null>(null);

  // Showing or clearing an error can move the focused control off screen
  // without a focus change. Leave the page still if the ring already fits.
  watch(
    alertHeight,
    () => {
      const control = document.activeElement;
      if (!(control instanceof HTMLElement) || !secretForm.value?.contains(control)) return;

      const { top, bottom } = control.getBoundingClientRect();
      const ring = 8;
      // The form's scroll margin includes the sticky banner and its offset.
      const clearance = parseFloat(getComputedStyle(control).scrollMarginTop);
      if (top < Math.max(ring, clearance) || bottom > window.innerHeight - ring) {
        control.scrollIntoView({ block: 'center', inline: 'nearest' });
      }
    },
    { flush: 'post' }
  );

  const formErrors = computed(() => {
    const error = requestError.value;
    if (!validation.errors.size && error?.action === selectedAction.value) return [error];

    return Array.from(validation.errors, ([field, message]) => ({ id: errorId(field), message }));
  });

  const {
    state,
    lifetimeOptions,
    updatePassphrase,
    updateTtl,
    updateRecipient,
    togglePassphraseVisibility,
  } = usePrivacyOptions(operations, () => form.ttl);

  // Advanced Options: collapsed on every load, so the familiar fields stay
  // the whole form for a first-time visitor.
  const showAdvanced = ref(false);

  // Markdown secrets are opt-in per platform (features.markdown). The switch
  // is the only advanced option, so when it is off there is no disclosure.
  const { features } = storeToRefs(bootstrapStore);
  const markdownEnabled = computed(() => features.value?.markdown === true);

  // Markdown switch (display_type), under Advanced Options. Not remembered
  // across visits: this form starts from plain text on every load, as it does
  // for the TTL, so a shared browser never hands the next visitor Markdown
  // mode. The workspace form, used by signed-in repeat users, remembers it.
  const isMarkdown = computed(() => form.display_type === SecretDisplayType.MARKDOWN);
  const setMarkdown = (enabled: boolean) => {
    operations.updateField(
      'display_type',
      enabled ? SecretDisplayType.MARKDOWN : SecretDisplayType.TEXT
    );
  };


  // Compute whether the form has content or not
  const hasContent = computed(() => !!form.secret && (form.secret as string).trim().length > 0);

  // Keep the failure through an edit or retry, but not after discarding the draft.
  watch(hasContent, () => {
    requestError.value = undefined;
  });

  // Unsubmitted secret content: ask before the page unloads (reload, tab
  // close, hard navigation, or a forced page load, ADR-046). The listener
  // exists only while there is content; operations.reset() on success removes
  // it before the receipt navigation. The draft is never written to browser
  // storage.
  useUnsavedInputGuard(hasContent);

  // Form submission handlers
  const handleSubmit = () => {
    const generate = selectedAction.value === 'generate-password';
    if (generate ? hasContent.value : secretContentInput.value?.overLimit) return;
    emit('submitting');
    return submit(generate ? 'generate' : 'conceal');
  };
  const secretContentInput = ref<InstanceType<typeof SecretContentInputArea> | null>(null);
  // The action the submit button runs. This form owns it: the fields shown
  // depend on it. SplitButton displays it and reports a choice from its menu.
  const selectedAction = ref<'create-link' | 'generate-password'>('create-link');
  // Create Link needs content. Generate does not run over a typed draft,
  // which it would replace (see handleSubmit).
  const submitDisabled = computed(() =>
    selectedAction.value === 'create-link'
      ? !hasContent.value || secretContentInput.value?.overLimit
      : hasContent.value
  );

  // Platform detection for keyboard hint (desktop only)
  const isDesktop = useMediaQuery('(min-width: 640px)');
  const isMac = computed(() =>
    typeof navigator !== 'undefined' && /Mac|iPod|iPhone|iPad/.test(navigator.platform)
  );
  const shortcutHint = computed(() => (isMac.value ? '⌘ Enter' : 'Ctrl Enter'));

  watch(
    effectiveShareDomain,
    (domain) => {
      operations.updateField('share_domain', domain ?? '');
    },
    { immediate: true, flush: 'sync' }
  );

  // Show the "Creating links for <domain>" badge only when the user can choose
  // between domains. A fixed custom domain and a canonical-only account have no
  // domain choice, so the badge would only add noise.
  const showDomainContext = computed(
    () =>
      isContextActive.value &&
      hasMultipleContexts.value &&
      domainStrategy.value !== 'custom'
  );

  // Focus management when switching between Create Link and Generate Password modes
  const generatePasswordSection = ref<HTMLElement | null>(null);
  const generatorHeading = ref<HTMLElement | null>(null);

  // Generate mode with a draft in the hidden content field: the note in the
  // generator panel offers these two ways out. Each one removes the note, and
  // with it the button that had focus, so focus is placed by hand.
  const returnToDraft = async () => {
    selectedAction.value = 'create-link';
    await nextTick();
    secretContentInput.value?.focus();
  };
  const clearDraft = async () => {
    secretContentInput.value?.clearTextarea();
    await nextTick();
    generatorHeading.value?.focus();
  };

  // The panel goes away with the button that was pressed: back to the form.
  const closeGeneratedPassword = async () => {
    dismissGeneratedPassword();
    await nextTick();
    if (selectedAction.value === 'create-link') secretContentInput.value?.focus();
    else generatorHeading.value?.focus();
  };
</script>

<template>
  <div class="mx-auto max-w-2xl space-y-6">
    <!--
      Alert Display. Kept below the header menus (UserMenu and ScopeSwitcher,
      z-50) and the footer language menu (z-[49]) so an open menu is not
      covered by the banner, and above the form card as the page scrolls.
    -->
    <BasicFormAlerts
      ref="alerts"
      role="alert"
      :errors="formErrors"
      class="sticky top-4 z-[5]"
      data-testid="secret-form-alerts" />

    <form
      ref="secretForm"
      @submit.prevent="handleSubmit"
      :aria-busy="isSubmitting"
      :style="alertHeight ? { '--alert-clearance': `calc(${alertHeight}px + 1.5rem)` } : undefined"
      class="space-y-6 [&_:is(input,select,textarea,button,a)]:scroll-mt-(--alert-clearance)"
      data-testid="secret-form">
      <!-- prettier-ignore-attribute class -->
      <!--
        Card radius is fixed (rounded-lg), NOT the brand cornerClass. A large
        brand radius (now capped at xl / 64px since the 9999px `full` preset was
        removed) still reads as an over-rounded blob on this large container. The
        corner token belongs on the controls inside (inputs, select, button),
        matching BaseSecretDisplay's fixed-card / branded-controls split.

        No z-index on this card: raising it while the Create Link menu is open
        makes it paint over the sticky alert banner, so the error text shows
        through the fields. The menu opens below its button, so a banner that
        could cover the menu already covers the button.
      -->
      <div
        ref="div1"
        class="overflow-visible rounded-lg border border-gray-200/50
          bg-gradient-to-br from-white to-gray-50/30
          shadow-[0_8px_30px_rgb(0,0,0,0.12),0_2px_8px_rgb(0,0,0,0.08)]
          backdrop-blur-sm
          dark:border-gray-700/50 dark:from-slate-900 dark:to-slate-800/30
          dark:shadow-[0_8px_30px_rgb(0,0,0,0.4),0_2px_8px_rgb(0,0,0,0.3)]">
        <!-- Main Content Section -->
        <div class="p-8">
          <!-- Secret Input Section -->
          <span v-show="selectedAction === 'create-link'">
            <!--
              The secret content textarea is labelled by its own aria-label
              (web.secrets.enter_the_secret_content_here, set inside
              SecretContentInputArea). A separate sr-only <label> was removed
              because it had no associated control (invalid label semantics)
              and would have been overridden by that aria-label anyway.
            -->
            <SecretContentInputArea
              ref="secretContentInput"
              v-model:content="form.secret"
              :disabled="isSubmitting"
              :max-height="400"
              :max-length="secretOptions?.content?.maximum_length"
              :corner-class="cornerClass"
              :display-type="form.display_type"
              @update:content="(content) => operations.updateField('secret', content)" />
          </span>

          <!-- Generate Password Text -->
          <!-- Fixed rounded-lg (large container); see the outer card note above. -->
          <div
            v-show="selectedAction === 'generate-password'"
            class="relative overflow-hidden rounded-lg border border-brand-200/50 bg-gradient-to-br from-brand-50/80 to-purple-50/40 shadow-[0_4px_20px_rgb(0,0,0,0.08)] backdrop-blur-sm dark:border-brand-700/50 dark:from-brand-900/30 dark:to-purple-900/20 dark:shadow-[0_4px_20px_rgb(0,0,0,0.3)]"
            aria-labelledby="generatedPasswordHeader"
            aria-describedby="generatedPasswordDesc"
            role="region"
            ref="generatePasswordSection">
            <!-- Decorative blur orbs -->
            <div
              class="pointer-events-none absolute -left-12 -top-12 size-32 rounded-full bg-gradient-to-br from-brand-300/30 to-purple-300/20 blur-3xl"
              aria-hidden="true"></div>
            <div
              class="pointer-events-none absolute -bottom-12 -right-12 size-32 rounded-full bg-gradient-to-br from-purple-300/30 to-brand-300/20 blur-3xl"
              aria-hidden="true"></div>

            <div class="relative z-10 space-y-4 p-6 pb-8 text-center">
              <div class="flex justify-center">
                <div
                  class="animate-[pulse_2s_ease-in-out_infinite] rounded-full bg-gradient-to-br from-brand-100 to-purple-100 p-4 shadow-[0_0_0_0_rgba(var(--color-brand-500),0.5)] dark:from-brand-900/50 dark:to-purple-900/50">
                  <svg
                    xmlns="http://www.w3.org/2000/svg"
                    width="24"
                    height="24"
                    viewBox="0 0 24 24"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="2"
                    class="size-7 text-brand-600 dark:text-brand-400">
                    <path
                      d="M21 2l-2 2m-7.61 7.61a5.5 5.5 0 1 1-7.778 7.778 5.5 5.5 0 0 1 7.777-7.777zm0 0L15.5 7.5m0 0l3 3L22 7l-3-3m-3.5 3.5L19 4" />
                  </svg>
                </div>
              </div>

              <h4
                id="generatedPasswordHeader"
                ref="generatorHeading"
                class="text-lg font-medium text-gray-900 dark:text-white"
                tabindex="-1">
                {{ t('web.homepage.password_generation_title') }}
              </h4>

              <p
                id="generatedPasswordDesc"
                class="mx-auto max-w-md text-gray-600 dark:text-gray-300">
                {{ t('web.homepage.password_generation_description') }}
              </p>

              <GenerateDraftNote
                v-if="hasContent && selectedAction === 'generate-password'"
                @back="returnToDraft"
                @clear="clearDraft" />
            </div>
          </div>

          <!-- Form Controls Section -->
          <div class="mt-6 grid gap-6 md:grid-cols-2 md:items-start">
            <!-- Passphrase Field -->
            <div class="relative">
              <label
                :for="passphraseId"
                class="mb-1 block font-brand text-sm text-gray-600 dark:text-gray-300">
                {{ t('web.COMMON.secret_passphrase') }}
                <span
                  v-if="isPassphraseRequired"
                  class="ml-1 text-red-500"
                  :aria-label="t('web.LABELS.required')"
                  >*</span
                >
              </label>
              <!-- Fixed height container for hints to prevent layout shifts -->
              <div class="mb-2 min-h-4">
                <div
                  v-if="passphraseConfig"
                  class="text-xs text-gray-500 dark:text-gray-400">
                  <!--
                    "(Optional)" only while the field is optional and has no
                    error: once a passphrase was entered and refused, the
                    minimum applies to it.
                  -->
                  <span
                    v-if="passphraseConfig.minimum_length"
                    data-testid="secret-passphrase-minimum-hint">
                    {{
                      t(
                        isPassphraseRequired || getError('passphrase')
                          ? 'web.secrets.passphraseMinimumLengthRequired'
                          : 'web.secrets.passphraseMinimumLength',
                        { length: passphraseConfig.minimum_length }
                      )
                    }}
                  </span>
                  <span
                    v-if="passphraseConfig.minimum_length && passphraseConfig.enforce_complexity">
                    •
                  </span>
                  <span v-if="passphraseConfig.enforce_complexity">
                    {{ t('web.secrets.passphraseComplexityRequired') }}
                  </span>
                </div>
              </div>
              <div class="relative">
                <!-- prettier-ignore-attribute class -->
                <input
                  :type="state.passphraseVisibility ? 'text' : 'password'"
                  :value="form.passphrase"
                  :id="passphraseId"
                  name="passphrase"
                  :required="isPassphraseRequired"
                  :disabled="isSubmitting"
                  autocomplete="off"
                  :aria-invalid="!!getError('passphrase')"
                  :aria-errormessage="getError('passphrase') ? errorId('passphrase') : undefined"
                  :class="[cornerClass, FIELD_SHELL, getError('passphrase') ? FIELD_ERROR : '']"
                  class="py-2.5 pl-5 pr-10 text-gray-900 placeholder:text-gray-400 dark:placeholder:text-gray-500"
                  :placeholder="t('web.secrets.enterPassphrase')"
                  @input="(e) => updatePassphrase((e.target as HTMLInputElement).value)"
                  data-testid="secret-passphrase-input" />
                <!-- prettier-ignore-attribute class -->
                <button
                  type="button"
                  @click="togglePassphraseVisibility"
                  :aria-label="
                    state.passphraseVisibility
                      ? t('web.LABELS.hide_passphrase')
                      : t('web.LABELS.show_passphrase')
                  "
                  :aria-pressed="state.passphraseVisibility"
                  class="absolute inset-y-0 right-3 flex items-center
                    focus:outline-none focus:ring-2 focus:ring-blue-500"
                  data-testid="secret-toggle-passphrase">
                  <OIcon
                    collection="heroicons"
                    :name="state.passphraseVisibility ? 'solid-eye' : 'outline-eye-off'"
                    class="size-4 text-gray-400 hover:text-gray-600"
                    aria-hidden="true" />
                </button>
              </div>
            </div>

            <!-- Expiry Selection -->
            <div
              v-if="props.withExpiry"
              class="relative">
              <label
                :for="lifetimeId"
                class="mb-1 block font-brand text-sm text-gray-600 dark:text-gray-300">
                {{ t('web.LABELS.expiration_time') || 'Secret Expiration' }}
              </label>
              <!-- Empty spacer to match passphrase field hint area -->
              <div class="mb-2 min-h-4"></div>
              <div class="relative">
                <!-- prettier-ignore-attribute class -->
                <select
                  :value="form.ttl"
                  :id="lifetimeId"
                  name="ttl"
                  :disabled="isSubmitting"
                  :aria-invalid="!!getError('ttl')"
                  :aria-describedby="getError('ttl') ? errorId('ttl') : undefined"
                  :class="[cornerClass, FIELD_SHELL, getError('ttl') ? FIELD_ERROR : '']"
                  class="appearance-none py-2.5 pl-5 pr-10 text-gray-600"
                  @change="(e) => updateTtl(Number((e.target as HTMLSelectElement).value))"
                  data-testid="secret-ttl-select">
                  <option
                    value=""
                    disabled>
                    {{ t('web.secrets.selectDuration') }}
                  </option>
                  <template v-if="lifetimeOptions.length > 0">
                    <option
                      v-for="option in lifetimeOptions"
                      :key="option.value"
                      :value="option.value">
                      {{ t('web.secrets.expiresIn', { duration: option.label }) }}
                    </option>
                  </template>
                  <option
                    v-else
                    value=""
                    disabled>
                    {{ t('web.UNITS.ttl.noOptionsAvailable') }}
                  </option>
                </select>
              </div>
            </div>
          </div>

          <!-- Recipient Field -->
          <div
            v-if="showRecipient"
            class="mt-6">
            <label
              :for="recipientId"
              class="mb-1 block font-brand text-sm text-gray-700 dark:text-gray-300">
              {{ t('web.COMMON.secret_recipient_address') || 'Email Recipient' }}
            </label>
            <p v-if="recipientDomains?.length" class="mb-2 text-sm text-gray-600 dark:text-gray-300">
              {{ t('web.secrets.allowed_recipient_domains', { domains: recipientDomains.join(', ') }) }}
            </p>
            <div class="relative">
              <div class="pointer-events-none absolute inset-y-0 left-3 flex items-center">
                <OIcon
                  collection="heroicons"
                  name="envelope"
                  size="5"
                  class="text-gray-500 dark:text-gray-400"
                  aria-hidden="true" />
              </div>
              <!-- prettier-ignore-attribute class -->
              <input
                :id="recipientId"
                :value="form.recipient"
                type="text"
                inputmode="email"
                autocapitalize="none"
                :spellcheck="false"
                name="recipient[]"
                autocomplete="email"
                :disabled="isSubmitting"
                :placeholder="t('web.COMMON.email_placeholder')"
                :aria-invalid="!!getError('recipient')"
                :aria-errormessage="getError('recipient') ? errorId('recipient') : undefined"
                :class="[cornerClass, FIELD_SHELL, getError('recipient') ? FIELD_ERROR : '']"
                class="py-2.5 pl-10 pr-4 text-gray-900 placeholder:text-gray-400 dark:placeholder:text-gray-500"
                @input="(e) => updateRecipient((e.target as HTMLInputElement).value.trim())"
                data-testid="secret-recipient-input" />
            </div>
          </div>

          <!--
            Advanced Options: progressive disclosure for settings most visitors
            never need, below the familiar fields and at a lower visual weight.
            While collapsed, a setting that is on shows as a chip beside the
            toggle so it is never hidden. Create-link only: its one option
            (Markdown) describes content, which the generate action does not
            send. Absent when the platform has Markdown off.
          -->
          <div
            v-if="markdownEnabled && selectedAction === 'create-link'"
            class="mt-6">
            <!-- prettier-ignore-attribute class -->
            <button
              type="button"
              :aria-expanded="showAdvanced"
              :aria-controls="advancedOptionsId"
              class="-mx-1 inline-flex items-center gap-1 rounded-sm p-1 font-brand text-sm
                text-gray-500 hover:text-gray-700
                focus:outline-none focus-visible:ring-2 focus-visible:ring-brand-500
                dark:text-gray-400 dark:hover:text-gray-200"
              data-testid="secret-advanced-options-toggle"
              @click="showAdvanced = !showAdvanced">
              {{ t('web.secrets.advanced_options') }}
              <OIcon
                collection="heroicons"
                name="chevron-right"
                :class="showAdvanced ? 'rotate-90' : ''"
                class="size-4 transition-transform duration-200"
                aria-hidden="true" />
              <!-- prettier-ignore-attribute class -->
              <span
                v-if="!showAdvanced && isMarkdown"
                class="ml-1 rounded-full bg-brand-50 px-2 py-0.5 text-xs font-medium
                  text-brand-700 dark:bg-brand-900/30 dark:text-brand-300"
                data-testid="secret-advanced-options-summary">
                {{ t('web.secrets.markdown_mode') }}
              </span>
            </button>
            <div
              v-show="showAdvanced"
              :id="advancedOptionsId"
              class="mt-4"
              data-testid="secret-advanced-options">
              <MarkdownModeSwitch
                :model-value="isMarkdown"
                :disabled="isSubmitting"
                @update:model-value="setMarkdown" />
            </div>
          </div>
        </div>

        <!-- Pro tip Section -->
        <div
          v-if="showProTip"
          class="relative flex items-start gap-3 overflow-hidden bg-gradient-to-r from-brandcomp-50/90 to-brandcomp-100/60 p-5 backdrop-blur-sm dark:from-brandcomp-900/30 dark:to-brandcomp-800/20">
          <!-- Decorative blur orb -->
          <div
            class="pointer-events-none absolute -bottom-8 -right-8 size-24 rounded-full bg-brandcomp-200/40 blur-2xl dark:bg-brandcomp-700/30"
            aria-hidden="true"></div>
          <OIcon
            collection="heroicons"
            name="information-circle"
            class="relative z-10 mt-0.5 size-5 shrink-0 text-brandcomp-600 dark:text-brandcomp-500" />
          <p class="relative z-10 text-sm text-brandcomp-700 dark:text-brandcomp-300">
            {{ t('web.homepage.protip1') }}
          </p>
        </div>

        <div class="border-t border-gray-200/50 dark:border-gray-700/50">
          <!-- Actions Container -->
          <div class="p-8">
            <div class="flex flex-col sm:flex-row sm:items-center sm:justify-between sm:gap-4">
              <!-- Domain Context Indicator -->
              <div
                v-if="showDomainContext"
                class="order-1 flex items-center gap-2 text-sm sm:order-1">
                <span class="text-gray-600 dark:text-gray-400">
                  {{ t('web.LABELS.creating_links_for') }}
                </span>
                <div
                  class="inline-flex items-center gap-1.5 rounded-full px-3 py-1.5 text-sm font-medium transition-all duration-150"
                  :class="
                    currentContext.isCanonical
                      ? 'bg-gray-100 text-gray-700 dark:bg-gray-700 dark:text-gray-300'
                      : 'bg-brand-50 text-brand-700 dark:bg-brand-900/30 dark:text-brand-300'
                  "
                  role="status"
                  :aria-label="
                    t('web.LABELS.scope_indicator', { domain: currentContext.displayName })
                  "
                  data-testid="secret-domain-context-indicator">
                  <OIcon
                    collection="heroicons"
                    :name="currentContext.isCanonical ? 'user-circle' : 'building-office'"
                    class="size-4"
                    aria-hidden="true" />
                  <span class="max-w-[180px] truncate">{{ currentContext.displayName }}</span>
                </div>
              </div>

              <!-- Action Button (full-width on mobile, normal width on desktop) -->
              <div class="order-2 shrink-0 sm:order-2 sm:ml-auto">
                <div class="mb-0 mt-3 sm:mt-0">
                  <SplitButton
                    v-model:action="selectedAction"
                    :with-generate="props.withGenerate"
                    :is-submitting="isSubmitting"
                    :corner-class="cornerClass"
                    :primary-color="primaryColor"
                    :button-text-light="buttonTextLight"
                    :disabled="submitDisabled"
                    :keyboard-shortcut-enabled="true"
                    :show-keyboard-hint="false" />
                </div>
              </div>
            </div>

            <!-- Keyboard hint row (desktop only) -->
            <div
              v-if="isDesktop"
              class="mt-3 flex justify-end">
              <span class="text-xs text-gray-500 dark:text-gray-400">
                {{ shortcutHint }}
              </span>
            </div>
          </div>
        </div>
      </div>
    </form>

    <GeneratedPasswordPanel
      v-if="generatedPassword"
      :password="generatedPassword"
      @dismiss="closeGeneratedPassword" />
  </div>
</template>
