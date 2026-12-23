<!-- src/apps/secret/components/ReceiptRowLink.vue -->

<!--
  Link from a receipt row to its receipt page. Renders the same content as
  plain text when there is no receipt to open: the server withheld the
  identifier (see usableReceiptIdentifier), or the receipt page is turned off
  (see receiptPageEnabled).
-->

<script setup lang="ts">
  import type { RouteLocationRaw } from 'vue-router';

  defineProps<{
    /** Receipt page, or null when there is none to open */
    to: RouteLocationRaw | null;
    /** Accessible name for the link, when its content is not enough */
    label?: string;
  }>();
</script>

<template>
  <router-link
    v-if="to"
    :to="to"
    :aria-label="label">
    <slot></slot>
  </router-link>
  <span v-else><slot></slot></span>
</template>
