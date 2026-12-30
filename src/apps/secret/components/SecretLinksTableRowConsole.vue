<!-- src/apps/secret/components/SecretLinksTableRowConsole.vue -->

<!--
  Console-style feed item for recent secrets.
  Monospace precision design embracing the security/technical nature.
  Uses tree-style metadata display with ASCII characters.

  ENCRYPTION SIGNAL SYSTEM (Three-Layer):
  All secrets are encrypted (EO). Some also have passphrase protection (EAP).
  The UI distinguishes these with redundant visual cues:

  Layer 1 - Persistent iconography:
    - EO:  Single padlock icon (mid-gray)
    - EAP: Padlock + keyhole badge (outline, 1/4 size, lower-right)

  Layer 2 - Visual hierarchy:
    - Same saturation for both (no downgrading EO)
    - EAP: Subtle pulse animation on keyhole badge (opacity 0.6→1.0→0.6, 1.5s)

  Layer 3 - On-demand info:
    - Hover/tap shows tooltip with explanation
    - EO:  "Encrypted"
    - EAP: "Encrypted + passphrase protected"
-->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
  import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
  import EncryptionBadge from '@/apps/secret/components/EncryptionBadge.vue';
  import ReceiptMemoInput from '@/apps/secret/components/ReceiptMemoInput.vue';
  import ReceiptRowLink from '@/apps/secret/components/ReceiptRowLink.vue';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import { useMemoEditor } from '@/apps/secret/composables/useMemoEditor';
  import { useShareLinkCopy } from '@/apps/secret/composables/useShareLinkCopy';
  import { useReceiptTime } from '@/shared/composables/useReceiptTime';
  import { receiptRouteFor, type RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
  import { shareLinkFor } from '@/shared/utils/receiptShareLink';
  import { ttlPercentage } from '@/utils/ttlUrgency';
  import { useRouter } from 'vue-router';
  import { ref, computed, onMounted, useId } from 'vue';

  const router = useRouter();

  // Layer 2: Track viewport entry for EAP pulse animation
  const rowRef = ref<HTMLElement | null>(null);
  const hasEnteredViewport = ref(false);

  const { t } = useI18n();

  const props = defineProps<{
    record: RecentSecretRecord;
    /** Row index (1-based) for visual reference */
    index: number;
    copyDescriptionId?: string;
    /** Whether this is the last item (no connector line) */
    isLast?: boolean;
  }>();

  const earlierId = useId();
  const reference = computed(() => props.record.receiptReference ?? props.index);

  const emit = defineEmits<{
    copy: [];
    delete: [record: RecentSecretRecord];
    'update:memo': [id: string, memo: string];
  }>();

  // Copy button: failure message, status text for screen readers, timer cleanup
  const { isCopied, copyStatus, copyShareLink } = useShareLinkCopy();

  // Layer 2: Observe viewport entry for EAP pulse animation
  onMounted(() => {
    if (!rowRef.value) return;

    const observer = new IntersectionObserver(
      (entries) => {
        if (entries[0]?.isIntersecting && !hasEnteredViewport.value) {
          hasEnteredViewport.value = true;
          observer.disconnect();
        }
      },
      { threshold: 0.5 }
    );

    observer.observe(rowRef.value);
  });

  // Memo editing: state and handlers shared by every row variant
  const {
    isEditingMemo,
    displayedMemo,
    isSavingMemo,
    canEditMemo,
    memoInputValue,
    memoError,
    memoConflict,
    resolveMemo,
    memoInputRef,
    memoButtonRef,
    startEditingMemo,
    saveMemo,
    handleMemoKeydown,
  } = useMemoEditor(
    () => props.record,
    (id, memo) => emit('update:memo', id, memo)
  );

  const bootstrapStore = useBootstrapStore();

  // Create shareable link with proper domain. Null for a guest record restored
  // from sessionStorage, which keeps no secret identifier (M10); the receipt
  // page shows the link then.
  const shareLink = computed(() => shareLinkFor(props.record, bootstrapStore));

  const handleCopy = async () => {
    if (!isActive.value || !shareLink.value) return;
    if (await copyShareLink(shareLink.value)) emit('copy');
  };

  const { formatTTL, formatLifespan, formatRelativeTime } = useReceiptTime();
  const formattedDate = computed(() => formatRelativeTime(props.record.createdAt));

  // Compute security status and time remaining
  const hasPassphrase = computed(() => props.record.hasPassphrase);
  const expiryLabel = computed(() =>
    props.record.source === 'local'
      ? t('web.secrets.expiresIn', { duration: formatTTL(props.record.ttl) })
      : formatLifespan(props.record.ttl)
  );

  // Secret state computations
  const isExpired = computed(() => props.record.isExpired || props.record.ttl <= 0);
  const isBurned = computed(() => props.record.isBurned);
  // isPreviewed means the secret link page was opened (confirmation shown)
  const isPreviewed = computed(() => props.record.isPreviewed);
  // isRevealed means the secret was actually decrypted/consumed
  const isRevealed = computed(() => props.record.isRevealed);

  // Calculate TTL percentage for urgency
  const getTtlPercentage = computed(() => ttlPercentage(props.record.ttl));

  /**
   * Determine item state based on receipt state.
   * A recorded burn or reveal takes precedence over a nonpositive TTL.
   */
  const itemState = computed((): 'new' | 'previewed' | 'revealed' | 'burned' | 'expired' => {
    if (isBurned.value) return 'burned';
    if (isRevealed.value) return 'revealed';
    if (isExpired.value) return 'expired';
    if (isPreviewed.value) return 'previewed';
    return 'new';
  });

  // Console-style status configuration
  const statusConfig = computed(() => {
    if (props.record.statusUnknown) {
      return {
        symbol: '?',
        label: t('web.COMMON.unknown').toUpperCase(),
        colorClass: 'text-amber-700 dark:text-amber-400',
        bgClass: '',
      };
    }
    switch (itemState.value) {
      case 'expired':
        return {
          symbol: '\u25CB', // ○
          label: t('web.STATUS.expired').toUpperCase(),
          colorClass: 'text-gray-500 dark:text-gray-500',
          bgClass: '',
        };
      case 'burned':
        return {
          symbol: '\u2715', // ✕
          label: t('web.STATUS.burned').toUpperCase(),
          colorClass: 'text-red-600 dark:text-red-400',
          bgClass: '',
        };
      case 'revealed':
        return {
          symbol: '\u2713', // ✓
          label: t('web.STATUS.revealed').toUpperCase(),
          colorClass: 'text-gray-500 dark:text-gray-400',
          bgClass: '',
        };
      case 'previewed':
        return {
          symbol: '\u25D0', // ◐
          label: t('web.STATUS.previewed').toUpperCase(),
          colorClass: 'text-amber-600 dark:text-amber-400',
          bgClass: '',
        };
      default: // new
        return {
          symbol: '\u25CF', // ●
          label: t('web.STATUS.new').toUpperCase(),
          colorClass: 'text-emerald-600 dark:text-emerald-400',
          bgClass: '',
        };
    }
  });

  // Display key (truncated shortid)
  const displayKey = computed(() => {
    const shortid = props.record.shortid;
    if (!shortid) return '';
    if (shortid.length <= 4) return shortid;
    return shortid.slice(0, 4);
  });

  // Check if secret is still new (shareable/actionable)
  // Both 'active' (new) and 'previewed' (link opened) states are actionable
  const isActive = computed(() => itemState.value === 'new' || itemState.value === 'previewed');

  // Check if this is a terminal state (no actions available)
  const isTerminal = computed(() => !isActive.value);

  // Time remaining urgency
  const isUrgent = computed(() => getTtlPercentage.value <= 25 && isActive.value);

  // Row styling based on state
  // Whether the secret was created on a different domain
  const hasDifferentDomain = computed(
    () =>
      bootstrapStore.domains_enabled &&
      !!props.record.shareDomain &&
      props.record.shareDomain !== bootstrapStore.site_host
  );

  // Receipt page for this record. Null when there is none to open (receiptRouteFor).
  const receiptRoute = computed(() => receiptRouteFor(props.record));

  // Navigate to receipt when clicking the row background
  // Interactive elements (buttons, links) use @click.stop to prevent this
  const handleRowClick = () => {
    if (receiptRoute.value) router.push(receiptRoute.value);
  };

  const rowClasses = computed(() => [
    'font-mono text-sm',
    receiptRoute.value && 'cursor-pointer',
    isTerminal.value && 'opacity-60',
  ]);
</script>

<template>
  <li
    ref="rowRef"
    :class="rowClasses"
    class="group/row relative transition-all duration-150 hover:shadow-sm"
    @click="handleRowClick">
    <!-- Content wrapper: contains everything except separator, for watermark positioning -->
    <div class="relative">
      <!-- Background watermark: oversized shortid, centered (hidden on mobile) -->
      <div
        class="pointer-events-none absolute inset-0 hidden select-none items-center justify-center sm:flex"
        aria-hidden="true">
        <span
          :class="[
            'font-mono text-[clamp(3.5rem,8vw,4.5rem)] font-light uppercase leading-none tracking-[0.3em] transition-colors duration-150',
            isTerminal
              ? 'text-gray-500/20 group-hover/row:text-gray-500/35 dark:text-gray-500/12 dark:group-hover/row:text-gray-500/25'
              : 'text-gray-500/25 group-hover/row:text-gray-500/45 dark:text-gray-500/18 dark:group-hover/row:text-gray-500/35',
          ]">
          {{ displayKey }}
        </span>
      </div>

      <p
        v-if="record.fromEarlierForm"
        :id="earlierId"
        class="relative mb-1 font-sans text-sm text-gray-700 dark:text-gray-200">
        {{ t('web.receipt.earlier_created') }}
      </p>

      <!-- Header line: #reference  🔒  SYMBOL STATUS  Memo/ID -->
      <div class="relative flex flex-wrap items-start gap-2">
        <!-- Receipt reference -->
        <ReceiptRowLink
          :to="receiptRoute"
          :label="`${t('web.receipt.view_receipt')} #${reference}`"
          :class="receiptRoute && 'cursor-pointer hover:underline'"
          dir="ltr"
          class="px-1 py-0.5 whitespace-nowrap text-gray-400 no-underline select-none
            dark:text-gray-500"
          @click.stop>
          #{{ reference }}
        </ReceiptRowLink>

        <!--
        LAYER 1 & 2: Encryption iconography
        - All items show padlock (EO baseline)
        - EAP items add keyhole badge with pulse animation
      -->
        <EncryptionBadge :has-passphrase="hasPassphrase" />

        <!-- Status label -->
        <span :class="['font-semibold tracking-wide', statusConfig.colorClass]">
          {{ statusConfig.label }}
        </span>

        <!-- Memo or shortid — stop propagation to prevent row click -->
        <div
          class="min-w-0 flex-1 basis-16"
          @click.stop>
          <ReceiptMemoInput
            v-if="isEditingMemo"
            ref="memoInputRef"
            v-model="memoInputValue"
            :error="memoError"
            :conflict="memoConflict"
            compact
            class="max-w-xs"
            @keydown="handleMemoKeydown"
            @blur="saveMemo"
            @resolve="resolveMemo" />
          <template v-else>
            <button
              ref="memoButtonRef"
              type="button"
              :disabled="!canEditMemo"
              @click="startEditingMemo"
              class="group/memo inline-flex max-w-full items-center gap-1 text-left transition-colors hover:text-gray-600 dark:hover:text-gray-300"
              :title="canEditMemo ? t('web.LABELS.edit_memo') : undefined">
              <span
                v-if="displayedMemo"
                :class="[
                  'truncate',
                  isActive
                    ? 'text-gray-900 dark:text-gray-100'
                    : 'text-gray-600 dark:text-gray-400',
                ]">
                {{ displayedMemo }}
              </span>
              <span
                v-else
                class="text-gray-400 group-hover/memo:text-gray-300 dark:text-gray-500 dark:group-hover/memo:text-gray-300">
                {{ displayKey }}
              </span>
              <span
                v-if="isSavingMemo"
                class="flex-shrink-0 text-xs font-normal italic text-gray-500 dark:text-gray-400"
                data-testid="memo-saving">
                {{ t('web.LABELS.saving') }}
              </span>
              <span
                v-if="canEditMemo"
                class="text-xs text-gray-300 transition-opacity group-hover/memo:text-gray-200 dark:text-gray-600 dark:group-hover/memo:text-gray-300">
                <OIcon
                  collection="heroicons"
                  name="pencil-square"
                  class="size-3" />
              </span>
            </button>
          </template>
        </div>

        <!-- Actions (header line, right side) — stop propagation to prevent row click -->
        <div
          v-if="isActive"
          class="ml-auto flex shrink-0 items-center gap-1 sm:gap-2"
          @click.stop>
          <!-- No share link (restored after a reload, or withheld): offer the
               receipt page, when there is one to open -->
          <router-link
            v-if="!shareLink && receiptRoute"
            :to="receiptRoute"
            data-test-id="receipt-fallback"
            class="rounded border border-gray-300 bg-white p-1.5 text-gray-700 no-underline
              transition-colors hover:bg-gray-50 sm:px-2 sm:py-0.5 dark:border-gray-600
              dark:bg-gray-800 dark:text-gray-300 dark:hover:bg-gray-700"
            :title="t('web.receipt.view_receipt')">
            <!-- Mobile: icon only -->
            <OIcon
              collection="heroicons"
              name="document-text"
              class="size-4 sm:hidden" />
            <!-- Desktop: text label -->
            <span class="hidden text-xs font-medium sm:inline">[ RECEIPT ]</span>
            <span class="sr-only">{{ t('web.receipt.view_receipt') }}</span>
          </router-link>

          <template v-else-if="shareLink">
            <!-- Copy button: icon-only on mobile, text on sm+ -->
            <button
              type="button"
              @click="handleCopy"
              :aria-describedby="record.fromEarlierForm ? earlierId : copyDescriptionId"
              :class="[
                'rounded border transition-colors',
                'p-1.5 sm:px-2 sm:py-0.5',
                isCopied
                  ? 'border-emerald-300 bg-emerald-50 text-emerald-700 dark:border-emerald-700 dark:bg-emerald-900/30 dark:text-emerald-400'
                  : 'border-gray-300 bg-white text-gray-700 hover:bg-gray-50 dark:border-gray-600 dark:bg-gray-800 dark:text-gray-300 dark:hover:bg-gray-700',
              ]"
              :title="t('web.LABELS.copy_to_clipboard')">
              <!-- Mobile: icon only -->
              <OIcon
                v-if="isCopied"
                collection="heroicons"
                name="check"
                class="size-4 sm:hidden" />
              <OIcon
                v-else
                collection="heroicons"
                name="clipboard"
                class="size-4 sm:hidden" />
              <!-- Desktop: text label -->
              <span class="hidden text-xs font-medium sm:inline">
                {{ isCopied ? '[ COPIED ]' : '[ COPY ]' }}
              </span>
            </button>
            <span
              class="sr-only"
              role="status">{{ copyStatus }}</span>

            <!-- Open link button: icon-only on mobile, text on sm+ -->
            <a
              :href="shareLink"
              target="_blank"
              rel="noopener noreferrer"
              class="rounded border border-gray-300 bg-white p-1.5 text-gray-700 transition-colors hover:bg-gray-50 dark:border-gray-600 dark:bg-gray-800 dark:text-gray-300 dark:hover:bg-gray-700 sm:px-2 sm:py-0.5"
              :title="t('web.COMMON.view_secret')">
              <!-- Mobile: icon only -->
              <OIcon
                collection="heroicons"
                name="arrow-top-right-on-square"
                class="size-4 sm:hidden" />
              <!-- Desktop: text label -->
              <span class="hidden text-xs font-medium sm:inline">[ OPEN &#8599; ]</span>
            </a>
          </template>
        </div>
      </div>

      <!-- Metadata tree (full tree for active/previewed, minimal for terminal) -->
      <div class="relative ml-4 mt-1 space-y-0.5 text-gray-600 dark:text-gray-400">
        <template v-if="isActive">
          <!-- Domain line (only when share domain differs from site host) -->
          <div
            v-if="hasDifferentDomain"
            class="flex items-center">
            <span
              class="mr-2 select-none text-gray-300 dark:text-gray-600"
              aria-hidden="true"
              >├─</span
            >
            <span class="text-gray-400 dark:text-gray-500">via:</span>
            <span class="ml-1 text-gray-500 dark:text-gray-400">{{ record.shareDomain }}</span>
          </div>

          <!-- Expires line with timestamp on right -->
          <div class="flex items-center justify-between">
            <div class="flex items-center">
              <span
                class="mr-2 select-none text-gray-300 dark:text-gray-600"
                aria-hidden="true"
                >└─</span
              >
              <span
                :class="[
                  'ml-1',
                  isUrgent
                    ? 'font-semibold text-amber-600 dark:text-amber-400'
                    : 'text-gray-700 dark:text-gray-300',
                ]">
                {{ expiryLabel }}
              </span>
            </div>

            <!-- Timestamp and receipt link -->
            <div class="flex items-center gap-2">
              <span
                data-test-id="created-timestamp"
                class="text-xs text-gray-400 dark:text-gray-500">
                <time :datetime="record.createdAt.toISOString()">
                  {{ formattedDate }}
                </time>
              </span>
            </div>
          </div>
        </template>

        <!-- Terminal states: minimal info -->
        <template v-else>
          <!-- Domain line (only when share domain differs from site host) -->
          <div
            v-if="hasDifferentDomain"
            class="flex items-center">
            <span
              class="mr-2 select-none text-gray-300 dark:text-gray-600"
              aria-hidden="true"
              >├─</span
            >
            <span class="text-gray-400 dark:text-gray-500">via:</span>
            <span class="ml-1 text-gray-500 dark:text-gray-400">{{ record.shareDomain }}</span>
          </div>

          <div
            v-if="record.terminalAt"
            class="flex items-center justify-between">
            <div class="flex items-center">
              <span
                class="mr-2 select-none text-gray-300 dark:text-gray-600"
                aria-hidden="true"
                >└─</span
              >
              <span v-if="itemState === 'revealed'">viewed:</span>
              <span v-else-if="itemState === 'burned'">destroyed:</span>
              <span v-else>{{ t('web.STATUS.expired') }}:</span>
              <span class="ml-1 text-gray-500 dark:text-gray-400">
                <time :datetime="record.terminalAt.toISOString()">
                  {{
                    record.source === 'local'
                      ? record.terminalAt.toLocaleString()
                      : formatRelativeTime(record.terminalAt)
                  }}
                </time>
              </span>
            </div>
          </div>
        </template>
      </div>
    </div>
    <!-- /Content wrapper -->

    <!-- Separator line (if not last item) -->
    <div
      v-if="!isLast"
      class="my-4 border-t border-gray-200/60 transition-colors duration-150 group-hover/row:border-gray-300/80 dark:border-gray-700/60 dark:group-hover/row:border-gray-600/80"
      aria-hidden="true"></div>
  </li>
</template>
