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
import { useAuthStore } from '@/shared/stores/authStore';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { useSecretStore } from '@/shared/stores/secretStore';
import { openConfirmationPage } from '@/shared/utils/confirmationPage';
import { storeToRefs } from 'pinia';
import { nextTick, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRouter } from 'vue-router';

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
  /** Use public /api/v3/guest endpoints instead of authenticated /api/v3 */
  usePublicApi?: boolean;
  shareDomain?: () => string;
}

/**
 * Whether the creator stays on the page after a submission, for every form
 * that creates secrets through useSecretConcealer.
 *
 * Stay mode applies to secret links. A generated password always opens its
 * receipt page: the creator has not seen the value yet, and the receipt page
 * is where it is shown.
 */
export function staysOnPage(type: SubmitType, stayMode: boolean): boolean {
  return stayMode && type !== 'generate';
}

/**
 * Puts the focus back on the control that had it when a request left. Both
 * creation forms disable their controls while a request runs, and a browser
 * takes the focus away from a disabled control: the next Tab would start at
 * the top of the page. A creator who moved to another control stays there.
 */
async function refocus(control: Element | null) {
  await nextTick(); // The controls are enabled again.
  if (!(control instanceof HTMLElement) || !control.isConnected) return;

  const { activeElement, body } = control.ownerDocument;
  if (activeElement && activeElement !== body && activeElement !== control) return;
  control.focus({ preventScroll: true });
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

  const isSubmitting = ref(false);

  const { form, validation, operations } = useSecretForm(options?.shareDomain);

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

  const asyncHandlerOptions: AsyncHandlerOptions = {
    notify: (message, severity) => notifications.show(message, severity, 'top'),
    setLoading: (loading) => (isSubmitting.value = loading),
  };

  const { wrap } = useAsyncHandler(asyncHandlerOptions);

  /**
   * Creates API payload based on submission type.
   * Only includes passphrase field if user provided one - omitting the field
   * entirely signals "no passphrase protection" to the backend.
   *
   * display_type rides along on conceal only: it describes content the
   * creator wrote, and the generate endpoint ignores it anyway.
   */
  const createPayload = (
    type: SubmitType
  ): ConcealPayload | GeneratePayload => {
    const basePayload: Record<string, unknown> = {
      kind: type,
      secret: form.secret,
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

    return { ...basePayload, display_type: form.display_type } as ConcealPayload;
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
   */
  const afterCreate = async (identifier: string, type: SubmitType, attempt: number | null) => {
    const stayed = attempt !== null && attempt === navigationAttempt(router);
    if (stayed) {
      if (staysOnPage(type, options?.stayOnPage?.() ?? false)) return;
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
        throw createError('Please check the form for errors', 'human');
      }

      const payload = createPayload(type);
      const context: SecretSubmitContext = {
        type,
        hasPassphrase: Boolean(payload.passphrase),
      };
      const attempt = navigationAttempt(router);

      const response = await (type === 'conceal'
        ? secretStore.conceal(payload as ConcealPayload)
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
      if (receiptId) await afterCreate(receiptId, type, attempt);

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
  };
}
