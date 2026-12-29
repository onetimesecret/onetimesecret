<!-- src/apps/workspace/account/settings/ProfileSettings.vue -->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
  import { useAccount } from '@/shared/composables/useAccount';
  import { useWorkspaceLabels } from '@/apps/workspace/composables/useWorkspaceLabels';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import LanguageToggle
    from '@/shared/components/ui/LanguageToggle.vue';
  import SettingsLayout
    from '@/apps/workspace/layouts/SettingsLayout.vue';
  import ThemeToggle
    from '@/shared/components/ui/ThemeToggle.vue';
  import { useLocaleSaveNoticeTarget } from '@/shared/composables/useLocaleSaveNoticeTarget';
  import {
    useBootstrapStore,
  } from '@/shared/stores/bootstrapStore';
  import { useProductIdentity } from '@/shared/stores/identityStore';
  import { useNotificationsStore } from '@/shared/stores/notificationsStore';
  import { useOrganizationStore } from '@/shared/stores/organizationStore';
  import { storeToRefs } from 'pinia';
  import { formatDisplayDate } from '@/utils/format';
  import { isOwnerOrAdminOf } from '@/utils/features';
  import axios from 'axios';
  import { computed, ref, onMounted, useId, watch } from 'vue';

  const { t } = useI18n();
  const { accountInfo, error: accountError, fetchAccountInfo } = useAccount();
  const organizationStore = useOrganizationStore();
  const notifications = useNotificationsStore();

  const bootstrapStore = useBootstrapStore();
  const { i18n_enabled, has_password } = storeToRefs(bootstrapStore);
  const { isCustom } = storeToRefs(useProductIdentity());
  const canChangeEmail = computed(() => has_password.value && isOwnerOrAdminOf(bootstrapStore));
  const isOwner = computed(() => bootstrapStore.organization?.current_user_role === 'owner');

  const currentEmail = computed(
    () => bootstrapStore.email
  );

  const emailVerified = computed(() => accountInfo.value?.email_verified);
  const verificationStatus = ref<HTMLElement | null>(null);
  const verificationStatusId = useId();
  const verificationLabel = computed(() => {
    if (accountError.value) return t('web.auth.account.verification_unavailable');
    if (emailVerified.value === undefined) return t('web.auth.account.checking_verification');
    return emailVerified.value ? t('web.auth.account.verified') : t('web.auth.account.not_verified');
  });

  // Keep the retry button mounted while fetchAccountInfo clears the previous error.
  const retrying = ref(false);
  const retryAccountInfo = async (event: MouseEvent) => {
    if (retrying.value) return;
    const button = event.currentTarget;
    retrying.value = true;
    try {
      const account = await fetchAccountInfo();
      if (account && document.activeElement === button) {
        verificationStatus.value?.focus({ preventScroll: true });
      }
    } finally {
      retrying.value = false;
    }
  };

  const accountCreatedDate = computed(() => {
    if (!accountInfo.value?.created_at) return '';
    return formatDisplayDate(new Date(accountInfo.value.created_at));
  });

  // A save resumed on page load has no local choice. Keep its warning
  // at the top until the user selects a language here.
  const hasSelectedLanguage = ref(false);
  const languagePicker = ref<HTMLElement | null>(null);
  const localeSaveNoticeTarget = useLocaleSaveNoticeTarget();

  // Allow the menu to close and restore focus. A slow save must not pull
  // someone back after they have moved to another control.
  const showLanguageSaveFailure = () => {
    requestAnimationFrame(() => {
      const target = localeSaveNoticeTarget.value;
      const picker = languagePicker.value;
      if (!target?.childElementCount || !picker?.contains(document.activeElement)) return;

      target.scrollIntoView({ block: 'nearest' });
      // Keep the picker visible if both cannot fit on a short screen.
      picker.scrollIntoView({ block: 'nearest' });
    });
  };

  const isLoading = ref(false);

  const handleThemeChange = async (
    _isDark: boolean
  ) => {
    isLoading.value = true;
    try {
      // TODO: Persist theme preference to user settings
    } catch (error) {
      console.error('Error changing theme:', error);
    } finally {
      isLoading.value = false;
    }
  };

  /*
   * Default workspace. Here rather than only on /orgs ("Make default"),
   * which is owner-only: a user who joined by invitation or tenant SSO owns
   * nothing, yet can belong to several organizations and needs to choose
   * where a new session starts. The endpoint only requires membership.
   */
  const defaultWorkspaceId = useId();
  const defaultWorkspaceLabelId = useId();
  const defaultWorkspaceDescriptionId = useId();

  // The list endpoint already leaves out archived organizations.
  const organizations = computed(() => organizationStore.organizations);
  const { workspaceLabel } = useWorkspaceLabels(organizations);
  // Not on a custom domain: the domain chooses the workspace there, and the
  // endpoint refuses organizations outside the membership's domain scope.
  // The list is not filtered by domain, so the row would offer refusals.
  // Same rule as the workspace switcher (useScopeSwitcherVisibility).
  const showDefaultWorkspace = computed(
    () => !isCustom.value && organizations.value.length > 1
  );

  // This user's default (is_current_user_default), not the owner's
  // auto-created workspace (is_default). Empty when none is recorded, e.g.
  // an invitee who has not chosen one: the select then shows "Not set"
  // instead of implying the first organization.
  const savedDefaultOrg = computed(() =>
    organizations.value.find((org) => org.is_current_user_default)
  );
  const currentDefaultObjid = computed(() => savedDefaultOrg.value?.objid ?? '');
  // What the select shows. Choosing saves nothing: the Save button does
  // (WCAG 3.2.2; arrow keys on a closed select fire `change` in some
  // browsers).
  const selectedDefaultObjid = ref('');
  const savingDefaultObjid = ref<string | null>(null);
  const isSavingDefault = computed(() => savingDefaultObjid.value !== null);

  // The organization chosen but not saved yet, if it is still in the list.
  const unsavedDefaultOrg = computed(() => {
    const objid = selectedDefaultObjid.value;
    if (!organizationStore.defaultUnconfirmed && objid === currentDefaultObjid.value) return null;
    return organizations.value.find((o) => o.objid === objid) ?? null;
  });
  const canSaveDefault = computed(
    () => unsavedDefaultOrg.value !== null && !isSavingDefault.value
  );

  // Follow the saved default (first load, "Make default" on /orgs, a store
  // reset) unless the select holds an unsaved choice.
  watch(
    currentDefaultObjid,
    (objid, previous) => {
      // A user can reselect the old default while the save waits. Keep
      // that edit even when a different workspace was saved elsewhere.
      if (isSavingDefault.value && selectedDefaultObjid.value !== savingDefaultObjid.value) return;
      if (previous === undefined || selectedDefaultObjid.value === previous) {
        selectedDefaultObjid.value = objid;
      }
    },
    { immediate: true }
  );

  // Drop an unsaved choice whose organization left the list.
  watch(organizations, (orgs) => {
    const objid = selectedDefaultObjid.value;
    if (objid && !orgs.some((o) => o.objid === objid)) {
      selectedDefaultObjid.value = currentDefaultObjid.value;
    }
  });

  /**
   * Save the chosen default. The server also selects the organization for
   * this session, and the store makes it current in this tab, as "Make
   * default" on /orgs does. On failure the choice stays in the select, so
   * Save can be pressed again.
   *
   * The button is aria-disabled, not disabled, while there is nothing to
   * save: a disabled button drops keyboard focus when it was just pressed.
   */
  const handleSaveDefaultWorkspace = async () => {
    const org = unsavedDefaultOrg.value;
    if (!org || isSavingDefault.value) return;

    const name = workspaceLabel(org);
    savingDefaultObjid.value = org.objid;
    try {
      const result = await organizationStore.setDefaultOrganization(org);
      if (result.changedElsewhere || result.unavailable) {
        notifications.show(
          result.changedElsewhere
            ? t('web.organizations.make_default_changed')
            : t('web.organizations.make_default_unavailable', { name }),
          'info',
          'top'
        );
        return;
      }
      // Another session may have changed the default before the list refreshed.
      if (savedDefaultOrg.value?.objid !== org.objid) return;
      notifications.show(
        t('web.organizations.make_default_success', { name: workspaceLabel(savedDefaultOrg.value) }),
        'success',
        'top'
      );
    } catch (error) {
      // Signed out while the change waited its turn; nothing to report.
      if (axios.isCancel(error)) return;
      console.error('[ProfileSettings] Error setting default organization:', error);
      notifications.show(
        organizationStore.defaultUnconfirmed
          ? t('web.organizations.make_default_unconfirmed')
          : t('web.organizations.make_default_error', { name }),
        'error',
        'top'
      );
    } finally {
      savingDefaultObjid.value = null;
    }
  };

  /*
   * Load the organization list if nobody has. On workspace pages
   * OrganizationContextBar usually starts that fetch first, and a second
   * fetchOrganizations() would cancel it (and skip the bar's fallback
   * selection), so wait while a list fetch is in flight and check again
   * once it settles. Signing out resets the store; that is no reason to
   * fetch.
   */
  let listRequested = false;
  const loadOrganizationsIfMissing = async () => {
    if (!bootstrapStore.authenticated) return;
    if (organizationStore.isListFetched || organizationStore.isListLoading || listRequested) return;
    listRequested = true;
    try {
      await organizationStore.fetchOrganizations();
    } catch (error) {
      if (axios.isCancel(error)) {
        // Superseded by another list fetch; check again once that settles.
        listRequested = false;
        return;
      }
      // Not retried: the row stays hidden.
      console.error('[ProfileSettings] Failed to fetch organizations:', error);
    }
  };

  watch(
    () => [organizationStore.isListFetched, organizationStore.isListLoading],
    () => {
      void loadOrganizationsIfMissing();
    }
  );

  onMounted(async () => {
    await Promise.all([fetchAccountInfo(), loadOrganizationsIfMissing()]);
  });
</script>

<template>
  <SettingsLayout>
    <div class="space-y-8">
      <!-- Email Address -->
      <section
        class="rounded-lg border border-gray-200/60
          bg-white/60 shadow-sm backdrop-blur-sm dark:border-gray-700/60
          dark:bg-gray-800/60">
        <div
          class="border-b border-gray-200 px-6 py-4
            dark:border-gray-700">
          <h2 class="flex items-center gap-3 text-lg font-semibold text-gray-900 dark:text-white">
            <OIcon
              collection="heroicons"
              name="envelope"
              class="size-5 shrink-0 text-gray-500 dark:text-gray-400"
              aria-hidden="true" />
            {{ t('web.auth.account.email') }}
          </h2>
        </div>

        <div class="px-6 py-4">
          <div class="flex flex-wrap items-center justify-between gap-3">
            <div class="min-w-0 wrap-anywhere">
              <div>
                <p
                  class="font-medium text-gray-900
                    dark:text-white">
                  {{ currentEmail }}
                </p>
                <div
                  class="mt-1 flex flex-wrap items-center gap-1.5">
                  <!-- SSO users: show linked status -->
                  <template v-if="!has_password">
                    <OIcon
                      collection="heroicons"
                      name="link-solid"
                      class="size-4 text-brand-600
                        dark:text-brand-400"
                      aria-hidden="true" />
                    <span
                      class="text-sm text-brand-600
                        dark:text-brand-400">
                      {{ t('web.auth.account.sso_linked') }}
                    </span>
                  </template>
                  <!-- Password users: show verification status.
                       Light mode uses green-700: green-600 small text on
                       this translucent card is ~3.2:1, below WCAG AA 4.5:1. -->
                  <template v-else>
                    <OIcon
                      v-if="emailVerified"
                      collection="heroicons"
                      name="check-circle-solid"
                      class="size-4 text-green-700
                        dark:text-green-400"
                      aria-hidden="true" />
                    <span
                      :id="verificationStatusId"
                      ref="verificationStatus"
                      role="status"
                      tabindex="-1"
                      :class="[
                        'text-sm',
                        emailVerified
                          ? 'text-green-700 dark:text-green-400'
                          : 'text-gray-600 dark:text-gray-400',
                      ]">
                      {{ verificationLabel }}
                    </span>
                    <button
                      v-if="accountError || retrying"
                      type="button"
                      :aria-describedby="verificationStatusId"
                      :aria-disabled="retrying"
                      class="min-h-6 text-sm font-medium text-brand-700 underline
                        underline-offset-2 aria-disabled:cursor-wait dark:text-brand-300"
                      @click="retryAccountInfo">
                      {{ t('web.auth.session.retry') }}
                    </button>
                  </template>
                </div>
              </div>
            </div>
            <router-link
              v-if="canChangeEmail"
              to="/account/settings/profile/email"
              class="inline-flex items-center gap-2
                text-sm font-medium text-brand-600
                hover:text-brand-700
                dark:text-brand-400
                dark:hover:text-brand-300">
              {{
                t('web.settings.profile.change_email')
              }}
              <OIcon
                collection="heroicons"
                name="arrow-right-solid"
                class="size-4"
                aria-hidden="true" />
            </router-link>
          </div>

          <div
            v-if="accountCreatedDate"
            class="mt-4 border-t border-gray-200 pt-4 dark:border-gray-700">
            <p class="text-sm font-medium text-gray-700 dark:text-gray-300">
              {{ t('web.auth.account.created') }}
            </p>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
              {{ accountCreatedDate }}
            </p>
          </div>
        </div>
      </section>

      <!-- Preferences -->
      <section
        class="rounded-lg border border-gray-200/60
          bg-white/60 shadow-sm backdrop-blur-sm dark:border-gray-700/60
          dark:bg-gray-800/60">
        <div
          class="border-b border-gray-200 px-6 py-4
            dark:border-gray-700">
          <h2 class="flex items-center gap-3 text-lg font-semibold text-gray-900 dark:text-white">
            <OIcon
              collection="heroicons"
              name="adjustments-horizontal-solid"
              class="size-5 shrink-0 text-gray-500 dark:text-gray-400"
              aria-hidden="true" />
            {{ t('web.settings.preferences') }}
          </h2>
        </div>

        <div class="divide-y divide-gray-200 dark:divide-gray-700">
          <!-- Theme Setting -->
          <div class="px-6 py-4">
            <div class="flex items-center justify-between">
              <div class="flex items-center gap-3">
                <OIcon
                  collection="carbon"
                  name="light-filled"
                  class="size-5 text-gray-500 dark:text-gray-400"
                  aria-hidden="true" />
                <div>
                  <p class="font-medium text-gray-900 dark:text-white">
                    {{ t('web.COMMON.appearance') }}
                  </p>
                  <p class="text-sm text-gray-500 dark:text-gray-400">
                    {{ t('web.settings.theme.choose_light_or_dark_theme') }}
                  </p>
                </div>
              </div>
              <ThemeToggle
                @theme-changed="handleThemeChange"
                :disabled="isLoading"
                :aria-busy="isLoading" />
            </div>
          </div>

          <!-- Language Setting -->
          <div
            v-if="i18n_enabled"
            class="px-6 py-4">
            <div
              ref="languagePicker"
              class="flex items-center justify-between">
              <div class="flex items-center gap-3">
                <OIcon
                  collection="heroicons"
                  name="language"
                  class="size-5 text-gray-500 dark:text-gray-400"
                  aria-hidden="true" />
                <div>
                  <p class="font-medium text-gray-900 dark:text-white">
                    {{ t('web.COMMON.language') }}
                  </p>
                  <p class="text-sm text-gray-500 dark:text-gray-400">
                    {{ t('web.settings.language.select_your_preferred_language') }}
                  </p>
                </div>
              </div>
              <LanguageToggle
                @locale-selected="hasSelectedLanguage = true"
                @locale-changed="showLanguageSaveFailure" />
            </div>
            <div
              v-if="hasSelectedLanguage"
              ref="localeSaveNoticeTarget"
              class="scroll-mb-[calc(var(--workspace-mobile-nav-height,3.5625rem)+0.5rem)]
                md:scroll-mb-[calc(var(--workspace-footer-height,6rem)+0.5rem)]"></div>

            <div
              v-if="isOwner"
              class="mt-4 space-y-4">
              <!-- Translation Notice -->
              <div class="rounded-lg bg-blue-50 p-4 dark:bg-blue-900/20">
                <div class="prose prose-sm prose-blue max-w-none dark:prose-invert">
                  <p class="text-sm text-blue-700 dark:text-blue-300">
                    {{ t('web.translations.as_we_add_new_features_our_translations_graduall') }}
                  </p>
                  <p class="text-sm text-blue-700 dark:text-blue-300">
                    {{ t('web.translations.were_grateful_to_the') }}
                    <a
                      href="https://docs.onetimesecret.com/en/translations/"
                      target="_blank"
                      rel="noopener noreferrer"
                      class="font-medium underline hover:no-underline">
                      {{ t('web.translations.25_contributors') }}
                    </a>
                    {{ t('web.translations.whove_helped_with_translations_as_we_continue_to') }}
                  </p>
                  <p class="text-sm text-blue-700 dark:text-blue-300">
                    {{ t('web.translations.if_youre_interested_in_translation') }}
                    <a
                      href="https://github.com/onetimesecret/onetimesecret"
                      target="_blank"
                      rel="noopener noreferrer"
                      class="font-medium underline hover:no-underline">
                      {{ t('web.translations.our_github_project') }}
                    </a>
                    {{ t('web.translations.welcomes_contributors_for_both_existing_and_new_') }}
                  </p>
                </div>
              </div>
            </div>
          </div>

          <!-- Default Workspace Setting -->
          <div
            v-if="showDefaultWorkspace"
            class="px-6 py-4"
            data-testid="default-workspace-setting">
            <div class="flex flex-col gap-4 sm:flex-row sm:items-center sm:justify-between">
              <div class="flex min-w-0 items-center gap-3 wrap-anywhere">
                <OIcon
                  collection="heroicons"
                  name="building-office"
                  class="size-5 shrink-0 text-gray-500 dark:text-gray-400"
                  aria-hidden="true" />
                <div>
                  <label
                    :id="defaultWorkspaceLabelId"
                    :for="defaultWorkspaceId"
                    class="font-medium text-gray-900 dark:text-white">
                    {{ t('web.settings.default_workspace.title') }}
                  </label>
                  <p
                    :id="defaultWorkspaceDescriptionId"
                    class="text-sm text-gray-500 dark:text-gray-400">
                    {{ t('web.settings.default_workspace.description') }}
                    <span
                      v-if="organizationStore.defaultUnconfirmed"
                      class="mt-1 block">
                      {{ t('web.organizations.make_default_unconfirmed') }}
                    </span>
                    <span
                      v-else-if="unsavedDefaultOrg"
                      class="mt-1 flex flex-wrap items-center gap-1.5">
                      <span
                        class="rounded-full border border-current px-2 py-0.5 text-xs font-medium">
                        {{ t('web.organizations.default') }}
                      </span>
                      <bdi>{{
                        savedDefaultOrg
                          ? workspaceLabel(savedDefaultOrg)
                          : t('web.settings.default_workspace.not_set')
                      }}</bdi>
                    </span>
                  </p>
                </div>
              </div>
              <div class="flex items-center gap-2 sm:shrink-0">
                <select
                  :id="defaultWorkspaceId"
                  v-model="selectedDefaultObjid"
                  :aria-describedby="defaultWorkspaceDescriptionId"
                  data-testid="default-workspace-select"
                  class="block min-w-0 flex-1 rounded-md border-gray-300 shadow-sm
                    focus:border-brand-500 focus:ring-brand-500 sm:w-56 sm:flex-none sm:text-sm
                    dark:border-gray-600 dark:bg-gray-700 dark:text-white">
                  <option
                    v-if="!currentDefaultObjid"
                    value=""
                    disabled>
                    {{ t('web.settings.default_workspace.not_set') }}
                  </option>
                  <option
                    v-for="org in organizations"
                    :key="org.objid"
                    :value="org.objid">
                    {{ workspaceLabel(org) }}
                  </option>
                </select>
                <button
                  type="button"
                  :aria-disabled="!canSaveDefault"
                  :aria-busy="isSavingDefault"
                  :aria-describedby="defaultWorkspaceLabelId"
                  data-testid="default-workspace-save"
                  class="inline-flex items-center rounded-md px-3 py-2 text-sm font-medium
                    text-gray-700 ring-1 ring-gray-300 ring-inset hover:bg-gray-50
                    focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2
                    focus-visible:outline-brand-600 aria-disabled:cursor-not-allowed
                    aria-disabled:opacity-50 dark:text-gray-300 dark:ring-gray-600
                    dark:hover:bg-gray-700"
                  @click="handleSaveDefaultWorkspace">
                  {{ t('web.COMMON.word_save') }}
                </button>
              </div>
            </div>
          </div>
        </div>
      </section>

    </div>
  </SettingsLayout>
</template>
