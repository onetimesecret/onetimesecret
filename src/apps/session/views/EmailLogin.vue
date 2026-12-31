<!-- src/apps/session/views/EmailLogin.vue -->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
import { useMagicLink } from '@/shared/composables/useMagicLink';
import { nextTick, onMounted, ref } from 'vue';
import { useRoute } from 'vue-router';

const { t } = useI18n();
const route = useRoute();
const { verifyMagicLink, isLoading, error, confirmEmail } = useMagicLink();

const hasError = ref(false);
const confirmHeadingRef = ref<HTMLElement | null>(null);

async function signIn(confirmed = false) {
  const key = route.query.key as string;

  if (!key) {
    hasError.value = true;
    return;
  }

  hasError.value = false;
  const success = await verifyMagicLink(key, confirmed);
  if (success) return;

  if (confirmEmail.value) {
    // The confirm step replaces the spinner in place: move focus to its
    // heading so that it is announced.
    await nextTick();
    confirmHeadingRef.value?.focus();
    return;
  }
  hasError.value = true;
}

onMounted(() => signIn());
</script>

<template>
  <div class="flex min-h-screen items-center justify-center bg-gray-50 px-4 py-12 dark:bg-gray-900 sm:px-6 lg:px-8">
    <div class="w-full max-w-md space-y-8">
      <!-- Loading state -->
      <div
        v-if="isLoading"
        class="text-center">
        <svg
          class="mx-auto size-16 animate-spin motion-reduce:animate-none text-brand-600 dark:text-brand-400"
          xmlns="http://www.w3.org/2000/svg"
          fill="none"
          viewBox="0 0 24 24"
          aria-hidden="true">
          <circle
            class="opacity-25"
            cx="12"
            cy="12"
            r="10"
            stroke="currentColor"
            stroke-width="4" />
          <path
            class="opacity-75"
            fill="currentColor"
            d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4zm2 5.291A7.962 7.962 0 014 12H0c0 3.042 1.135 5.824 3 7.938l3-2.647z" />
        </svg>
        <h2 class="mt-6 text-xl font-medium text-gray-900 dark:text-white">
          {{ t('web.auth.magicLink.signingYouIn') }}
        </h2>
        <p class="mt-2 text-sm text-gray-600 dark:text-gray-400">
          {{ t('web.auth.magicLink.pleaseWait') }}
        </p>
        <div class="mt-6">
          <router-link
            to="/"
            class="text-sm text-gray-500 transition-colors duration-200 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-300"
            :aria-label="t('web.layout.return_to_home_page')">
            {{ t('web.layout.return_home') }}
          </router-link>
        </div>
      </div>

      <!-- Confirm state: the link was not requested in this browser -->
      <div
        v-else-if="confirmEmail"
        class="space-y-6 text-center"
        data-testid="email-login-confirm">
        <h2
          ref="confirmHeadingRef"
          tabindex="-1"
          aria-describedby="email-login-confirm-prompt"
          class="text-xl font-medium text-gray-900 focus:outline-none focus-visible:ring-2 focus-visible:ring-brand-500 dark:text-white">
          {{ t('web.auth.magicLink.confirmTitle') }}
        </h2>
        <p
          id="email-login-confirm-prompt"
          class="break-words text-sm text-gray-600 dark:text-gray-400"
          data-testid="email-login-confirm-prompt">
          {{ t('web.auth.magicLink.confirmPrompt', { email: confirmEmail }) }}
        </p>
        <button
          type="button"
          aria-describedby="email-login-confirm-prompt"
          class="w-full cursor-pointer rounded-md bg-brand-600 px-4 py-3 text-lg font-medium text-white hover:bg-brand-700 focus:outline-none focus:ring-2 focus:ring-brand-500 focus:ring-offset-2"
          data-testid="email-login-confirm-submit"
          @click="signIn(true)">
          {{ t('web.auth.magicLink.confirmSubmit') }}
        </button>
        <router-link
          to="/signin"
          class="block text-sm text-gray-500 transition-colors duration-200 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-300">
          {{ t('web.auth.magicLink.back_to_signin') }}
        </router-link>
      </div>

      <!-- Error state -->
      <div
        v-else-if="hasError"
        class="rounded-md bg-red-50 p-6 dark:bg-red-900/20">
        <div class="flex">
          <svg
            class="size-6 text-red-400"
            fill="none"
            stroke="currentColor"
            viewBox="0 0 24 24"
            aria-hidden="true">
            <path
              stroke-linecap="round"
              stroke-linejoin="round"
              stroke-width="2"
              d="M12 9v2m0 4h.01m-6.938 4h13.856c1.54 0 2.502-1.667 1.732-3L13.732 4c-.77-1.333-2.694-1.333-3.464 0L3.34 16c-.77 1.333.192 3 1.732 3z" />
          </svg>
          <div class="ml-3">
            <h3 class="text-sm font-medium text-red-800 dark:text-red-200">
              {{ t('web.auth.magicLink.error') }}
            </h3>
            <div class="mt-2 text-sm text-red-700 dark:text-red-300">
              <p>{{ error || t('web.auth.magicLink.invalidLink') }}</p>
            </div>
            <div class="mt-4 space-y-2">
              <div>
                <router-link
                  to="/signin"
                  class="text-sm font-medium text-red-700 hover:text-red-600 dark:text-red-300 dark:hover:text-red-200">
                  {{ t('web.auth.magicLink.back_to_signin') }}
                </router-link>
              </div>
              <div>
                <router-link
                  to="/"
                  class="text-sm text-gray-500 transition-colors duration-200 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-300"
                  :aria-label="t('web.layout.return_to_home_page')">
                  {{ t('web.layout.return_home') }}
                </router-link>
              </div>
            </div>
          </div>
        </div>
      </div>
    </div>
  </div>
</template>
