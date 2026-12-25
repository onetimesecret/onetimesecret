<!-- src/apps/session/views/VerifyAccount.vue -->

<script setup lang="ts">
  import ResendVerificationForm from '@/apps/session/components/ResendVerificationForm.vue';
  import { INVALID_VERIFY_ACCOUNT_KEY_REASON } from '@/schemas/api/auth/responses/auth';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import { useAuth } from '@/shared/composables/useAuth';
  import { useAuthStore } from '@/shared/stores/authStore';
  import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
  import { isValidInternalPath } from '@/utils/redirect';
  import { stripQueryParam } from '@/utils/url';
  import { computed, onMounted, ref } from 'vue';
  import { useI18n } from 'vue-i18n';
  import { useRoute, useRouter } from 'vue-router';

  const route = useRoute();
  const router = useRouter();
  const { t } = useI18n();
  const { verifyAccount, verifyAccountWithPasskey, isLoading, error, errorReason, fieldError } =
    useAuth();
  const authStore = useAuthStore();
  const bootstrapStore = useBootstrapStore();
  const { authentication } = bootstrapStore;
  const signupEnabled = computed(() => authentication?.enabled && authentication?.signup);
  const signinEnabled = computed(() => authentication?.enabled && authentication?.signin);

  const verificationKey = ref<string>('');
  const verificationComplete = ref(false);
  const verificationSuccess = ref(false);
  const password = ref('');
  const showPassword = ref(false);
  const setPasswordOnVerify = computed(() => authentication?.set_password_on_verify === true);
  const verifyWithPasskey = computed(() => authentication?.verify_with_passkey === true);
  // The server sends one message for every failure of the verification
  // request, and names the reason only when the key matches no account
  // awaiting verification: an unknown key, a link that was already used, an
  // account that is gone. No retry on this page can succeed then, so the form
  // gives way to the recovery actions.
  const invalidKey = computed(() => errorReason.value === INVALID_VERIFY_ACCOUNT_KEY_REASON);

  /**
   * The return destination the user is mid-journey to, if this URL still
   * carries one. Rodauth's verification link only guarantees `key`, so on the
   * happy path the authoritative source is the redirect the BACKEND validated
   * and stored at signup, replayed in the verify-account response and applied
   * by useAuth.verifyAccount (which reads this same route as its fallback).
   *
   * This copy exists for the FAILURE screens: an expired or already-used key
   * never reaches that response, and the escape links below are the only way
   * out — sending the user to a bare /signin there would drop the destination
   * on the floor after they successfully recover. Re-validated locally because
   * a query param is user-controlled.
   */
  const redirectPath = computed(() => {
    const redirect = route.query.redirect;
    if (typeof redirect !== 'string') return null;
    return isValidInternalPath(redirect) ? redirect : null;
  });

  /** Appends the validated redirect to an escape link when one is in flight. */
  function linkWith(path: string): string | { path: string; query: { redirect: string } } {
    return redirectPath.value ? { path, query: { redirect: redirectPath.value } } : path;
  }

  const signinLink = computed(() => linkWith('/signin'));
  const signupLink = computed(() => linkWith('/signup'));

  // Computed property to determine if key is missing
  const isMissingKey = computed(() => !verificationKey.value && !isLoading.value);

  // The password rule the server says the chosen password failed. It arrives
  // as a field error beside the generic message, and it is the message the
  // user needs: shown next to the field, in place of the generic one.
  const passwordError = computed(() =>
    fieldError.value?.[0] === 'password' ? fieldError.value[1] : null
  );

  // Computed property for user-friendly error messages
  const errorMessage = computed(() => {
    if (!error.value) return null;

    // The link is the problem: say so, and point at a new one.
    if (invalidKey.value) return t('web.auth.verify.error');

    // Rodauth's one message for every other failure of this request.
    if (error.value.toLowerCase().includes('unable to verify account')) {
      return t('web.auth.verify.unable_to_verify');
    }

    return error.value;
  });

  // In flight from the first line of submitVerification to its last. isLoading
  // is not enough: useAuth sets it only once the token refresh below has
  // returned, and until then a second click or Enter would start a second
  // request (in passkey mode, a second browser prompt).
  const isSubmitting = ref(false);

  async function submitVerification() {
    if (isSubmitting.value) return;
    if (!verificationKey.value || (setPasswordOnVerify.value && !password.value)) return;
    isSubmitting.value = true;
    try {
      await authStore.refresh({ kind: 'ordinary', reason: 'csrf' });
      if (verifyWithPasskey.value) {
        verificationSuccess.value = await verifyAccountWithPasskey(verificationKey.value);
      } else if (setPasswordOnVerify.value) {
        verificationSuccess.value = await verifyAccount(verificationKey.value, password.value);
      } else {
        verificationSuccess.value = await verifyAccount(verificationKey.value);
      }
    } catch {
      verificationSuccess.value = false;
    } finally {
      verificationComplete.value = true;
      isSubmitting.value = false;
    }
  }

  onMounted(async () => {
    // Extract key from query params (Rodauth sends ?key=...)
    verificationKey.value = route.query.key as string;

    // Until it is used, the key is what sets this account's password or
    // passkey. It is kept in memory from here on and taken out of the address
    // bar, where it would otherwise sit for as long as the page is open, and
    // out of the browser history, where the next page would otherwise record
    // it as the path to go back to. Reloading the page then needs the emailed
    // link again.
    stripQueryParam('key', router.options.history);

    // Password and passkey ceremonies need explicit user interaction.
    if (verificationKey.value && !setPasswordOnVerify.value && !verifyWithPasskey.value) {
      await submitVerification();
    }
  });
</script>

<template>
  <div class="flex min-h-full items-center justify-center px-4 py-12 sm:px-6 lg:px-8">
    <div class="w-full max-w-md space-y-8">
      <div>
        <h2
          class="mt-6 text-center text-3xl font-bold tracking-tight text-gray-900 dark:text-white">
          {{ t('web.auth.verify.title') }}
        </h2>
      </div>

      <!-- Loading state -->
      <div
        v-if="isLoading"
        class="rounded-md bg-blue-50 p-4 dark:bg-blue-900/20">
        <div class="flex">
          <div class="shrink-0">
            <svg
              class="size-5 animate-spin text-blue-400 motion-reduce:animate-none"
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
          </div>
          <div class="ml-3">
            <p class="text-sm text-blue-800 dark:text-blue-200">
              {{ t('web.COMMON.processing') }}
            </p>
          </div>
        </div>
      </div>

      <!-- Success state -->
      <div
        v-else-if="verificationComplete && verificationSuccess"
        class="rounded-md bg-green-50 p-4 dark:bg-green-900/20">
        <div class="flex">
          <div class="shrink-0">
            <svg
              class="size-5 text-green-400"
              xmlns="http://www.w3.org/2000/svg"
              viewBox="0 0 20 20"
              fill="currentColor"
              aria-hidden="true">
              <path
                fill-rule="evenodd"
                d="M10 18a8 8 0 100-16 8 8 0 000 16zm3.857-9.809a.75.75 0 00-1.214-.882l-3.483 4.79-1.88-1.88a.75.75 0 10-1.06 1.061l2.5 2.5a.75.75 0 001.137-.089l4-5.5z"
                clip-rule="evenodd" />
            </svg>
          </div>
          <div class="ml-3">
            <p class="text-sm text-green-800 dark:text-green-200">
              {{ t('web.auth.verify.success') }}
            </p>
            <p class="mt-2 text-sm text-green-700 dark:text-green-300">
              {{ t('web.COMMON.redirecting') }}
            </p>
          </div>
        </div>
      </div>

      <form
        v-else-if="setPasswordOnVerify && verificationKey && !invalidKey"
        class="space-y-4"
        data-testid="verify-password-form"
        @submit.prevent="submitVerification">
        <p
          v-if="errorMessage && !passwordError"
          role="alert"
          class="text-sm text-red-700 dark:text-red-300">
          {{ errorMessage }}
        </p>
        <p class="text-sm text-gray-600 dark:text-gray-300">
          {{ t('web.auth.verify.choose_password') }}
        </p>
        <label
          for="verify-password"
          class="block text-sm font-medium text-gray-700 dark:text-gray-300">
          {{ t('web.COMMON.field_password') }}
        </label>
        <div class="relative">
          <input
            id="verify-password"
            v-model="password"
            name="password"
            :type="showPassword ? 'text' : 'password'"
            autocomplete="new-password"
            required
            minlength="8"
            :disabled="isSubmitting || isLoading"
            :aria-invalid="passwordError ? 'true' : undefined"
            :aria-describedby="
              passwordError
                ? 'verify-password-error verify-password-requirements'
                : 'verify-password-requirements'
            "
            data-testid="verify-password-input"
            class="block w-full rounded-md border border-gray-300 px-3 py-2 pr-10 dark:border-gray-600 dark:bg-gray-700 dark:text-white" />
          <button
            type="button"
            :disabled="isSubmitting || isLoading"
            :aria-label="
              showPassword ? t('web.COMMON.hide_password') : t('web.COMMON.show_password')
            "
            data-testid="verify-toggle-password"
            class="absolute inset-y-0 right-0 z-10 flex items-center pr-3 disabled:opacity-50"
            @click="showPassword = !showPassword">
            <OIcon
              collection="heroicons"
              :name="showPassword ? 'outline-eye-off' : 'solid-eye'"
              size="5"
              class="text-gray-400"
              aria-hidden="true" />
          </button>
        </div>
        <p
          v-if="passwordError"
          id="verify-password-error"
          role="alert"
          data-testid="verify-password-error"
          class="text-sm text-red-700 dark:text-red-300">
          {{ passwordError }}
        </p>
        <p
          id="verify-password-requirements"
          class="text-sm text-gray-600 dark:text-gray-300">
          {{ t('web.COMMON.password_requirements') }}
        </p>
        <button
          type="submit"
          :disabled="isSubmitting || isLoading"
          data-testid="verify-password-submit"
          class="w-full rounded-md bg-brand-600 px-4 py-2 text-white disabled:opacity-50">
          {{ t('web.auth.verify.title') }}
        </button>
      </form>

      <form
        v-else-if="verifyWithPasskey && verificationKey && !invalidKey"
        class="space-y-4"
        data-testid="verify-passkey-form"
        @submit.prevent="submitVerification">
        <p
          v-if="errorMessage"
          role="alert"
          class="text-sm text-red-700 dark:text-red-300">
          {{ errorMessage }}
        </p>
        <p class="text-sm text-gray-600 dark:text-gray-300">
          {{ t('web.auth.webauthn.description') }}
        </p>
        <button
          type="submit"
          :disabled="isSubmitting || isLoading"
          data-testid="verify-passkey-submit"
          class="w-full rounded-md bg-brand-600 px-4 py-2 text-white disabled:opacity-50">
          {{ t('web.auth.passkeys.register_passkey') }}
        </button>
      </form>

      <!-- Error state -->
      <div
        v-else-if="verificationComplete && !verificationSuccess"
        class="space-y-6">
        <!-- Error message -->
        <div
          class="rounded-md bg-red-50 p-4 dark:bg-red-900/20"
          role="alert">
          <div class="flex">
            <div class="shrink-0">
              <svg
                class="size-5 text-red-400"
                xmlns="http://www.w3.org/2000/svg"
                viewBox="0 0 20 20"
                fill="currentColor"
                aria-hidden="true">
                <path
                  fill-rule="evenodd"
                  d="M10 18a8 8 0 100-16 8 8 0 000 16zM8.28 7.22a.75.75 0 00-1.06 1.06L8.94 10l-1.72 1.72a.75.75 0 101.06 1.06L10 11.06l1.72 1.72a.75.75 0 101.06-1.06L11.06 10l1.72-1.72a.75.75 0 00-1.06-1.06L10 8.94 8.28 7.22z"
                  clip-rule="evenodd" />
              </svg>
            </div>
            <div class="ml-3 flex-1">
              <h3 class="text-sm font-medium text-red-800 dark:text-red-200">
                {{ t('web.auth.verify.error_title') }}
              </h3>
              <div class="mt-2 text-sm text-red-700 dark:text-red-300">
                <p>{{ errorMessage || t('web.auth.verify.error') }}</p>
              </div>
            </div>
          </div>
        </div>

        <!-- Helpful information -->
        <div class="rounded-md bg-blue-50 p-4 dark:bg-blue-900/20">
          <div class="flex">
            <div class="shrink-0">
              <svg
                class="size-5 text-blue-400"
                xmlns="http://www.w3.org/2000/svg"
                viewBox="0 0 20 20"
                fill="currentColor"
                aria-hidden="true">
                <path
                  fill-rule="evenodd"
                  d="M18 10a8 8 0 11-16 0 8 8 0 0116 0zm-7-4a1 1 0 11-2 0 1 1 0 012 0zM9 9a.75.75 0 000 1.5h.253a.25.25 0 01.244.304l-.459 2.066A1.75 1.75 0 0010.747 15H11a.75.75 0 000-1.5h-.253a.25.25 0 01-.244-.304l.459-2.066A1.75 1.75 0 009.253 9H9z"
                  clip-rule="evenodd" />
              </svg>
            </div>
            <div class="ml-3 flex-1">
              <h3 class="text-sm font-medium text-blue-800 dark:text-blue-200">
                {{ t('web.auth.verify.what_to_do') }}
              </h3>
              <div class="mt-2 text-sm text-blue-700 dark:text-blue-300">
                <ul class="list-disc space-y-1 pl-5">
                  <li>{{ t('web.auth.verify.check_email_help') }}</li>
                  <li>{{ t('web.auth.verify.check_spam') }}</li>
                  <li>{{ t('web.auth.verify.contact_support') }}</li>
                </ul>
              </div>
            </div>
          </div>
        </div>

        <!-- Resend verification email (self-service recovery) -->
        <ResendVerificationForm />

        <!-- Action buttons -->
        <div class="space-y-4">
          <div class="flex flex-col gap-3 sm:flex-row sm:justify-center">
            <router-link
              v-if="signinEnabled"
              :to="signinLink"
              data-testid="verify-signin-link"
              class="inline-flex justify-center rounded-md bg-brand-600 px-4 py-2 font-brand text-lg text-white shadow-sm hover:bg-brand-500 focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-brand-600 dark:bg-brand-500 dark:hover:bg-brand-400">
              {{ t('web.login.button_sign_in') }}
            </router-link>
            <router-link
              v-if="signupEnabled"
              :to="signupLink"
              data-testid="verify-signup-link"
              class="inline-flex justify-center rounded-md bg-white px-4 py-2 font-brand text-lg text-gray-900 shadow-sm ring-1 ring-gray-300 ring-inset hover:bg-gray-50 dark:bg-gray-800 dark:text-white dark:ring-gray-700 dark:hover:bg-gray-700">
              {{ t('web.auth.verify.create_new_account') }}
            </router-link>
          </div>
          <div class="text-center">
            <router-link
              to="/"
              class="text-sm text-gray-500 transition-colors duration-200 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-300"
              :aria-label="t('web.layout.return_to_home_page')">
              {{ t('web.layout.return_home') }}
            </router-link>
          </div>
        </div>
      </div>

      <!-- No key provided -->
      <div
        v-else-if="isMissingKey"
        class="space-y-6">
        <div class="rounded-md bg-yellow-50 p-4 dark:bg-yellow-900/20">
          <div class="flex">
            <div class="shrink-0">
              <svg
                class="size-5 text-yellow-400"
                xmlns="http://www.w3.org/2000/svg"
                viewBox="0 0 20 20"
                fill="currentColor"
                aria-hidden="true">
                <path
                  fill-rule="evenodd"
                  d="M8.485 2.495c.673-1.167 2.357-1.167 3.03 0l6.28 10.875c.673 1.167-.17 2.625-1.516 2.625H3.72c-1.347 0-2.189-1.458-1.515-2.625L8.485 2.495zM10 5a.75.75 0 01.75.75v3.5a.75.75 0 01-1.5 0v-3.5A.75.75 0 0110 5zm0 9a1 1 0 100-2 1 1 0 000 2z"
                  clip-rule="evenodd" />
              </svg>
            </div>
            <div class="ml-3 flex-1">
              <h3 class="text-sm font-medium text-yellow-800 dark:text-yellow-200">
                {{ t('web.auth.verify.missing_key_title') }}
              </h3>
              <div class="mt-2 text-sm text-yellow-700 dark:text-yellow-300">
                <p>{{ t('web.auth.verify.missing_key_message') }}</p>
              </div>
            </div>
          </div>
        </div>

        <!-- Resend verification email — users who never clicked their link land here. -->
        <ResendVerificationForm />

        <div class="space-y-2 text-center">
          <div v-if="signinEnabled">
            <router-link
              :to="signinLink"
              data-testid="verify-missing-key-signin-link"
              class="font-brand font-medium text-brand-600 hover:text-brand-500 dark:text-brand-400 dark:hover:text-brand-300">
              {{ t('web.login.button_sign_in') }}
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
</template>
