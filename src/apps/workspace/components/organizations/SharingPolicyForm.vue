<script setup lang="ts">
  import type { SharingPolicy } from '@/schemas/contracts/sharing-policy';
  import { classifyError } from '@/schemas/errors';
  import BasicFormAlerts from '@/shared/components/forms/BasicFormAlerts.vue';
  import SettingsCard from '@/shared/components/ui/SettingsCard.vue';
  import { useInheritedPassphraseRequirement } from '@/shared/composables/useInheritedPassphraseRequirement';
  import { useUnsavedInputGuard } from '@/shared/composables/useUnsavedInputGuard';
  import { useOrganizationStore } from '@/shared/stores/organizationStore';
  import type { Organization } from '@/types/organization';
  import { computed, ref, useId, watch } from 'vue';
  import { useI18n } from 'vue-i18n';

  const props = defineProps<{ extid: string; policy: SharingPolicy; invalid?: boolean }>();
  const emit = defineEmits<{ saved: [organization: Organization] }>();
  const { t } = useI18n();
  const store = useOrganizationStore();
  // The installation can require a passphrase for every secret. The stored
  // organization value is left as it is; only its display is locked.
  const inheritedPassphrase = useInheritedPassphraseRequirement();
  const mode = ref(props.policy.recipient_email_mode);
  const domains = ref('');
  const required = ref(false);
  const maxTtl = ref<number | ''>('');
  const saving = ref(false);
  defineExpose({ saving });
  const error = ref('');
  const success = ref('');

  const uid = useId();
  const ids = {
    form: `${uid}-form`,
    mode: `${uid}-mode`,
    domains: `${uid}-domains`,
    domainsHint: `${uid}-domains-hint`,
    passphrase: `${uid}-passphrase`,
    passphraseHint: `${uid}-passphrase-hint`,
    ttl: `${uid}-ttl`,
    ttlHint: `${uid}-ttl-hint`,
  };

  function resetDraft(policy: SharingPolicy) {
    mode.value = policy.recipient_email_mode;
    domains.value = policy.recipient_email_domains.join('\n');
    required.value = policy.passphrase_required;
    maxTtl.value = policy.max_ttl ?? '';
  }

  const draftPolicy = computed<SharingPolicy>(() => ({
    recipient_email_mode: mode.value,
    recipient_email_domains: domains.value.split(/[\s,]+/).filter(Boolean),
    passphrase_required: required.value,
    max_ttl: maxTtl.value === '' ? null : maxTtl.value,
  }));

  // Keep the text for a switch back, but only submit edits while the list is visible.
  const policyToSave = computed<SharingPolicy>(() =>
    mode.value === 'restricted'
      ? draftPolicy.value
      : { ...draftPolicy.value, recipient_email_domains: props.policy.recipient_email_domains }
  );

  function differsFrom(saved: SharingPolicy, draft: SharingPolicy) {
    return saved.recipient_email_mode !== draft.recipient_email_mode ||
      saved.passphrase_required !== draft.passphrase_required || saved.max_ttl !== draft.max_ttl ||
      saved.recipient_email_domains.join('\n') !== draft.recipient_email_domains.join('\n');
  }

  // A previous visit's save can advance the baseline during this edit.
  watch(() => props.policy, (policy, previous) => {
    if (!previous || !differsFrom(previous, draftPolicy.value)) resetDraft(policy);
  }, { immediate: true });

  // An unreadable policy can be replaced even if the displayed values are unchanged.
  const hasEdits = computed(() => differsFrom(props.policy, policyToSave.value));
  const canSave = computed(() => props.invalid || hasEdits.value);
  const queued = computed(() => saving.value && store.hasQueuedSharingSave(props.extid));
  // The store guards submitted changes, even if this form unmounts.
  useUnsavedInputGuard(() => hasEdits.value && !saving.value);

  function clearFeedback() {
    error.value = '';
    success.value = '';
  }

  // Clear the old result before resetDraft applies any server normalization
  // and save displays the new confirmation.
  watch([mode, domains, required, maxTtl], clearFeedback, { flush: 'sync' });
  watch(canSave, (enabled) => {
    // A refresh can confirm a failed draft without changing any input.
    if (!enabled) error.value = '';
  });

  async function save() {
    if (saving.value || !canSave.value) return;
    saving.value = true;
    clearFeedback();
    try {
      const updated = await store.updateSharingPolicy(props.extid, policyToSave.value);
      if (updated.sharing_policy) resetDraft(updated.sharing_policy);
      emit('saved', updated);
      success.value = t('web.organizations.update_success');
    } catch (err) {
      error.value = classifyError(err).message || t('web.organizations.update_error');
    } finally {
      saving.value = false;
    }
  }
</script>

<template>
  <SettingsCard
    :title="t('web.organizations.sharing_policy.title')"
    :description="t('web.organizations.sharing_policy.description')"
    :heading-level="3"
    variant="glass">
    <form
      :id="ids.form"
      @submit.prevent="save">
      <fieldset
        :disabled="saving"
        class="min-w-0">
        <BasicFormAlerts
          v-if="error || success"
          :error="error"
          :success="success" />
        <p
          v-if="invalid"
          role="alert"
          data-testid="sharing-policy-invalid"
          class="mb-6 rounded-md border border-amber-200 bg-amber-50 p-3 text-sm text-amber-800 dark:border-amber-800/50 dark:bg-amber-900/30 dark:text-amber-200">
          {{ t('web.organizations.sharing_policy.invalid_notice') }}
        </p>

        <div class="space-y-6">
          <div class="sm:max-w-md">
            <label
              :for="ids.mode"
              class="block field-label">
              {{ t('web.organizations.sharing_policy.recipient_email') }}
            </label>
            <select
              :id="ids.mode"
              v-model="mode"
              class="mt-1 field-input">
              <option value="unrestricted">
                {{ t('web.organizations.sharing_policy.unrestricted') }}
              </option>
              <option value="restricted">
                {{ t('web.organizations.sharing_policy.restricted') }}
              </option>
              <option value="disabled">
                {{ t('web.organizations.sharing_policy.disabled') }}
              </option>
            </select>
          </div>

          <div
            v-if="mode === 'restricted'"
            class="sm:max-w-md">
            <label
              :for="ids.domains"
              class="block field-label">
              {{ t('web.organizations.sharing_policy.domains') }}
            </label>
            <textarea
              :id="ids.domains"
              v-model="domains"
              rows="3"
              required
              spellcheck="false"
              autocapitalize="off"
              :aria-describedby="ids.domainsHint"
              class="mt-1 field-input font-mono"></textarea>
            <p
              :id="ids.domainsHint"
              class="mt-1 field-hint">
              {{ t('web.organizations.sharing_policy.domains_hint') }}
            </p>
          </div>

          <div>
            <div class="flex items-center gap-3">
              <input
                :id="ids.passphrase"
                :checked="required || inheritedPassphrase !== null"
                :disabled="inheritedPassphrase !== null"
                :aria-describedby="inheritedPassphrase ? ids.passphraseHint : undefined"
                type="checkbox"
                class="field-check rounded"
                data-testid="sharing-policy-passphrase"
                @change="required = ($event.target as HTMLInputElement).checked" />
              <label
                :for="ids.passphrase"
                class="field-label">
                {{ t('web.organizations.sharing_policy.require_passphrase') }}
              </label>
            </div>
            <p
              v-if="inheritedPassphrase"
              :id="ids.passphraseHint"
              class="mt-1 field-hint"
              data-testid="sharing-policy-passphrase-inherited">
              {{ t('web.organizations.sharing_policy.passphrase_required_by_instance') }}
            </p>
          </div>

          <div class="sm:max-w-md">
            <label
              :for="ids.ttl"
              class="block field-label">
              {{ t('web.organizations.sharing_policy.max_ttl') }}
            </label>
            <input
              :id="ids.ttl"
              v-model.number="maxTtl"
              type="number"
              min="60"
              step="1"
              inputmode="numeric"
              :aria-describedby="ids.ttlHint"
              class="mt-1 field-input tabular-nums" />
            <p
              :id="ids.ttlHint"
              class="mt-1 field-hint">
              {{ t('web.organizations.sharing_policy.ttl_hint') }}
            </p>
          </div>
        </div>
      </fieldset>
    </form>

    <!-- The button sits in the card footer, outside the form element, so it
         names the form it submits and carries the saving state itself. -->
    <template #footer>
      <span
        role="status"
        class="text-sm text-gray-600 dark:text-gray-300">
        <template v-if="queued">
          {{ t('web.organizations.sharing_policy.waiting_for_save') }}
        </template>
        <template v-else-if="hasEdits && !saving">
          {{ t('web.organizations.sharing_policy.unsaved_changes') }}
        </template>
      </span>
      <button
        type="submit"
        :form="ids.form"
        :disabled="!canSave || saving"
        class="btn-primary">
        {{ saving && !queued ? t('web.COMMON.saving') : t('web.COMMON.save_changes') }}
      </button>
    </template>
  </SettingsCard>
</template>
