<!-- src/apps/workspace/components/domains/VerifyDomainDetails.vue -->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import { loggingService } from '@/services/logging.service';
  import { useDomainDnsRecord } from '@/shared/composables/useDomainDnsRecord';
  import { useDomainsManager } from '@/shared/composables/useDomainsManager';
  import {
    certificateFailureChanged,
    domainVerifyNotice,
    isProgressNotice,
    noticeOutdatedBy,
    type DomainVerifyNotice,
  } from '@/shared/utils/domainVerifyNotice';
  import { CustomDomainProxy, type CustomDomainResponse } from '@/schemas/api/v3/responses/domains';
  import { type CustomDomain } from '@/schemas/shapes/v3/custom-domain';
  import { computed, nextTick, ref, useId, watch } from 'vue';

  import BasicFormAlerts from '@/shared/components/forms/BasicFormAlerts.vue';
  import DetailField from '@/shared/components/ui/DetailField.vue';
  import { txtRecordName } from '@/shared/utils/txtRecordName';

  interface Props {
    domain: CustomDomain;
    cluster?: CustomDomainProxy | null;
    withVerifyCTA?: boolean;
    txtOwnershipConfirmedAt?: number | null;
    /**
     * The result of a check the page made itself (the first check, on
     * arrival). Its outcome is shown as the outcome of this component's own
     * check is.
     */
    verifyResult?: CustomDomainResponse | null;
    /**
     * The page's own check is running. The button waits for it: of two checks
     * at once, the older could finish last and replace the newer one's outcome.
     */
    checkInProgress?: boolean;
  }

  const props = withDefaults(defineProps<Props>(), {
    domain: () => ({}) as CustomDomain,
    cluster: null,
    withVerifyCTA: false,
    verifyResult: null,
    checkInProgress: false,
  });

  // Define the emit function with the type
  const emit = defineEmits<{
    (e: 'domainVerify', data: CustomDomainResponse): void;
  }>();

  const { verifyDomain, isLoading, error } = useDomainsManager();
  const { t } = useI18n();

  // Step 2: the address record. The TXT record in step 1 is the same under every
  // strategy that checks ownership; where the domain points is not (Approximated's
  // proxy, or this install's own host). See useDomainDnsRecord.
  const { kind, recordType, recordHost, recordHostAppendix, recordDisplayName, recordTarget } =
    useDomainDnsRecord(
      () => props.domain,
      () => props.cluster
    );

  // Step 1: the TXT record name in A-label form, the name the server queries,
  // as a host relative to the zone. See txtRecordName.
  const txtRecord = computed(() => txtRecordName(props.domain));

  const addressRecordHeading = computed(() => {
    if (kind.value === 'a') return t('web.domains.2_create_the_a_record');
    if (kind.value === 'alias') return t('web.domains.2_create_the_alias_record');
    return t('web.domains.2_create_the_cname_record');
  });

  // What the last check learned about the TXT record. Only a live domain reads
  // as a success; "could not tell", "record not found" and "verified, not live
  // yet" get their own alert so the customer is not steered to change DNS that
  // may be correct, and a green message never sits beside "DNS incorrect".
  const notice = ref<DomainVerifyNotice | null>(null);
  const outcomeAlert = computed(() =>
    notice.value && notice.value.severity !== 'success' ? notice.value : null
  );

  // The timestamp on a manual response sets the threshold for a later TXT
  // confirmation. Older servers only provide the domain and TLS timestamps.
  const checkedAt = (domain: CustomDomain | null | undefined): number =>
    domain?.vhost?.last_monitored_unix?.getTime?.() ?? domain?.updated?.getTime?.() ?? 0;
  let noticeDomain: CustomDomain | null | undefined;

  const showOutcome = (result: CustomDomainResponse) => {
    notice.value = domainVerifyNotice(result.details, result.record);
    noticeDomain = result.record;
  };

  // A check the page made. Registered before the watcher below, so a result
  // and the refetched domain arriving together are read in that order.
  watch(
    () => props.verifyResult,
    (result) => {
      if (result) showOutcome(result);
    },
    { immediate: true }
  );

  // A later passing TXT check retires an alert that was about the TXT record
  // ("could not tell", "record not found").
  const txtAlertOutdated = (
    domain: CustomDomain,
    confirmedAt: number | null | undefined,
    hasNewerStoredCheck: boolean
  ): boolean => {
    if (!domain.verified) return false;
    if (confirmedAt === undefined) {
      return noticeDomain?.verified !== true && hasNewerStoredCheck;
    }
    // A null confirmation also covers a domain kept verified by an operator.
    const noticeRecordedAt = noticeDomain?.updated?.getTime() ?? checkedAt(noticeDomain);
    return confirmedAt !== null && confirmedAt * 1000 > noticeRecordedAt;
  };

  // A "verified, not live yet" notice is retired only by a newer stored check
  // that shows the domain resolving or live (or no longer verified): the badge
  // above then says more than the notice does. A later TXT confirmation does not
  // retire it, since routing may still be wrong.
  //
  // A failed certificate issuance, or the end of one, counts as newer on its
  // own. It is stored apart from the domain record, so neither timestamp that
  // checkedAt reads moves when Caddy reports it, and "certificate pending,
  // nothing more to do" would stay beside the "certificate failed" badge, or
  // "the last request failed" beside "certificate issued".
  watch([() => props.domain, () => props.txtOwnershipConfirmedAt], ([domain, confirmedAt]) => {
    if (!outcomeAlert.value || !domain) return;

    const hasNewerStoredCheck = checkedAt(domain) > checkedAt(noticeDomain);
    const outdated = isProgressNotice(notice.value)
      ? (hasNewerStoredCheck || certificateFailureChanged(domain, noticeDomain)) &&
        noticeOutdatedBy(notice.value, domain, noticeDomain)
      : txtAlertOutdated(domain, confirmedAt, hasNewerStoredCheck);
    if (outdated) notice.value = null;
  });
  const success = computed(() =>
    notice.value?.severity === 'success' ? t(notice.value.messageKey) : undefined
  );
  const feedbackId = useId();
  const feedback = ref<HTMLElement | null>(null);
  const verifyButton = ref<HTMLButtonElement | null>(null);
  const buttonDisabledDelay = ref(false);
  const isChecking = computed(() => isLoading.value || props.checkInProgress);
  const isButtonDisabled = computed(() => isChecking.value || buttonDisabledDelay.value);
  const buttonText = computed(() =>
    isChecking.value ? t('web.COMMON.processing') : t('web.domains.verify_domain')
  );

  // Only follow a manual check. A passive poll can clear the notice while
  // someone reads the DNS steps with focus still on Verify Domain.
  const keepCheckVisible = () => {
    const button = verifyButton.value;
    if (!button || button !== document.activeElement) return;
    // If a long response cannot fit with the action, keep focus visible.
    feedback.value?.scrollIntoView({ block: 'nearest' });
    button.scrollIntoView({ block: 'nearest' });
  };

  const startCooldown = () => {
    buttonDisabledDelay.value = true;
    setTimeout(() => {
      buttonDisabledDelay.value = false;
    }, 3000);
  };

  const verify = async () => {
    // Native disabled would drop keyboard focus during a manual check.
    // aria-disabled keeps it in place, so guard activation here as well.
    if (isButtonDisabled.value) return;
    loggingService.info('Refreshing DNS verification details...');

    // The outcome on screen belongs to the check before this one. A check
    // that fails returns nothing, and would leave it beside the new error.
    notice.value = null;
    noticeDomain = undefined;

    try {
      const pending = verifyDomain(props.domain.extid);
      // Clearing the old response can move the busy button under the header.
      void nextTick(keepCheckVisible);
      const result = await pending;
      if (result) {
        showOutcome(result);
        emit('domainVerify', result);
        startCooldown();
      }
      await nextTick(keepCheckVisible);
    } catch (err) {
      console.error('Verification failed:', err);
    }
  };
</script>

<template>
  <div class="mx-auto max-w-2xl rounded-xl bg-white p-6 shadow-lg dark:bg-gray-800">
    <h2 class="mb-4 text-2xl font-bold text-gray-800 dark:text-white">
      {{ t('web.domains.domain_verification_steps') }}
    </h2>
    <p class="mb-6 text-lg text-gray-600 dark:text-gray-300">
      {{ t('web.domains.verify_dns_instructions') }}
    </p>

    <div
      v-if="error || notice"
      :id="feedbackId"
      ref="feedback"
      class="scroll-mt-[calc(var(--stale-session-notice-height,0px)+7rem)]">
      <BasicFormAlerts
        :success="success"
        :errors="error ? [error.message] : []" />

      <div
        v-if="outcomeAlert"
        role="status"
        data-testid="verify-outcome-alert"
        :data-severity="outcomeAlert.severity"
        class="mb-4 flex rounded-md p-4"
        :class="
          outcomeAlert.severity === 'warning'
            ? 'bg-amber-50 text-amber-800 dark:bg-amber-900/30 dark:text-amber-100'
            : 'bg-sky-50 text-sky-800 dark:bg-sky-950 dark:text-sky-200'
        ">
        <OIcon
          collection="mdi"
          :name="outcomeAlert.severity === 'warning' ? 'alert-circle-outline' : 'information-outline'"
          class="mt-0.5 mr-3 size-5 shrink-0"
          aria-hidden="true" />
        <p class="text-sm">
          {{ t(outcomeAlert.messageKey, outcomeAlert.params ?? {}) }}
        </p>
      </div>
    </div>

    <div class="mb-4 flex justify-end">
      <!-- prettier-ignore-attribute class -->
      <button
        v-if="withVerifyCTA"
        ref="verifyButton"
        type="button"
        data-testid="verify-domain-details-button"
        :aria-busy="isChecking"
        @click="verify"
        :disabled="checkInProgress"
        :aria-disabled="isButtonDisabled"
        :aria-describedby="error || notice ? feedbackId : undefined"
        class="flex scroll-mt-[calc(var(--stale-session-notice-height,0px)+9rem)]
          scroll-mb-[calc(var(--workspace-mobile-nav-height,3.5625rem)+0.5rem)]
          items-center gap-2 rounded-lg bg-brand-500 px-6 py-3
          text-lg font-semibold text-white transition duration-100 ease-in-out
          hover:bg-brand-600 focus-visible:outline-2 focus-visible:outline-offset-2
          focus-visible:outline-brand-600 aria-disabled:cursor-not-allowed
          aria-disabled:bg-gray-400
          md:scroll-mb-[calc(var(--workspace-footer-height,6rem)+0.5rem)]">
        <span>{{ buttonText }}</span>
        <OIcon
          collection="mdi"
          :name="isChecking ? 'loading' : 'check-circle'"
          class="size-5"
          :class="{ 'animate-spin motion-reduce:animate-none': isChecking }"
          aria-hidden="true" />
      </button>
    </div>

    <ol class="mb-8 space-y-6">
      <li class="rounded-lg bg-gray-50 p-4 dark:bg-gray-700">
        <h3 class="mb-2 text-lg font-semibold text-gray-800 dark:text-white">
          {{ t('web.domains.1_create_a_txt_record') }}
        </h3>
        <p class="mb-2 text-gray-600 dark:text-gray-300">
          {{ t('web.domains.add_this_hostname_to_your_dns_configuration') }}
        </p>

        <div
          class="divide-y divide-gray-200 rounded-lg border border-gray-200 bg-white dark:divide-gray-700 dark:border-gray-700 dark:bg-gray-600">
          <DetailField
            group-label="TXT"
            :label="t('web.COMMON.type')"
            value="TXT" />
          <DetailField
            group-label="TXT"
            :label="t('web.COMMON.host')"
            :value="txtRecord.host"
            :appendix="txtRecord.zone" />
          <DetailField
            group-label="TXT"
            :label="t('web.COMMON.value')"
            :value="domain.txt_validation_value" />
        </div>
        <!-- An internationalised name: the spelling some DNS providers list it under. -->
        <p
          v-if="txtRecord.displayName"
          data-testid="txt-record-display-name"
          class="mt-2 text-sm text-gray-600 dark:text-gray-300">
          {{ t('web.domains.dns.display_name_hint') }}
          <span
            class="block font-mono break-all text-gray-800 dark:text-gray-100"
            translate="no">
            {{ txtRecord.displayName }}
          </span>
        </p>
        <!-- A later check that does not find the record stops serving the domain. -->
        <p
          data-testid="txt-record-keep"
          class="mt-2 text-sm text-gray-600 dark:text-gray-300">
          {{ t('web.domains.dns.keep_txt_record') }}
        </p>
      </li>
      <li
        data-testid="verify-address-record"
        class="rounded-lg bg-gray-50 p-4 dark:bg-gray-700">
        <h3 class="mb-2 text-lg font-semibold text-gray-800 dark:text-white">
          {{ addressRecordHeading }}
        </h3>

        <div
          class="divide-y divide-gray-200 rounded-lg border border-gray-200 bg-white dark:divide-gray-700 dark:border-gray-700 dark:bg-gray-600">
          <DetailField
            :group-label="recordType"
            :label="t('web.COMMON.type')"
            :value="recordType" />
          <DetailField
            :group-label="recordType"
            :label="t('web.COMMON.host')"
            :value="recordHost"
            :appendix="recordHostAppendix" />
          <DetailField
            :group-label="recordType"
            :label="t('web.COMMON.value')"
            :value="recordTarget" />
        </div>
        <!-- An internationalised name: the spelling some DNS providers list it under. -->
        <p
          v-if="recordDisplayName"
          data-testid="address-record-display-name"
          class="mt-2 text-sm text-gray-600 dark:text-gray-300">
          {{ t('web.domains.dns.display_name_hint') }}
          <span
            class="block font-mono break-all text-gray-800 dark:text-gray-100"
            translate="no">
            {{ recordDisplayName }}
          </span>
        </p>

        <!-- Apex domains cannot use a CNAME at the zone root. -->
        <p
          v-if="kind === 'alias'"
          class="mt-4 border-l-4 border-yellow-500 bg-yellow-100 p-4 text-sm text-yellow-700 dark:bg-yellow-900/20 dark:text-yellow-300">
          <strong>{{ t('web.COMMON.important') }}:</strong> {{ t('web.domains.dns.apex_notice') }}
        </p>
      </li>
      <li class="rounded-lg bg-gray-50 p-4 dark:bg-gray-700">
        <h3 class="mb-2 text-lg font-semibold text-gray-800 dark:text-white">
          {{ t('web.domains.3_wait_for_propagation') }}
        </h3>
        <p class="text-gray-600 dark:text-gray-300">
          {{ t('web.domains.dns_changes_can_take_as_little_as_60_seconds_or_') }}
        </p>
      </li>
    </ol>

    <div class="mt-5 flex items-start rounded-md bg-white p-4 dark:bg-gray-800">
      <OIcon
        collection="mdi"
        name="information-outline"
        class="mt-0.5 mr-2 size-5 shrink-0 text-brandcomp-700"
        aria-hidden="true" />
      <p class="text-sm text-gray-500 dark:text-gray-400">
        {{ t('web.domains.it_may_take_a_few_minutes_for_your_ssl_certifica') }}
      </p>
    </div>
  </div>
</template>
