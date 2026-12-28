// src/shared/composables/useSecretForm.ts

import {
  DEFAULT_SECRET_DISPLAY_TYPE,
  secretDisplayTypeSchema,
} from '@/schemas/contracts/secret';
import { transforms } from '@/schemas/transforms';
import { passphraseIssueMessage, reportedPassphraseIssue } from './usePassphraseRules';
import { useSharingControls } from './useSharingControls';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { storeToRefs } from 'pinia';
import punycode from 'punycode.js';
import { reactive, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { z } from 'zod';

export interface SecretFormState {
  form: SecretFormData;
  validation: {
    errors: Map<keyof SecretFormData, string>;
    validate: () => boolean;
    validateGenerate: () => boolean;
  };
  operations: {
    updateField: <K extends keyof SecretFormData>(field: K, value: SecretFormData[K]) => void;
    reset: () => void;
  };
}

const domainCharacters = /^[\p{L}\p{M}\p{N}.-]+$/u;

// Validate against the ASCII domain list without rewriting the delivery address.
// Returning the original on conversion failure leaves it for the email schema to reject.
function recipientForValidation(address?: string) {
  if (!address || !/[^\p{ASCII}]/u.test(address)) return address;

  const [local, domain, extra] = address.split('@');
  if (!local || !domain || extra !== undefined || !domainCharacters.test(domain)) {
    return address;
  }

  const normalized = domain.normalize('NFC').toLowerCase();
  if (
    normalized.length > 253 ||
    normalized.split('.').some(label => !label || label.startsWith('-') || label.endsWith('-'))
  ) {
    return address;
  }
  try {
    // As in AsciiHostname.comparison_key, reject a spelling if IDNA would
    // silently map its characters to a different name (e.g. fullwidth text).
    const ascii = new URL(`https://${normalized}`).hostname;
    if (ascii.length > 253 || ascii !== punycode.toASCII(normalized)) return address;
    return `${local}@${ascii}`;
  } catch {
    return address;
  }
}

// Zod requires an all-letter suffix. For an encoded top-level label, verify
// the actual hostname first, then use a conventional suffix for Zod's syntax
// check only. The policy check still sees the full, original comparison key.
function hasInternationalizedSuffix(address: string) {
  const domain = address.slice(address.lastIndexOf('@') + 1).toLowerCase();
  if (domain.length > 253 || !/\.xn--[a-z0-9-]+$/.test(domain)) return false;
  try {
    const decoded = punycode.toUnicode(domain);
    return (
      domainCharacters.test(decoded) &&
      new URL(`https://${decoded}`).hostname === domain &&
      z.regexes.email.test(`${address}.example`)
    );
  } catch {
    return false;
  }
}

/**
 * Form validation schema
 */
const formSchema = z.object({
  secret: z.string().min(1, 'Secret content is required'),
  ttl: z.number().min(60, 'Expiration time is required'),
  passphrase: z.string(),
  // Keep the native email field's label checks (length and edge hyphens)
  // on the ASCII spelling, alongside the form's existing email rules.
  recipient: transforms.fromString.optionalEmail
    .or(z.string().refine(hasInternationalizedSuffix))
    .refine(address => !address || z.regexes.html5Email.test(address)),
  share_domain: z.string(),
  team_id: z.string().optional(),
  display_type: secretDisplayTypeSchema,
});

/**
 * Form data structure with defaults
 */
const generateSchema = formSchema.omit({ secret: true });

export type SecretFormData = z.infer<typeof formSchema>;

// A workspace can temporarily limit a draft. Keep the displaced choices
// in this form only, separate from the values used for submission.
function useDraftOptions(
  form: SecretFormData,
  controls: ReturnType<typeof useSharingControls>,
  draftWorkspaceId?: () => string | undefined
) {
  const bootstrap = useBootstrapStore();
  const workspace = () => bootstrap.authenticated ? draftWorkspaceId?.() : undefined;
  const lifetimes = new Map<string, number>();
  const recipients = new Map<string, SecretFormData['recipient']>();

  function forgetOptions() {
    lifetimes.clear();
    recipients.clear();
  }

  // Snapshot before applying the destination limits. Do both synchronously
  // so even a submit in the same turn uses the selected workspace's policy.
  watch(
    [workspace, () => bootstrap.custid, controls.recipientEnabled, controls.ttlCeiling],
    ([current, account, enabled], [previous, lastAccount]) => {
      let { ttl, recipient } = form;
      if (!current || !previous || account !== lastAccount) {
        forgetOptions();
      } else if (current !== previous) {
        lifetimes.set(previous, ttl);
        recipients.set(previous, recipient);
        ttl = lifetimes.get(current) ?? ttl;
        recipient = recipients.get(current) ?? recipient;
        lifetimes.delete(current);
        recipients.delete(current);
      }
      form.ttl = controls.clampTtl(ttl);
      form.recipient = enabled ? recipient : '';
    },
    { flush: 'sync' }
  );

  return { lifetimes, recipients, forgetOptions };
}

/**
 * useSecretForm - secret form state and validation
 *
 * Central source of truth for form state. Manages form data validation,
 * updates, and schema enforcement. Provides type-safe interface for form
 * operations while maintaining a predictable state shape.
 *
 * Responsibilities:
 * - Form state management
 * - Schema validation
 * - Type safety
 * - Field updates
 * - Form reset
 */
/* eslint-disable max-lines-per-function */
export function useSecretForm(
  shareDomain?: () => string,
  draftWorkspaceId?: () => string | undefined
) {
  const { t } = useI18n();
  const bootstrapStore = useBootstrapStore();
  const { secret_options } = storeToRefs(bootstrapStore);

  const controls = useSharingControls(shareDomain);

  /**
   * Creates default form state
   */
  function getDefaultFormState(): SecretFormData {
    return {
      secret: '',
      ttl: controls.defaultTtl.value,
      passphrase: '',
      recipient: '',
      share_domain: '',
      display_type: DEFAULT_SECRET_DISPLAY_TYPE,
    };
  }

  const form = reactive<SecretFormData>(getDefaultFormState());
  const errors = reactive(new Map<keyof SecretFormData, string>());

  // Start live feedback only once a submit has flagged this field. Keep
  // checking through a clear and retype, even if the empty value was valid.
  let recheckPassphrase = false;

  const saved = useDraftOptions(form, controls, draftWorkspaceId);

  const operations = {
    updateField: <K extends keyof SecretFormData>(field: K, value: SecretFormData[K]) => {
      // Explicit changes supersede saved options, even while away.
      if (field === 'secret' && value !== form.secret) saved.forgetOptions();
      if (field === 'recipient') saved.recipients.clear();
      form[field] = value;
      if (field === 'ttl') {
        saved.lifetimes.clear();
        form.ttl = controls.clampTtl(form.ttl);
      }
      if (field === 'passphrase' && recheckPassphrase) validatePassphrase();
    },
    reset: () => {
      saved.forgetOptions();
      recheckPassphrase = false;
      errors.clear();
      Object.assign(form, getDefaultFormState(), { share_domain: form.share_domain });
    },
  };

  function validateRecipientPolicy(recipient?: string) {
    if (!recipient || errors.has('recipient')) return;
    const allowedDomains = controls.recipientDomains.value;
    const domain = recipient.slice(recipient.lastIndexOf('@') + 1).toLowerCase();
    if (!controls.recipientEnabled.value || (allowedDomains && !allowedDomains.includes(domain))) {
      errors.set('recipient', t('web.secrets.error_recipient_restricted'));
    }
  }

  // The rules and their messages are shared with the dashboard passphrase
  // chip and mobile sheet (usePassphraseRules).
  function validatePassphrase() {
    const issue = reportedPassphraseIssue(form.passphrase, {
      required: controls.passphraseRequired.value,
      config: secret_options.value?.passphrase,
    });
    if (issue) {
      recheckPassphrase = true;
      errors.set('passphrase', passphraseIssueMessage(issue, t));
    } else {
      errors.delete('passphrase');
    }
  }

  function validate(generate = false) {
    errors.clear();
    const recipient = recipientForValidation(form.recipient);
    const result = (generate ? generateSchema : formSchema).safeParse({ ...form, recipient });
    if (!result.success) {
      for (const issue of result.error.issues) {
        const field = issue.path[0] as keyof SecretFormData;
        errors.set(
          field,
          field === 'recipient' ? t('web.settings.profile.invalid_email') : issue.message
        );
      }
    }
    if (controls.ttlCeiling.value !== null && controls.ttlCeiling.value < 60) {
      errors.set('ttl', t('web.secrets.error_ttl_below_minimum'));
    }
    validateRecipientPolicy(recipient);
    if (!errors.has('passphrase')) validatePassphrase();

    return errors.size === 0;
  }

  return {
    form,
    validation: { errors, validate, validateGenerate: () => validate(true) },
    operations,
  };
}
