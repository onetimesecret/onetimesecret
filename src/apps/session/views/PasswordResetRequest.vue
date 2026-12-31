<!-- src/apps/session/views/PasswordResetRequest.vue -->

<script setup lang="ts">
import RecoveryRegionHelp from '@/shared/components/ui/RecoveryRegionHelp.vue';
import AuthView from '@/apps/session/components/AuthView.vue';
import { useAuth } from '@/shared/composables/useAuth';
import { nextTick, ref } from 'vue';
import { useI18n } from 'vue-i18n';

export interface Props {
  enabled?: boolean;
}

withDefaults(defineProps<Props>(), {
  enabled: true,
})

const { t } = useI18n();

const { requestPasswordReset, isLoading, error, clearErrors } = useAuth();

const email = ref('');
const emailInput = ref<HTMLInputElement | null>(null);
const confirmation = ref<HTMLElement | null>(null);
const requested = ref(false);

const tryDifferentEmail = async () => {
  requested.value = false;
  await nextTick();
  emailInput.value?.focus();
};

const handleSubmit = async () => {
  const submittedFrom = document.activeElement;
  clearErrors();
  requested.value = false;

  const success = await requestPasswordReset(email.value);
  if (success) {
    requested.value = true;
    email.value = '';
    await nextTick();
    if (document.activeElement === document.body || document.activeElement === submittedFrom) {
      confirmation.value?.focus();
    }
  } else {
    await nextTick(); // Wait for the email field to be enabled again.
    // A fast response can leave focus on the submit button in WebKit.
    const active = document.activeElement;
    if (active === document.body || active === submittedFrom) {
      emailInput.value?.focus();
    }
  }
};
</script>

<template>
  <AuthView
    :heading="t('web.auth.password_reset_request.title')"
    heading-id="password-reset-request-heading"
    :with-subheading="false"
    :omit-icon="true">
    <template #form>
      <div v-if="requested" class="space-y-5 text-sm text-gray-700 dark:text-gray-300">
        <div
          ref="confirmation"
          tabindex="-1"
          class="space-y-1 focus:outline-none"
          data-testid="password-reset-success">
          <h2 class="text-lg font-semibold text-gray-900 dark:text-white">
            {{ t('web.auth.magicLink.checkEmail') }}
          </h2>
          <p>{{ t('web.help.reset_confirmation') }}</p>
        </div>
        <RecoveryRegionHelp destination="/forgot" />
        <button
          type="button"
          class="font-medium text-brand-700 underline underline-offset-2 dark:text-brand-300"
          data-testid="try-different-email"
          @click="tryDifferentEmail">
          {{ t('web.auth.magicLink.tryDifferentEmail') }}
        </button>
      </div>
      <template v-else>
        <p class="mb-6 text-gray-700 dark:text-gray-300">
          {{ t('web.auth.password_reset_request.description') }}
        </p>
        <!-- Error message -->
        <div
          v-if="error"
          id="password-reset-error"
          class="mb-4 rounded-md bg-red-50 p-4 dark:bg-red-900/20"
          role="alert"
          data-testid="password-reset-error">
          <p class="text-sm text-red-800 dark:text-red-200">
            {{ error }}
          </p>
        </div>

        <form
          @submit.prevent="handleSubmit"
          id="resetRequestForm"
          class="space-y-4">
          <div>
            <label
              class="mb-2 block text-sm font-bold text-gray-700 dark:text-gray-300"
              for="custidField">
              {{ t('web.COMMON.email_address') }}
            </label>
            <input
              ref="emailInput"
              type="email"
              name="email"
              id="custidField"
              :aria-describedby="error ? 'password-reset-error' : undefined"
              required
              :disabled="isLoading"
              class="focus:shadow-outline w-full appearance-none rounded border px-3 py-2 leading-tight text-gray-700 shadow focus:outline-none disabled:cursor-not-allowed disabled:opacity-50 dark:bg-gray-700 dark:text-gray-300"
              v-model="email"
              :placeholder="t('web.COMMON.email_placeholder')"
              data-testid="password-reset-email-input" />
          </div>
          <div class="flex items-center justify-between">
            <button
              type="submit"
              :disabled="isLoading"
              class="focus:shadow-outline rounded bg-brand-600 px-4 py-2 font-bold text-white transition duration-300 hover:bg-brand-700 focus:outline-none disabled:cursor-not-allowed disabled:opacity-50 dark:bg-brand-600 dark:hover:bg-brand-800"
              data-testid="password-reset-request-submit">
              <span v-if="isLoading">{{ t('web.COMMON.processing') || 'Processing...' }}</span>
              <span v-else>{{ t('web.auth.password_reset_request.button') }}</span>
            </button>
          </div>
        </form>
      </template>
    </template>
  </AuthView>
</template>
