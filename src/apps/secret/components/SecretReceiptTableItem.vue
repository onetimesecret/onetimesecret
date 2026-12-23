<!-- src/apps/secret/components/SecretReceiptTableItem.vue -->

<!--
  Console-style receipt item for dashboard.
  Monospace precision design matching SecretLinksTableRowConsole.
  Uses tree-style metadata display with ASCII characters.

  ENCRYPTION SIGNAL SYSTEM (Three-Layer):
  All secrets are encrypted (EO). Some also have passphrase protection (EAP).
  The UI distinguishes these with redundant visual cues:

  Layer 1 - Persistent iconography:
    - EO:  Single padlock icon (mid-gray)
    - EAP: Padlock + checkmark badge (lock-check icon)

  Layer 2 - Visual hierarchy:
    - Same saturation for both (no downgrading EO)

  Layer 3 - On-demand info:
    - Hover/tap shows tooltip with explanation
-->

<script setup lang="ts">
import { useI18n } from 'vue-i18n';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import ReceiptRowLink from '@/apps/secret/components/ReceiptRowLink.vue';
import EncryptionBadge from '@/apps/secret/components/EncryptionBadge.vue';
import OIcon from '@/shared/components/icons/OIcon.vue';
import { useShareLinkCopy } from '@/apps/secret/composables/useShareLinkCopy';
import { receiptPageEnabled } from '@/shared/utils/receiptPage';
import type { ReceiptList } from '@/schemas/shapes/v3/receipt';
import { formatTTL } from '@/utils/formatters';
import { usableReceiptIdentifier } from '@/utils/receiptIdentifier';
import { ttlPercentage } from '@/utils/ttlUrgency';
import { formatDistanceToNow } from 'date-fns';
import { storeToRefs } from 'pinia';
import { useRouter } from 'vue-router';
import { computed } from 'vue';

const router = useRouter();
const { t } = useI18n();

interface Props {
  secretReceipt: ReceiptList;
  /** Row index (1-based) for visual reference */
  index: number;
  /** Whether this is the last item (no connector line) */
  isLast?: boolean;
}

const props = defineProps<Props>();

const emit = defineEmits<{
  copy: [];
}>();

// Copy button: failure message, status text for screen readers, timer cleanup
const { isCopied, copyStatus, copyShareLink } = useShareLinkCopy();

const bootstrapStore = useBootstrapStore();
// The Burn link follows ui.capabilities.burn, like the receipt page.
const burnEnabled = computed(() => bootstrapStore.uiCapabilities?.burn !== false);
const { site_host } = storeToRefs(bootstrapStore);

/**
 * Whether a share link can be built for this receipt.
 *
 * `secret_identifier` is the bearer key and is withheld by safe_dump for
 * provenance that must not expose the link (incoming secrets — see
 * Receipt#shows_share_link?), and is empty once the secret is consumed.
 * COPY/OPEN are gated on it; BURN is gated on the receipt identifier, which
 * it routes on.
 */
const canShare = computed(() => !!props.secretReceipt.secret_identifier);

// Create shareable link with proper domain.
// Uses secret_identifier (the full bearer key), NOT secret_shortid — the
// shortid is the 8-char display prefix and does not resolve as a URL.
const shareLink = computed(() => {
  const shareDomain = props.secretReceipt.share_domain ?? site_host.value;
  return `https://${shareDomain}/secret/${props.secretReceipt.secret_identifier}`;
});

const handleCopy = async () => {
  if (!isActive.value || !canShare.value) return;
  if (await copyShareLink(shareLink.value)) emit('copy');
};

// Format creation date
const formattedDate = computed(() =>
  formatDistanceToNow(props.secretReceipt.created, { addSuffix: true })
);

// Compute security status and time remaining
const hasPassphrase = computed(() => props.secretReceipt.has_passphrase);
const timeRemaining = computed(() => formatTTL(props.secretReceipt.secret_ttl));

// Secret state computations
const isExpired = computed(() => props.secretReceipt.is_expired || props.secretReceipt.secret_ttl <= 0);
const isBurned = computed(() => props.secretReceipt.is_burned);
const isPreviewed = computed(() => props.secretReceipt.is_previewed);
const isRevealed = computed(() => props.secretReceipt.is_revealed);
const isDestroyed = computed(() => props.secretReceipt.is_destroyed);

// Calculate TTL percentage for urgency
const getTtlPercentage = computed(() => ttlPercentage(props.secretReceipt.secret_ttl));

/**
 * Determine item state based on receipt state.
 * Priority: burned > revealed > expired > previewed > new
 *
 * Burned and revealed must take precedence over expired/destroyed because
 * the backend sets multiple flags simultaneously:
 * - Burned secrets have is_burned=true AND is_destroyed=true AND secret_ttl=0
 * - Revealed secrets have is_revealed=true AND is_destroyed=true AND secret_ttl=-1
 *
 * The UI should show the actual state (burned/revealed) not the side effect.
 */
const itemState = computed((): 'new' | 'previewed' | 'revealed' | 'burned' | 'expired' => {
  if (isBurned.value) return 'burned';
  if (isRevealed.value) return 'revealed';
  if (isExpired.value || isDestroyed.value) return 'expired';
  if (isPreviewed.value) return 'previewed';
  return 'new';
});

// Console-style status configuration
const statusConfig = computed(() => {
  switch (itemState.value) {
    case 'expired':
      return {
        symbol: '○', // open circle
        label: t('web.STATUS.expired').toUpperCase(),
        colorClass: 'text-gray-500 dark:text-gray-500',
      };
    case 'burned':
      return {
        symbol: '✕', // multiplication sign (X)
        label: t('web.STATUS.burned').toUpperCase(),
        colorClass: 'text-red-600 dark:text-red-400',
      };
    case 'revealed':
      return {
        symbol: '✓', // check mark
        label: t('web.STATUS.revealed').toUpperCase(),
        colorClass: 'text-gray-500 dark:text-gray-400',
      };
    case 'previewed':
      return {
        symbol: '◐', // half-filled circle
        label: t('web.STATUS.previewed').toUpperCase(),
        colorClass: 'text-amber-600 dark:text-amber-400',
      };
    default: // new
      return {
        symbol: '●', // filled circle
        label: t('web.STATUS.new').toUpperCase(),
        colorClass: 'text-emerald-600 dark:text-emerald-400',
      };
  }
});

// Display key (truncated shortid)
const displayKey = computed(() => {
  const shortid = props.secretReceipt.secret_shortid;
  if (!shortid) return '';
  if (shortid.length <= 4) return shortid;
  return shortid.slice(0, 4);
});

// Check if secret is still actionable
const isActive = computed(() => itemState.value === 'new' || itemState.value === 'previewed');

// Check if this is a terminal state (no actions available)
const isTerminal = computed(() => !isActive.value);

// Terminal state timestamp: use action-specific date when available
const terminalActionDate = computed(() => {
  if (itemState.value === 'revealed' && props.secretReceipt.revealed) {
    return props.secretReceipt.revealed;
  }
  if (itemState.value === 'burned' && props.secretReceipt.burned) {
    return props.secretReceipt.burned;
  }
  return props.secretReceipt.created;
});

const formattedTerminalDate = computed(() =>
  formatDistanceToNow(terminalActionDate.value, { addSuffix: true })
);

// Time remaining urgency
const isUrgent = computed(() => getTtlPercentage.value <= 25 && isActive.value);

// Whether the secret was created on a different domain
const hasDifferentDomain = computed(
  () => !!props.secretReceipt.share_domain && props.secretReceipt.share_domain !== site_host.value
);

// Null when the server withheld the receipt identifier, or the receipt page is
// turned off: the burn page has the same guard (routes/receipt.ts)
const receiptParams = computed(() => {
  if (!receiptPageEnabled()) return null;
  const receiptIdentifier = usableReceiptIdentifier(props.secretReceipt);
  return receiptIdentifier ? { receiptIdentifier } : null;
});

// Receipt route for this record
const receiptRoute = computed(() =>
  receiptParams.value ? { name: 'Receipt link', params: receiptParams.value } : null
);

// Navigate to receipt when clicking the row background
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

      <!-- Header line: #N  padlock  SYMBOL STATUS  Memo/ID -->
      <div class="relative flex flex-wrap items-start gap-2">
        <!-- Index prefix (links to receipt) -->
        <ReceiptRowLink
          :to="receiptRoute"
          :label="`${t('web.receipt.view_receipt')} #${index}`"
          :class="receiptRoute && 'cursor-pointer hover:underline'"
          class="select-none px-1 py-0.5 text-gray-400 no-underline dark:text-gray-500"
          @click.stop>
          #{{ index }}
        </ReceiptRowLink>

        <!--
          LAYER 1 & 2: Encryption iconography
          - All items show padlock (EO baseline)
          - EAP items add lock-check icon
        -->
        <EncryptionBadge :has-passphrase="hasPassphrase" />

        <!-- Status label -->
        <span :class="['font-semibold tracking-wide', statusConfig.colorClass]">
          {{ statusConfig.label }}
        </span>

        <!-- Memo or shortid display -->
        <div class="min-w-0 flex-1">
          <span
            v-if="secretReceipt.memo"
            :class="[
              'block truncate',
              isActive
                ? 'text-gray-900 dark:text-gray-100'
                : 'text-gray-600 dark:text-gray-400',
            ]">
            {{ secretReceipt.memo }}
          </span>
          <span
            v-else
            class="text-gray-400 dark:text-gray-500">
            {{ displayKey }}
          </span>
        </div>

        <!-- Actions (header line, right side) — stop propagation to prevent row click -->
        <div
          v-if="isActive"
          class="ml-auto flex flex-shrink-0 items-center gap-1 sm:gap-2"
          @click.stop>
          <!-- Copy button: icon-only on mobile, text on sm+ -->
          <button
            v-if="canShare"
            type="button"
            @click="handleCopy"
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
            v-if="canShare"
            class="sr-only"
            role="status">{{ copyStatus }}</span>

          <!-- Open link button: icon-only on mobile, text on sm+ -->
          <a
            v-if="canShare"
            :href="shareLink"
            target="_blank"
            rel="noopener noreferrer"
            class="rounded border border-gray-300 bg-white p-1.5 text-gray-700 transition-colors hover:bg-gray-50 dark:border-gray-600 dark:bg-gray-800 dark:text-gray-300 dark:hover:bg-gray-700 sm:px-2 sm:py-0.5"
            :title="t('web.COMMON.view_secret')"
            @click.stop>
            <!-- Mobile: icon only -->
            <OIcon
              collection="heroicons"
              name="arrow-top-right-on-square"
              class="size-4 sm:hidden" />
            <!-- Desktop: text label -->
            <span class="hidden text-xs font-medium sm:inline">[ OPEN &#8599; ]</span>
          </a>

          <!-- Burn button: icon-only on mobile, text on sm+ -->
          <router-link
            v-if="burnEnabled && receiptParams"
            :to="{ name: 'Burn secret', params: receiptParams }"
            class="rounded border border-red-300 bg-red-50 p-1.5 text-red-700 transition-colors hover:bg-red-100 dark:border-red-700 dark:bg-red-900/30 dark:text-red-400 dark:hover:bg-red-900/50 sm:px-2 sm:py-0.5"
            :title="t('web.COMMON.burn')"
            @click.stop>
            <!-- Mobile: icon only -->
            <OIcon
              collection="heroicons"
              name="fire"
              class="size-4 sm:hidden" />
            <!-- Desktop: text label -->
            <span class="hidden text-xs font-medium sm:inline">[ BURN ]</span>
          </router-link>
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
              >&#9500;&#9472;</span
            >
            <span class="text-gray-400 dark:text-gray-500">via:</span>
            <span class="ml-1 min-w-0 wrap-anywhere text-gray-500 dark:text-gray-400">
              {{ secretReceipt.share_domain }}
            </span>
          </div>

          <!-- Recipients line (if shown) -->
          <div
            v-if="secretReceipt.show_recipients && secretReceipt.recipients"
            class="flex items-center">
            <span
              class="mr-2 select-none text-gray-300 dark:text-gray-600"
              aria-hidden="true"
              >&#9500;&#9472;</span
            >
            <span class="text-gray-400 dark:text-gray-500">to:</span>
            <span class="ml-1 min-w-0 wrap-anywhere text-gray-500 dark:text-gray-400">
              {{ secretReceipt.recipients }}
            </span>
          </div>

          <!-- Expires line with timestamp on right -->
          <div class="flex items-center justify-between">
            <div class="flex items-center">
              <span
                class="mr-2 select-none text-gray-300 dark:text-gray-600"
                aria-hidden="true"
                >&#9492;&#9472;</span
              >
              <span>expires:</span>
              <span
                :class="[
                  'ml-1',
                  isUrgent
                    ? 'font-semibold text-amber-600 dark:text-amber-400'
                    : 'text-gray-700 dark:text-gray-300',
                ]">
                {{ timeRemaining }}
              </span>
            </div>

            <!-- Timestamp -->
            <div class="flex items-center gap-2">
              <span
                data-test-id="created-timestamp"
                class="text-xs text-gray-400 dark:text-gray-500">
                <time :datetime="secretReceipt.created.toISOString()">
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
              >&#9500;&#9472;</span
            >
            <span class="text-gray-400 dark:text-gray-500">via:</span>
            <span class="ml-1 min-w-0 wrap-anywhere text-gray-500 dark:text-gray-400">
              {{ secretReceipt.share_domain }}
            </span>
          </div>

          <div class="flex items-center justify-between">
            <div class="flex items-center">
              <span
                class="mr-2 select-none text-gray-300 dark:text-gray-600"
                aria-hidden="true"
                >&#9492;&#9472;</span
              >
              <span v-if="itemState === 'revealed'">viewed:</span>
              <span v-else-if="itemState === 'burned'">destroyed:</span>
              <span v-else>expired:</span>
              <span class="ml-1 text-gray-500 dark:text-gray-400">
                <time :datetime="terminalActionDate.toISOString()">
                  {{ formattedTerminalDate }}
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
