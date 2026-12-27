<!-- src/apps/workspace/domains/DomainDns.vue -->

<script setup lang="ts">
  /**
   * Domain DNS Setup Page
   *
   * Simple CNAME-instructions screen for installs whose validation strategy
   * does not check ownership ('passthrough': self-hosted / custom installs
   * managing their own DNS and TLS). It shows the single record the operator
   * needs to point at the install (its canonical domain, or the configured
   * dns_target) — no TXT record, no vhost status, no verification polling. Installs that check ownership use
   * DomainVerify instead; see isDomainOwnershipChecked().
   */
  import DomainHeader from '@/apps/workspace/components/dashboard/DomainHeader.vue';
  import DomainSetupHeading from '@/apps/workspace/components/domains/DomainSetupHeading.vue';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import DetailField from '@/shared/components/ui/DetailField.vue';
  import { useDomain } from '@/shared/composables/useDomain';
  import { useDomainDnsRecord } from '@/shared/composables/useDomainDnsRecord';
  import { computed, onMounted } from 'vue';
  import { useI18n } from 'vue-i18n';
  import { useRouter } from 'vue-router';

  const { t } = useI18n();
  const router = useRouter();

  const props = defineProps<{
    extid: string;
    orgid: string;
  }>();

  const { domain, details, isLoading, error, initialize: initializeDomain } = useDomain(props.extid);

  // Record type, host and target. Shared with the DomainVerify screen; see
  // useDomainDnsRecord for where the record points under each strategy.
  // The cluster from the domain's own response carries the install's
  // dns_target settings; the bootstrap snapshot does not.
  const { kind, recordType, recordHost, recordHostAppendix, recordDisplayName, recordTarget } =
    useDomainDnsRecord(domain, () => details.value?.cluster);

  // An apex (zone-root) domain can't use a CNAME; keep the heading consistent
  // with the record type so the page never tells the operator to create a
  // CNAME it also says is invalid.
  const recordHeading = computed(() => {
    if (kind.value === 'a') return t('web.domains.dns.a_heading');
    return kind.value === 'alias'
      ? t('web.domains.dns.apex_heading')
      : t('web.domains.dns.cname_heading');
  });

  // Always return to the domain's detail hub rather than router.back(): this
  // page is also reachable from links (menu, hub card), where back() would be
  // unpredictable.
  const handleBack = () => {
    router.push(`/org/${props.orgid}/domains/${props.extid}`);
  };

  onMounted(() => {
    initializeDomain();
  });
</script>

<template>
  <div class="min-h-screen bg-gray-50 dark:bg-gray-900">
    <!-- Header Section. Back folded into the header row (opt-in affordance),
         so there's no separate Back row above it. -->
    <div class="sticky top-[var(--stale-session-notice-height,0px)] z-30">
      <DomainHeader
        :domain="domain"
        :has-unsaved-changes="false"
        :orgid="props.orgid"
        external-path="/"
        back-visible
        @back="handleBack" />
    </div>

    <div class="mx-auto max-w-4xl px-4 py-8 sm:px-6 lg:px-8">
      <DomainSetupHeading
        :loading="!domain && isLoading"
        :failed="!domain && !!error"
        @reload="initializeDomain">
        {{ t('web.domains.dns.title') }}
      </DomainSetupHeading>

      <p
        v-if="domain"
        class="mb-6 text-lg text-gray-600 dark:text-gray-300">
        {{ t('web.domains.dns.point_domain_intro') }}
        <span class="bg-white px-1 font-bold text-brand-600 dark:bg-gray-800 dark:text-brand-400">{{
          domain.display_domain
        }}</span>
        {{ t('web.domains.dns.point_domain_outro') }}
      </p>

      <div
        v-if="domain"
        class="mx-auto max-w-2xl rounded-xl bg-white p-6 shadow-lg dark:bg-gray-800">
        <h3 class="mb-2 text-lg font-semibold text-gray-800 dark:text-white">
          {{ recordHeading }}
        </h3>
        <p class="mb-4 text-gray-600 dark:text-gray-300">
          {{ t('web.domains.add_this_hostname_to_your_dns_configuration') }}
        </p>

        <div class="divide-y divide-gray-200 rounded-lg border border-gray-200 bg-white dark:divide-gray-700 dark:border-gray-700 dark:bg-gray-600">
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

        <!-- Apex domains cannot use a CNAME at the zone root. Not shown when
             the install gives an address for an A record. -->
        <p
          v-if="kind === 'alias'"
          class="mt-4 border-l-4 border-yellow-500 bg-yellow-100 p-4 text-sm text-yellow-700 dark:bg-yellow-900/20 dark:text-yellow-300">
          <strong>{{ t('web.COMMON.important') }}:</strong> {{ t('web.domains.dns.apex_notice') }}
        </p>

        <div class="mt-5 flex items-start rounded-md bg-white p-4 dark:bg-gray-800">
          <OIcon
            collection="mdi"
            name="information-outline"
            class="mt-0.5 mr-2 size-5 shrink-0 text-brandcomp-700"
            aria-hidden="true" />
          <p class="text-sm text-gray-500 dark:text-gray-400">
            {{ t('web.domains.dns_changes_can_take_as_little_as_60_seconds_or_') }}
          </p>
        </div>
      </div>
    </div>
  </div>
</template>
