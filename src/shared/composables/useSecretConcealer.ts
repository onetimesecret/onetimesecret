// src/shared/composables/useSecretConcealer.ts

import {
  AsyncHandlerOptions,
  createError,
  useAsyncHandler,
} from '@/shared/composables/useAsyncHandler';
import { navigationAttempt } from '@/router/navigationAttempts';
import { type ConcealDataResponse } from '@/schemas/api/v3/responses';
import { ConcealPayload, GeneratePayload } from '@/schemas/api/v3/requests/content';
import { DEFAULT_SECRET_DISPLAY_TYPE, SecretDisplayType } from '@/schemas/contracts/secret';
import { loggingService } from '@/services/logging.service';
import { useUnsavedRouteGuard } from '@/shared/composables/useUnsavedRouteGuard';
import { useAuthStore } from '@/shared/stores/authStore';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { useSecretStore } from '@/shared/stores/secretStore';
import { openConfirmationPage } from '@/shared/utils/confirmationPage';
import { receiptPageEnabled } from '@/shared/utils/receiptPage';
import { refocus } from '@/shared/utils/refocus';
import { isAxiosError } from 'axios';
import { storeToRefs } from 'pinia';
import { getCurrentScope, hasInjectionContext, inject, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { matchedRouteKey, useRouter } from 'vue-router';

import { useGeneratedPassword } from './useGeneratedPassword';
import { useSecretForm } from './useSecretForm';

type SubmitType = 'conceal' | 'generate';

/** What one submission sent, recorded before the request left. */
export interface SecretSubmitContext {
  /** The kind of request that was sent. */
  type: SubmitType;
  /** Whether the request carried a passphrase. */
  hasPassphrase: boolean;
}

interface SecretConcealerOptions {
  /**
   * Runs after the secret is created. The form can change while the request
   * is in flight, so read what was sent from `context`, not from the form.
   */
  onSuccess?: (
    response: ConcealDataResponse,
    context: SecretSubmitContext
  ) => Promise<void> | void;
  /**
   * Whether the form is in Stay mode: the creator remains on the page after
   * a secret link is created. Asked once the secret exists and onSuccess has
   * run. Without it, or when it returns false, the receipt page opens.
   * See staysOnPage for the rule both creation forms share.
   */
  stayOnPage?: () => boolean;
  /** Show request failures beside the draft when the form has an error banner. */
  onRequestError?: (message: string) => void;
  /** Use public /api/v3/guest endpoints instead of authenticated /api/v3 */
  usePublicApi?: boolean;
  shareDomain?: () => string;
  /** The dashboard keeps one draft open across workspace switches. */
  draftWorkspaceId?: () => string | undefined;
}

/**
 * Whether the creator stays on the page after a submission, for every form
 * that creates secrets through useSecretConcealer.
 *
 * Stay mode applies to secret links. A generated password always opens its
 * receipt page: the creator has not seen the value yet, and the receipt page
 * is where it is shown.
 *
 * While the receipt page is turned off (ui.capabilities.receipt) every
 * creator stays, and the list beside the form has the new link. A generated
 * password is then shown below the form (generatedPassword).
 */
export function staysOnPage(type: SubmitType, stayMode: boolean): boolean {
  return !receiptPageEnabled() || (stayMode && type !== 'generate');
}

/**
 * useSecretConcealer
 *
 * Orchestrates secret creation workflow. Transforms form data into API
 * payloads, handles submission, and manages async state. Coordinates
 * between form state and API operations.
 *
 * Responsibilities:
 * - API payload creation
 * - Form submission
 * - Response handling
 * - Navigation after success
 * - Error management
 */

// eslint-disable-next-line max-lines-per-function -- temporary debug logging
export function useSecretConcealer(options?: SecretConcealerOptions) {
  const authStore = useAuthStore();
  const bootstrapStore = useBootstrapStore();
  const secretStore = useSecretStore();
  const notifications = useNotificationsStore();
  const router = useRouter();
  const { t } = useI18n();
  const { secret_options, features } = storeToRefs(bootstrapStore);

  // Determine API mode: explicit option takes precedence, otherwise based on auth state
  const usePublicApi = options?.usePublicApi ?? !authStore.isAuthenticated;
  secretStore.setApiMode(usePublicApi ? 'public' : 'authenticated');

  const scope = getCurrentScope();
  const isSubmitting = ref(false);

  const { form, validation, operations } = useSecretForm(
    options?.shareDomain,
    options?.draftWorkspaceId
  );
  const generatedPassword = useGeneratedPassword();

  // Only a form under RouterView can guard in-app navigation. Both forms
  // clear the draft on success before navigating to the receipt.
  if (hasInjectionContext() && inject(matchedRouteKey, null)?.value) {
    useUnsavedRouteGuard(
      () => form.secret.trim().length > 0,
      'web.domains.unsaved_changes_confirmation'
    );
  }

  // A bootstrap refresh can turn Markdown off while a form holds it. The
  // control goes away with the flag, so put the field back to text here;
  // otherwise every conceal would get the API's 422 with no way to clear it.
  watch(
    () => features.value?.markdown === true,
    (enabled) => {
      if (!enabled && form.display_type === SecretDisplayType.MARKDOWN) {
        operations.updateField('display_type', DEFAULT_SECRET_DISPLAY_TYPE);
      }
    }
  );

  // A failed transport can hide a committed creation. Keep the warning
  // with this form until a creation succeeds or the sender clears the draft.
  let unconfirmed = false;
  watch(() => form.secret, value => {
    if (!value) unconfirmed = false;
  }, { flush: 'sync' });

  async function conceal(payload: ConcealPayload) {
    try {
      const response = await secretStore.conceal(payload);
      if (response?.record?.receipt?.identifier) unconfirmed = false;
      return response;
    } catch (error) {
      if (isAxiosError(error) && (!error.response || error.response.status >= 500)) {
        unconfirmed = true;
        throw createError(t('web.receipt.create_unconfirmed'), 'human');
      }
      throw error;
    }
  }

  let dismissSubmitError: (() => void) | undefined;
  const asyncHandlerOptions: AsyncHandlerOptions = {
    notify: (message, severity) => {
      if (scope?.active === false) {
        notifications.enqueue(t('web.receipt.earlier_unconfirmed'), severity, 'top');
      } else if (options?.onRequestError && !validation.errors.size) {
        options.onRequestError(message);
      } else {
        dismissSubmitError = notifications.show(message, severity, 'top');
      }
    },
    setLoading: (loading) => (isSubmitting.value = loading),
  };

  const { wrap } = useAsyncHandler(asyncHandlerOptions);

  /**
   * Creates API payload based on submission type.
   * Only includes passphrase field if user provided one - omitting the field
   * entirely signals "no passphrase protection" to the backend.
   *
   * Only conceal uses the editor content and its display type. Generate
   * can run with whitespace in the hidden editor.
   */
  const createPayload = (
    type: SubmitType
  ): ConcealPayload | GeneratePayload => {
    const basePayload: Record<string, unknown> = {
      kind: type,
      ttl: form.ttl,
      recipient: form.recipient,
      share_domain: form.share_domain,
    };

    // Only include passphrase if user provided one
    if (form.passphrase) {
      basePayload.passphrase = form.passphrase;
    }

    // Add password generation options for generate type
    if (type === 'generate') {
      const passwordConfig = secret_options.value?.password_generation;

      return {
        ...basePayload,
        length: passwordConfig?.default_length,
        character_sets: passwordConfig?.character_sets,
      } as GeneratePayload;
    }

    return {
      ...basePayload,
      secret: form.secret,
      display_type: form.display_type,
    } as ConcealPayload;
  };

  /**
   * The secret exists by now, so a password that could not be shown is
   * reported here and does not make the submission a failed one: the creator
   * would generate another.
   */
  const showGeneratedPassword = async (identifier: string) => {
    if (await generatedPassword.load(identifier)) return;
    notifications.show(t('web.secrets.generated_password_not_shown'), 'warning', 'top');
  };

  /**
   * Runs once a submission has created a secret: opens its receipt page, or
   * leaves the creator on the page in Stay mode. `attempt` is
   * navigationAttempt(router) from before the request left.
   *
   * The response can arrive after the creator went to another page, or while
   * they are on their way to one. A redirect then would pull them back, so
   * they stay where they are and are told that the secret exists. Stay mode
   * tells them too: the list that shows the new secret is on the page they
   * left. They are told the same when the receipt page does not open.
   *
   * Only a creator who stayed gets a generated password read for them. The
   * server gives it out once, and nobody would see it on another page. One
   * with a passphrase is not read: its receipt does not show it either.
   */
  const afterCreate = async (
    identifier: string,
    { type, hasPassphrase }: SecretSubmitContext,
    attempt: number | null
  ) => {
    // Whatever comes next, the password on screen would pass for the new one.
    if (type === 'generate') generatedPassword.dismiss();

    // Back can mount another form at the same URL. Its draft and notices
    // belong to a different request. The earlier receipt is already saved.
    if (scope?.active === false) {
      notifications.enqueue(t('web.receipt.earlier_created'), 'success', 'top');
      return;
    }

    const stayed = attempt !== null && attempt === navigationAttempt(router);
    if (stayed) {
      if (staysOnPage(type, options?.stayOnPage?.() ?? false)) {
        // Stays for a generated password only while the receipt page is off.
        if (type === 'generate' && !hasPassphrase) await showGeneratedPassword(identifier);
        return;
      }
      if (await openConfirmationPage(router, `/receipt/${identifier}`)) return;
    }
    notifications.show(t('web.receipt.created_success'), 'success', 'top');
  };

  /**
   * Handles form submission for both conceal and generate operations
   */
  const submit = async (type: SubmitType = 'conceal') => {
    if (isSubmitting.value) return;

    const focused = document.activeElement;

    // eslint-disable-next-line complexity -- temporary debug logging
    const result = await wrap(async () => {
      const timestamp = Date.now();
      loggingService.debug('[DEBUG:useSecretConcealer] Submit started', {
        timestamp,
        type,
      });

      // The server supplies the secret in generate mode. Both modes validate
      // the sender's privacy and delivery settings.
      const isValid =
        type === 'conceal' ? validation.validate() : validation.validateGenerate();
      if (!isValid) {
        throw createError(t('incoming.validation_form_errors'), 'human');
      }

      if (type === 'conceal' && unconfirmed && !window.confirm(t('web.receipt.confirm_new_link'))) {
        return;
      }

      const payload = createPayload(type);
      const context: SecretSubmitContext = {
        type,
        hasPassphrase: Boolean(payload.passphrase),
      };
      const attempt = navigationAttempt(router);

      const response = await (type === 'conceal'
        ? conceal(payload as ConcealPayload)
        : secretStore.generate(payload as GeneratePayload));

      loggingService.debug('[DEBUG:useSecretConcealer] API response received', {
        timestamp,
        receiptId: response?.record?.receipt?.identifier,
        receiptShortid: response?.record?.receipt?.shortid,
      });

      if (response && typeof response === 'object' && options?.onSuccess) {
        loggingService.debug('[DEBUG:useSecretConcealer] Calling onSuccess callback', {
          timestamp,
        });
        await options.onSuccess(response, context);
        loggingService.debug('[DEBUG:useSecretConcealer] onSuccess callback completed', {
          timestamp,
        });
      }

      const receiptId = response?.record?.receipt?.identifier;
      if (receiptId) {
        await afterCreate(receiptId, context, attempt);
        // Let any confirmation or warning replace the error first. Dismissing
        // it sooner could advance the queue just as that message arrives.
        dismissSubmitError?.();
        dismissSubmitError = undefined;
      }

      return response;
    });

    // wrap has reported the failure and answers it with undefined.
    if (result === undefined) await refocus(focused);
    return result;
  };

  return {
    form,
    validation,
    operations,
    isSubmitting,
    submit,
    /** A generated password to show below the form, or null (GeneratedPasswordPanel). */
    generatedPassword: generatedPassword.password,
    dismissGeneratedPassword: generatedPassword.dismiss,
  };
}
