<!-- src/shared/components/logos/BrandMark.vue -->

<script setup lang="ts">
  import { computed, ref, watch, type StyleValue } from 'vue';

  /*
    BrandMark — the shared light/dark logo pair with a graceful fallback.

    Renders the light logo (hidden in dark mode when a dark variant exists)
    plus the optional dark-theme variant, swapped via the app's class-based
    `dark:` utilities so it tracks the theme toggle, not the OS scheme.

    Each image tracks its own error until its URL changes. A failed dark
    image leaves the light image visible in both themes. If only the light
    image fails, keep the dark image mounted. Keep the fallback visible
    in both themes until the dark image loads, then show it only in light
    mode. A dark URL alone never activates a pair.

    Sizing/styling is the consumer's job via `imgClass` (applied to both
    imgs so the light/dark pair always match) and optional `imgStyle` /
    `height` for pixel-accurate callers (MastHead). Extra attrs (e.g. `id`)
    land on the light img only.
  */

  defineOptions({ inheritAttrs: false });

  const props = withDefaults(
    defineProps<{
      /** Light-theme logo URL. Null/empty renders the fallback slot. */
      logoUri: string | null;
      /** Dark-theme logo URL; when set, the light img gets `dark:hidden`. */
      logoDarkUri?: string | null;
      /** Accessible name, shared by both imgs. */
      alt: string;
      /** Sizing/layout classes applied to both light and dark imgs. */
      imgClass?: string | (string | null)[] | null;
      /** Inline style for both imgs (explicit pixel sizing callers). */
      imgStyle?: StyleValue;
      /** `height` attribute for both imgs. */
      height?: number;
    }>(),
    {
      logoDarkUri: null,
      imgClass: null,
      imgStyle: undefined,
      height: undefined,
    }
  );

  // Image error handling for logos that may 404. Reset whenever the logo URL
  // changes so a subsequent valid URL gets a chance to load.
  const logoError = ref(false);
  watch(
    () => props.logoUri,
    () => {
      logoError.value = false;
    }
  );
  const onLogoError = () => {
    logoError.value = true;
  };
  const hasUsableLogo = computed(() => !!props.logoUri && !logoError.value);

  // The dark image can outlive a failed light image, but it still needs
  // a configured light URL. A replacement starts with its own load state.
  const pairedDarkUri = computed(() => (props.logoUri && props.logoDarkUri) || null);
  const darkImage = ref<HTMLImageElement | null>(null);
  const darkStatus = ref<'pending' | 'loaded' | 'failed'>('pending');
  watch(pairedDarkUri, () => {
    darkStatus.value = 'pending';
  });
  const onDarkResult = (event: Event) => {
    // A detached image can finish after its replacement has mounted.
    if (event.currentTarget !== darkImage.value) return;
    darkStatus.value = event.type === 'load' ? 'loaded' : 'failed';
  };
  const hasUsableDarkLogo = computed(() => !!pairedDarkUri.value && darkStatus.value !== 'failed');
  const darkLoaded = computed(() => darkStatus.value === 'loaded');
</script>

<template>
  <template v-if="hasUsableLogo || hasUsableDarkLogo">
    <img
      v-if="hasUsableLogo"
      v-bind="$attrs"
      :src="logoUri ?? ''"
      :alt="alt"
      :class="[imgClass, hasUsableDarkLogo ? 'dark:hidden' : null]"
      :style="imgStyle"
      :height="height"
      @error="onLogoError" />
    <div
      v-else-if="$slots.fallback"
      class="contents"
      :class="{ 'dark:hidden': darkLoaded }">
      <slot name="fallback"></slot>
    </div>
    <!-- Dark-theme logo variant (brand.logo_dark_url): swapped by the
         app's class-based dark mode so it tracks the theme toggle. Dropped
         entirely if it errors, which also un-hides the light img above. -->
    <img
      v-if="hasUsableDarkLogo"
      :key="pairedDarkUri ?? ''"
      ref="darkImage"
      data-testid="logo-dark"
      :src="pairedDarkUri ?? ''"
      :alt="alt"
      :class="['hidden', { 'dark:block': hasUsableLogo || darkLoaded }, imgClass]"
      :style="imgStyle"
      :height="height"
      @load="onDarkResult"
      @error="onDarkResult" />
  </template>
  <slot
    v-else
    name="fallback"></slot>
</template>
