<!-- src/apps/workspace/components/forms/WorkspaceSecretForm.vue -->

<script setup lang="ts">
  /**
   * Workspace Secret Form
   *
   * A streamlined secret creation form for the workspace dashboard.
   * Privacy controls (TTL, passphrase) are managed via the parent's
   * PrivacyOptionsBar chips, not inline form fields.
   *
   * Key differences from SecretForm:
   * - Larger textarea for content
   * - Privacy inputs controlled externally via props
   * - Respects workspace mode toggle (stays on page or navigates to receipt)
   *
   * The Markdown toggle (display_type) is a chip in the parent's options
   * row, in its own group beside the privacy chips: it is a formatting
   * choice, not a privacy one. It is remembered across visits like the TTL,
   * and offered only when the platform enables Markdown (features.markdown).
   * In Markdown mode the preview sits beside the textarea on large screens,
   * so the form keeps its height, and stacks below it on smaller ones.
   */
  import { useI18n } from 'vue-i18n';
  import BasicFormAlerts from '@/shared/components/forms/BasicFormAlerts.vue';
  import GenerateDraftNote from '@/shared/components/forms/GenerateDraftNote.vue';
  import GeneratedPasswordPanel from '@/shared/components/forms/GeneratedPasswordPanel.vue';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import MarkdownPreview from '@/shared/components/ui/MarkdownPreview.vue';
  import SplitButton from '@/shared/components/ui/SplitButton.vue';
  import { useDomainContext } from '@/shared/composables/useDomainContext';
  import { usePrivacyOptions } from '@/shared/composables/usePrivacyOptions';
  import { useSharingControls } from '@/shared/composables/useSharingControls';
  import { useSecretConcealer } from '@/shared/composables/useSecretConcealer';
  import { useUnsavedInputGuard } from '@/shared/composables/useUnsavedInputGuard';
  import { loggingService } from '@/services/logging.service';
  import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
  import { useLocalReceiptStore } from '@/shared/stores/localReceiptStore';
  import { storeToRefs } from 'pinia';
  import {
    DEFAULT_CORNER_CLASS,
    DEFAULT_BUTTON_TEXT_LIGHT,
  } from '@/shared/stores/identityStore';
  import { NEUTRAL_BRAND_DEFAULTS } from '@/shared/constants/brand';
  import {
    DEFAULT_SECRET_DISPLAY_TYPE,
    SecretDisplayType,
  } from '@/schemas/contracts/secret';
  import { type LocalReceipt } from '@/types/ui/local-receipt';
  import { nanoid } from 'nanoid';
  import { computed, getCurrentScope, nextTick, ref, useId, watch } from 'vue';
  import { useMediaQuery } from '@vueuse/core';
  import SecretSizeCounter from '@/shared/components/forms/SecretSizeCounter.vue';
  import { secretSize } from '@/shared/utils/secretSize';
  import { useTextarea } from '@/shared/composables/useTextarea';
  import { useOrganizationStore } from '@/shared/stores/organizationStore';

  const { t } = useI18n();

  export interface Props {
    /** Reaches a remounted dashboard when Vue can no longer deliver created. */
    reportLateCreation?: (id: string) => void;
    /** Corner styling class */
    cornerClass?: string;
    /** Primary brand color */
    primaryColor?: string;
    /** Whether button text should be light */
    buttonTextLight?: boolean;
  }

  const props = withDefaults(defineProps<Props>(), {
    cornerClass: DEFAULT_CORNER_CLASS,
    primaryColor: NEUTRAL_BRAND_DEFAULTS.primary_color,
    buttonTextLight: DEFAULT_BUTTON_TEXT_LIGHT,
  });

  const emit = defineEmits<{
    /** Emitted after successful secret creation with the response data */
    (e: 'created', response: LocalReceipt): void;
  }>();

  const localReceiptStore = useLocalReceiptStore();
  const formScope = getCurrentScope();
  const organizations = useOrganizationStore();

  // Get global defaults
  const bootstrapStore = useBootstrapStore();
  const { recipientEnabled, defaultTtl, recipientDomains } = useSharingControls();

  const { currentContext, isContextActive, availableDomains } = useDomainContext();

  // Textarea setup with larger dimensions for workspace
  const { content, textareaRef, clearTextarea, adjustHeight } = useTextarea({
    maxHeight: 500,
    onContentChange: (value) => operations.updateField('secret', value),
  });
  const counterId = useId();
  const size = computed(() =>
    secretSize(content.value, bootstrapStore.secret_options?.content?.maximum_length)
  );

  // Secret concealer with workspace mode behavior
  const {
    form,
    validation,
    operations,
    isSubmitting,
    submit,
    generatedPassword,
    dismissGeneratedPassword,
  } = useSecretConcealer({
      draftWorkspaceId: () => organizations.currentOrganization?.objid,
      // Stay mode; useSecretConcealer decides what it covers (staysOnPage).
      stayOnPage: () => localReceiptStore.workspaceMode,
      onSuccess: (response, { hasPassphrase }) => {
        const timestamp = Date.now();
        const action = selectedAction.value;
        const domain = currentContext.value.domain;

        loggingService.debug('[WorkspaceSecretForm] onSuccess', {
          timestamp,
          action,
          domain,
          receiptId: response?.record?.receipt?.identifier,
          receiptShortid: response?.record?.receipt?.shortid,
          workspaceMode: localReceiptStore.workspaceMode,
          hasPassphrase,
          ttl: form.ttl,
        });

        if (!response) throw new Error('Response is missing');
        if (formScope?.active === false) {
          props.reportLateCreation?.(response.record.receipt.identifier);
          return;
        }

        const newMessage: LocalReceipt = {
          id: nanoid(),
          receiptExtid: response.record.receipt.identifier,
          receiptShortid: response.record.receipt.shortid,
          secretExtid: response.record.secret.identifier,
          secretShortid: response.record.secret.shortid,
          shareDomain: response.record.share_domain,
          hasPassphrase,
          ttl: response.record.secret.secret_ttl,
          createdAt: Date.now(),
        };
        // Add the message to the store
        localReceiptStore.addReceipt(newMessage);

        // Preserve TTL before reset (sticky setting)
        const preservedTtl = form.ttl;

        operations.reset();
        clearTextarea();
        // reset() restores the submitted domain after clearing the fields.
        // A check may have changed the picker while the request was pending.
        useCurrentDomain();

        // Restore TTL to previous value (sticky across submissions)
        operations.updateField('ttl', preservedTtl as number);
        // Same for the Markdown toggle
        restorePreferredDisplayType();

        loggingService.debug('[WorkspaceSecretForm] receipt created', {
          timestamp,
          action,
          domain,
          receiptShortid: newMessage.receiptShortid,
          secretShortid: newMessage.secretShortid,
        });
        emit('created', newMessage);
      },
    });

  // Initialize TTL on mount: restore the user's last-used value when it is
  // still a valid option, otherwise fall back to the configured default.
  // Persisted as a minor preference via localReceiptStore (localStorage).
  // The stored value is passed as the selection so that a lifetime outside
  // the presets (a non-preset ceiling picked earlier, e.g. 3602 s) counts as
  // an option while it is within the ceiling, instead of resetting.
  const preferredTtl = localReceiptStore.preferredTtl;
  const { lifetimeOptions } = usePrivacyOptions(undefined, () => preferredTtl ?? 0);
  const isValidPreferredTtl =
    preferredTtl != null && lifetimeOptions.value.some((opt) => opt.value === preferredTtl);
  operations.updateField('ttl', isValidPreferredTtl ? preferredTtl : defaultTtl.value);

  // Initialize the Markdown toggle the same way: last-used value from
  // localReceiptStore (localStorage), plain text when nothing is stored. A
  // remembered 'markdown' is ignored while the platform has Markdown off
  // (features.markdown): the API would refuse it, and there is no chip to
  // turn it off. The stored preference is kept for when it is back on.
  const { features } = storeToRefs(bootstrapStore);
  const markdownEnabled = computed(() => features.value?.markdown === true);
  const restorePreferredDisplayType = () => {
    const preferred = markdownEnabled.value ? localReceiptStore.preferredDisplayType : null;
    operations.updateField('display_type', preferred ?? DEFAULT_SECRET_DISPLAY_TYPE);
  };
  restorePreferredDisplayType();

  const isMarkdown = computed(() => form.display_type === SecretDisplayType.MARKDOWN);

  // The textarea narrows to half width when the preview moves beside it, so
  // its auto-height (sized from scrollHeight) is recomputed after the layout
  // changes, not only on the next keystroke.
  const showPreview = computed(() => isMarkdown.value && !size.value.overLimit);
  watch(showPreview, () => nextTick(adjustHeight));

  // The picker falls back automatically when a refresh retires its selection.
  // Keep the draft's domain until the sender accepts the replacement or
  // chooses another available domain. A workspace switch starts a new list.
  const hasDraft = computed(() => Boolean(content.value || form.recipient || form.passphrase));
  const needsDomainConfirmation = computed(() => form.share_domain !== currentContext.value.domain);
  const useCurrentDomain = () => operations.updateField('share_domain', currentContext.value.domain);

  watch(
    [() => currentContext.value.domain, () => organizations.currentOrganization?.extid],
    ([, workspace], [previous, previousWorkspace]) => {
      if (
        previous &&
        workspace === previousWorkspace &&
        hasDraft.value &&
        !availableDomains.value.includes(previous)
      ) return;
      useCurrentDomain();
    },
    { immediate: true, flush: 'sync' }
  );
  watch(hasDraft, (draft) => {
    if (!draft) useCurrentDomain();
  }, { flush: 'sync' });

  const confirmDomain = async (event: MouseEvent) => {
    const owner = (event.currentTarget as HTMLButtonElement).form;
    useCurrentDomain();
    await nextTick();
    const submitButton = owner?.querySelector<HTMLButtonElement>('button[type="submit"]');
    if (submitButton && !submitButton.disabled) submitButton.focus();
    else if (selectedAction.value === 'create-link') textareaRef.value?.focus();
    else generatorHeading.value?.focus();
  };

  // Compute whether the form has content
  const hasContent = computed(
    () => !!content.value && content.value.trim().length > 0
  );

  // Ask before the page unloads while secret content is unsubmitted (reload,
  // tab close, hard navigation, or a forced page load, ADR-046). Registered
  // only while there is content; never persisted to browser storage.
  useUnsavedInputGuard(hasContent);

  // The action the submit button runs. This form owns it: the fields shown
  // depend on it. SplitButton displays it and reports a choice from its menu.
  const selectedAction = ref<'create-link' | 'generate-password'>('create-link');

  // Create Link needs content. Generate does not run over a typed draft,
  // which it would replace (see handleSubmit).
  const submitDisabled = computed(() =>
    needsDomainConfirmation.value ||
    (selectedAction.value === 'create-link'
      ? !hasContent.value || size.value.overLimit
      : hasContent.value)
  );

  // Recipient field shows in both modes unless ui.capabilities.recipient is
  // explicitly disabled. An unset flag is treated as enabled (config default).
  // Generated passwords are mailed too, so hiding the field in generate mode
  // silently dropped the only way to reach the recipient.
  const showRecipient = computed(() => recipientEnabled.value);

  // Platform detection for keyboard hint (desktop only)
  const isDesktop = useMediaQuery('(min-width: 640px)');
  const isMac = computed(() =>
    typeof navigator !== 'undefined' && /Mac|iPod|iPhone|iPad/.test(navigator.platform)
  );
  const shortcutHint = computed(() => (isMac.value ? '⌘ Enter' : 'Ctrl Enter'));

  // Form submission handlers
  const handleSubmit = () => {
    if (needsDomainConfirmation.value) return;
    // Use appropriate submission type based on selected action
    if (selectedAction.value === 'generate-password') {
      if (hasContent.value) return;
      return submit('generate');
    }
    if (size.value.overLimit) return;
    return submit('conceal');
  };

  // Generate mode with a draft in the hidden content field: the note in the
  // generator panel offers these two ways out. Each one removes the note, and
  // with it the button that had focus, so focus is placed by hand.
  const generatorHeading = ref<HTMLElement | null>(null);
  const returnToDraft = async () => {
    selectedAction.value = 'create-link';
    await nextTick();
    textareaRef.value?.focus();
  };
  const clearDraft = async () => {
    clearTextarea();
    await nextTick();
    generatorHeading.value?.focus();
  };

  // The panel goes away with the button that was pressed: back to the form.
  const closeGeneratedPassword = async () => {
    dismissGeneratedPassword();
    await nextTick();
    if (selectedAction.value === 'create-link') textareaRef.value?.focus();
    else generatorHeading.value?.focus();
  };

  // The options bar sits outside the form. Count choices made there as
  // edits too, but not restored preferences or automatic lifetime limits.
  const currentTtl = computed(() => form.ttl as number);
  const currentPassphrase = computed(() => form.passphrase as string);

  const updateTtl = (value: number) => {
    organizations.noteDraftEdit();
    operations.updateField('ttl', value);
    // Remember the choice so it is restored on the next page load
    localReceiptStore.setPreferredTtl(value);
  };

  const updatePassphrase = (value: string) => {
    organizations.noteDraftEdit();
    operations.updateField('passphrase', value);
  };

  const currentDisplayType = computed(() => form.display_type);
  // Generate mode sends no display_type (a generated value is always text),
  // so the parent hides its Markdown chip there, as the homepage does.
  const offersDisplayType = computed(() => selectedAction.value === 'create-link');

  const updateDisplayType = (value: SecretDisplayType) => {
    organizations.noteDraftEdit();
    operations.updateField('display_type', value);
    // Remember the choice so it is restored on the next page load
    localReceiptStore.setPreferredDisplayType(value);
  };

  defineExpose({
    currentTtl,
    currentPassphrase,
    currentDisplayType,
    offersDisplayType,
    updateTtl,
    updatePassphrase,
    updateDisplayType,
    isSubmitting,
  });
</script>

<template>
  <div class="mx-auto max-w-full space-y-6">
    <!--
      Alert Display. Kept below the PrivacyOptionsBar (z-10) so an open TTL or
      passphrase popover is not covered by the banner, and above the form card.
    -->
    <BasicFormAlerts
      :errors="Array.from(validation.errors.values())"
      class="sticky top-4 z-[5]" />

    <form
      @input.capture.once="organizations.noteDraftEdit()"
      @submit.prevent="handleSubmit"
      :aria-busy="isSubmitting"
      class="space-y-6">
      <!-- Main Content Card -->
      <div
        :class="[cornerClass]"
        class="overflow-visible border border-gray-200/60
          bg-gradient-to-br from-white to-gray-50/30
          shadow-[0_4px_16px_rgb(0,0,0,0.08),0_1px_4px_rgb(0,0,0,0.06)]
          backdrop-blur-sm
          dark:border-gray-700/60 dark:from-slate-900 dark:to-slate-800/30
          dark:shadow-[0_4px_16px_rgb(0,0,0,0.3),0_1px_4px_rgb(0,0,0,0.2)]">
        <!-- Content Section -->
        <div class="p-6">
          <!-- Textarea for Create Link mode -->
          <div v-show="selectedAction === 'create-link'">
            <label
              id="workspaceSecretLabel"
              class="sr-only">
              {{ t('web.secrets.secret_content') || 'Secret Content' }}
            </label>

            <!--
              Markdown mode on large screens: source and preview side by side.
              The textarea column sets the row height; the preview box fills
              it and scrolls (h-0 with a 0px flex basis keeps its content from
              growing the row). Below lg, and in plain-text mode, the preview
              stacks.
            -->
            <div
              :class="showPreview ? 'lg:grid lg:grid-cols-2 lg:gap-x-4' : ''">
              <div>
                <!-- prettier-ignore-attribute class -->
                <div
                  v-if="showPreview"
                  aria-hidden="true"
                  class="mb-1 hidden items-center gap-1.5 text-xs font-medium tracking-wide
                    text-gray-500 uppercase lg:flex dark:text-gray-400">
                  <OIcon
                    collection="mdi"
                    name="language-markdown"
                    class="size-3.5"
                    aria-hidden="true" />
                  {{ t('web.secrets.markdown_source') }}
                </div>
                <div class="relative">
                  <textarea
                    ref="textareaRef"
                    v-model="content"
                    dir="auto"
                    :disabled="isSubmitting"
                    :aria-invalid="size.overLimit || undefined"
                    :aria-describedby="size.overLimit ? counterId : undefined"
                    :class="[cornerClass]"
                    style="min-height: 280px; max-height: 500px"
                    class="block w-full resize-none
                      rounded-lg border border-gray-200/60 p-4
                      font-mono text-base leading-relaxed
                      text-gray-900 transition-all
                      duration-300 placeholder:text-gray-400
                      bg-white/80 backdrop-blur-sm
                      hover:border-gray-300/80 hover:bg-white/90
                      focus:border-blue-500/80 focus:bg-white
                      focus:ring-4 focus:ring-blue-500/20
                      disabled:bg-gray-50/80 disabled:text-gray-500
                      dark:border-gray-700/60 dark:bg-slate-800/80
                      dark:text-white dark:placeholder:text-gray-500
                      dark:hover:border-gray-600/80 dark:hover:bg-slate-800/90
                      dark:focus:border-blue-400/80 dark:focus:bg-slate-800
                      dark:focus:ring-blue-400/20
                      dark:disabled:bg-slate-900/50"
                    :placeholder="t('web.COMMON.secret_placeholder')"
                    aria-labelledby="workspaceSecretLabel">
                  </textarea>

                  <SecretSizeCounter :id="counterId" :size="size" />
                </div>
              </div>

              <MarkdownPreview
                v-if="showPreview"
                class="lg:mt-0 lg:flex lg:flex-col"
                :source="content"
                :corner-class="cornerClass"
                box-class="max-h-[500px] p-4 lg:h-0 lg:max-h-none lg:grow lg:basis-0" />
            </div>
          </div>

          <!-- Generate Password display for Generate mode -->
          <div
            v-show="selectedAction === 'generate-password'"
            :class="[cornerClass]"
            class="relative overflow-hidden rounded-lg border border-brand-200/50
              bg-gradient-to-br from-brand-50/80 to-purple-50/40
              shadow-[0_4px_20px_rgb(0,0,0,0.08)] backdrop-blur-sm
              dark:border-brand-700/50 dark:from-brand-900/30 dark:to-purple-900/20
              dark:shadow-[0_4px_20px_rgb(0,0,0,0.3)]"
            style="min-height: 280px"
            aria-labelledby="generatedPasswordHeader"
            aria-describedby="generatedPasswordDesc"
            role="region">
            <!-- Decorative blur orbs -->
            <div
              class="pointer-events-none absolute -left-12 -top-12 size-32
                rounded-full bg-gradient-to-br from-brand-300/30 to-purple-300/20 blur-3xl"
              aria-hidden="true"></div>
            <div
              class="pointer-events-none absolute -bottom-12 -right-12 size-32
                rounded-full bg-gradient-to-br from-purple-300/30 to-brand-300/20 blur-3xl"
              aria-hidden="true"></div>

            <div class="relative z-10 flex h-full min-h-[280px] flex-col items-center justify-center space-y-4 p-6 text-center">
              <div class="flex justify-center">
                <div
                  class="animate-[pulse_2s_ease-in-out_infinite] rounded-full
                    bg-gradient-to-br from-brand-100 to-purple-100 p-4
                    shadow-[0_0_0_0_rgba(var(--color-brand-500),0.5)]
                    dark:from-brand-900/50 dark:to-purple-900/50">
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

          <!--
            Recipient Field, shown in both modes: generated passwords are
            mailed too. It sits below the content area and the generator panel
            so the reading order stays "what gets shared" then "who receives it".
          -->
          <div
            v-if="showRecipient"
            class="mt-4">
            <label
              for="workspace-recipient"
              class="mb-1 block font-brand text-sm text-gray-600 dark:text-gray-300">
              {{ t('web.COMMON.secret_recipient_address') || 'Email Recipient' }}
            </label>
            <p v-if="recipientDomains?.length" class="mb-2 text-sm text-gray-600 dark:text-gray-300">
              {{ t('web.secrets.allowed_recipient_domains', { domains: recipientDomains.join(', ') }) }}
            </p>
            <div class="relative">
              <input
                id="workspace-recipient"
                :value="form.recipient"
                type="text"
                inputmode="email"
                autocapitalize="none"
                :spellcheck="false"
                name="recipient[]"
                autocomplete="email"
                :disabled="isSubmitting"
                :placeholder="t('web.COMMON.email_placeholder')"
                :class="[cornerClass]"
                class="w-full border border-gray-200/60 bg-white/80 backdrop-blur-sm
                  py-2.5 pl-4 pr-4 text-sm text-gray-900 placeholder:text-gray-400
                  transition-colors duration-200
                  hover:border-gray-300/80 hover:bg-white/90
                  focus:border-blue-500/80 focus:bg-white focus:outline-none focus:ring-4 focus:ring-blue-500/20
                  dark:border-gray-700/60 dark:bg-slate-800/80 dark:text-white dark:placeholder:text-gray-500
                  dark:hover:border-gray-600/80 dark:hover:bg-slate-800/90
                  dark:focus:border-blue-400/80 dark:focus:bg-slate-800 dark:focus:ring-blue-400/20"
                @input="(e) => operations.updateField('recipient', (e.target as HTMLInputElement).value.trim())" />
            </div>
          </div>
        </div>

        <!-- Actions Footer -->
        <div class="border-t border-gray-200/50 dark:border-gray-700/50">
          <div class="p-4 sm:p-6">
            <div
              v-if="needsDomainConfirmation"
              class="mb-4 rounded-lg bg-amber-50 p-4 text-sm wrap-anywhere text-amber-950
                dark:bg-amber-950 dark:text-amber-100">
              <p role="alert">
                {{ availableDomains.length
                  ? t('web.dashboard.link_domain_unavailable', { domain: form.share_domain })
                  : t('web.dashboard.no_link_domain') }}
              </p>
              <button
                v-if="currentContext.domain"
                :key="currentContext.domain"
                type="button"
                data-testid="confirm-link-domain"
                :disabled="isSubmitting"
                class="mt-2 rounded border border-current px-3 py-2 font-medium
                  hover:underline focus-visible:outline-2 focus-visible:outline-offset-2"
                @click="confirmDomain">
                {{ t('web.dashboard.use_link_domain', { domain: currentContext.domain }) }}
              </button>
            </div>

            <!-- Main action row -->
            <div
              class="flex items-center justify-between gap-4">
              <!-- Domain Context Indicator (sm+ only; on mobile it appears in the CTA button) -->
              <div
                v-if="isContextActive && currentContext.domain"
                class="hidden items-center text-base font-brand sm:flex">
                <div
                  class="inline-flex items-center gap-1.5 rounded-full px-3
                    py-1.5 text-base font-medium transition-all duration-150"
                  :class="
                    currentContext.isCanonical
                      ? 'bg-gray-100 text-gray-700 dark:bg-gray-700 dark:text-gray-300'
                      : 'bg-brand-50 text-brand-700 dark:bg-brand-900/30 dark:text-brand-300'
                  "
                  role="status"
                  :aria-label="
                    t('web.LABELS.scope_indicator', {
                      domain: currentContext.displayName,
                    })
                  ">
                  <OIcon
                    collection="heroicons"
                    :name="
                      currentContext.isCanonical
                        ? 'user-circle'
                        : 'building-office'
                    "
                    class="size-4"
                    aria-hidden="true" />
                  <span class="max-w-[180px] truncate">
                    {{ currentContext.displayName }}
                  </span>
                </div>
              </div>

              <!-- Submit Area (full-width on mobile, right-aligned on sm+) -->
              <div class="flex w-full items-center gap-2.5 sm:ml-auto sm:w-auto">
                <SplitButton
                  v-model:action="selectedAction"
                  :with-generate="true"
                  :is-submitting="isSubmitting"
                  :corner-class="cornerClass"
                  :primary-color="primaryColor"
                  :button-text-light="buttonTextLight"
                  :disabled="submitDisabled"
                  :keyboard-shortcut-enabled="true"
                  @update:action="organizations.noteDraftEdit()"
                  :show-keyboard-hint="false"
                  :subtitle="isContextActive && currentContext.domain ? currentContext.displayName : ''" />
              </div>
            </div>

            <!-- Keyboard hint row (desktop only) -->
            <div
              v-if="isDesktop"
              class="mt-2 flex justify-end">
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
